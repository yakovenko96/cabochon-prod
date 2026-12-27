<#
.SYNOPSIS
Обновление Cabochon с резервной копией базы и filestore и проверкой результата.
.EXAMPLE
powershell -ExecutionPolicy Bypass -File scripts\install_modules.ps1 -Database Prod
.NOTES
Запускать на сервере после проверки релиза на копии базы. Код должен быть
подключен к контейнеру заранее; предыдущий релиз хранится отдельно для отката.
При ошибке основной контейнер остается остановленным. Автовосстановления нет.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidatePattern('^[A-Za-z0-9_-]+$')][string]$Database,
    [switch]$Install,
    [string]$OdooContainer = 'odoo19-web',
    [string]$DockerNetwork = '',
    [string]$OdooBin = '',
    [string]$Config = '',
    [string]$DbHost = 'db',
    [string]$DbPort = '5432',
    [string]$DbUser = 'odoo',
    [string]$DbPassword = $env:ODOO_DB_PASSWORD,
    [string]$BackupDirectory = '',
    [switch]$ServiceStopped,
    [switch]$RequireReleaseManifest,
    [switch]$ConsolidateFinishedStock,
    [switch]$ValidateReleaseOnly,
    [switch]$PreflightOnly
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$repositoryRoot = Split-Path -Parent $PSScriptRoot
$releaseManifest = Join-Path $repositoryRoot 'release-manifest.json'
if ($RequireReleaseManifest -and -not (Test-Path -LiteralPath $releaseManifest -PathType Leaf)) {
    throw 'Нет release-manifest.json. Используйте полный архив build_offline_release.ps1.'
}
if (Test-Path -LiteralPath $releaseManifest -PathType Leaf) {
    $release = Get-Content -LiteralPath $releaseManifest -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($entry in $release.files.PSObject.Properties) {
        $filePath = [System.IO.Path]::GetFullPath((Join-Path $repositoryRoot $entry.Name))
        if (-not $filePath.StartsWith($repositoryRoot + [System.IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
            throw 'Недопустимый путь в манифесте релиза.'
        }
        if (-not (Test-Path -LiteralPath $filePath -PathType Leaf) -or
            (Get-FileHash -LiteralPath $filePath -Algorithm SHA256).Hash -ne $entry.Value) {
            throw "Файл релиза отсутствует или изменен: $($entry.Name). Обновление не начато."
        }
    }
}
if ($ValidateReleaseOnly) {
    if (-not (Test-Path -LiteralPath $releaseManifest -PathType Leaf)) { throw 'Для проверки нужен release-manifest.json.' }
    Write-Host 'RELEASE_FILES_OK'
    exit 0
}
if (-not $BackupDirectory) { $BackupDirectory = Join-Path $repositoryRoot 'backups' }
$null = New-Item -ItemType Directory -Path $BackupDirectory -Force
$BackupDirectory = (Resolve-Path -LiteralPath $BackupDirectory).Path
$runId = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
$backupPath = Join-Path $BackupDirectory "$Database-$runId.zip"
$logPath = Join-Path $BackupDirectory "$Database-$runId-update.log"
$snapshotPath = Join-Path $BackupDirectory "$Database-$runId-before.json"
$verificationPath = Join-Path $BackupDirectory "$Database-$runId-verification.json"
$verificationLog = Join-Path $BackupDirectory "$Database-$runId-verification.log"
$guardPath = Join-Path $PSScriptRoot 'check_upgrade.py'
if (-not (Test-Path -LiteralPath $guardPath -PathType Leaf)) { throw 'В релизе отсутствует scripts/check_upgrade.py.' }
$httpCheckPath = Join-Path $PSScriptRoot 'check_odoo_http.py'
if (-not (Test-Path -LiteralPath $httpCheckPath -PathType Leaf)) { throw 'В релизе отсутствует scripts/check_odoo_http.py.' }
$sourceManifestPath = Join-Path $BackupDirectory "$Database-$runId-sources.json"
$sourceFiles = @{}
foreach ($module in @('cabochon_base', 'cabochon_manufacturing')) {
    $moduleRoot = Join-Path (Join-Path $repositoryRoot 'addons') $module
    foreach ($sourceFile in Get-ChildItem -LiteralPath $moduleRoot -File -Recurse) {
        if ($sourceFile.FullName -match '[\\/]__pycache__[\\/]' -or $sourceFile.Extension -in @('.pyc', '.pyo')) { continue }
        $relative = $sourceFile.FullName.Substring($moduleRoot.Length + 1).Replace('\', '/')
        $sourceFiles["$module/$relative"] = (Get-FileHash -LiteralPath $sourceFile.FullName -Algorithm SHA256).Hash
    }
}
[System.IO.File]::WriteAllText($sourceManifestPath, (@{ files = $sourceFiles } | ConvertTo-Json -Depth 5), (New-Object System.Text.UTF8Encoding($false)))
$connection = @('--db_host', $DbHost, '--db_port', $DbPort, '--db_user', $DbUser)
if ($DbPassword) { $connection += @('--db_password', $DbPassword) }
if ($Config) { $connection += @('--config', $Config) }
$operation = if ($Install) { '-i' } else { '-u' }
$updateArgs = @('-d', $Database, $operation, 'cabochon_base,cabochon_manufacturing', '--stop-after-init', '--no-http', '--max-cron-threads', '0') + $connection

function Invoke-NativeChecked {
    param([string]$Executable, [string[]]$Arguments)
    & $Executable @Arguments
    if ($LASTEXITCODE -ne 0) { throw "Команда $Executable завершилась с кодом $LASTEXITCODE. Обновление остановлено." }
}

function Invoke-NativeLogged {
    param([string]$Executable, [string[]]$Arguments, [string]$Log)
    # Windows PowerShell 5 treats native stderr as ErrorRecords on redirection.
    # Odoo normally logs INFO to stderr; only the process exit code is failure.
    $savedPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        & $Executable @Arguments *> $Log
        $commandExitCode = $LASTEXITCODE
    } finally { $ErrorActionPreference = $savedPreference }
    if ($commandExitCode -ne 0) { throw "Обновление завершилось с кодом $commandExitCode. Журнал: $Log" }
}

function Test-BackupArchive {
    param([string]$Path)
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $archive = [System.IO.Compression.ZipFile]::OpenRead($Path)
    try {
        if (-not $archive.GetEntry('dump.sql') -or -not $archive.GetEntry('manifest.json')) {
            throw 'Резервная копия не содержит dump.sql или manifest.json.'
        }
        if ($archive.GetEntry('dump.sql').Length -eq 0) { throw 'Дамп базы пуст.' }
        $manifestReader = New-Object System.IO.StreamReader($archive.GetEntry('manifest.json').Open())
        try { $null = $manifestReader.ReadToEnd() | ConvertFrom-Json } finally { $manifestReader.Dispose() }
    } finally { $archive.Dispose() }
    $hash = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
    Set-Content -LiteralPath "$Path.sha256" -Value $hash -Encoding ASCII
}

if ($OdooBin) {
    if (-not $ServiceStopped) { throw 'Для локальной Odoo остановите службу и укажите -ServiceStopped.' }
    Invoke-NativeChecked $OdooBin (@('db') + $connection + @('dump', $Database, $backupPath))
    Test-BackupArchive $backupPath
    Invoke-NativeLogged $OdooBin $updateArgs $logPath
    Write-Host "Модули обновлены. Копия: $backupPath. Запустите службу Odoo и проверьте работу пользователей."
    exit 0
}

$inspection = & docker inspect $OdooContainer
if ($LASTEXITCODE -ne 0) { throw "Не удалось прочитать контейнер $OdooContainer." }
$containerInfo = ($inspection | ConvertFrom-Json)[0]
if (-not $containerInfo.State.Running -and -not $ServiceStopped) {
    throw 'Основной контейнер уже остановлен. После проверки причины используйте -ServiceStopped для управляемого обслуживания.'
}
# docker exec bypasses the image entrypoint, which normally adds PASSWORD.
# Use the same environment credentials without printing their values.
if (-not $DbPassword) {
    $passwordSetting = @($containerInfo.Config.Env | Where-Object { $_.StartsWith('PASSWORD=') })
    if ($passwordSetting.Count -eq 1) { $connection += @('--db_password', $passwordSetting[0].Substring(9)) }
}
$updateArgs = @('-d', $Database, $operation, 'cabochon_base,cabochon_manufacturing', '--stop-after-init', '--no-http', '--max-cron-threads', '0') + $connection
if (-not $DockerNetwork) {
    $networks = @($containerInfo.NetworkSettings.Networks.PSObject.Properties.Name)
    if ($networks.Count -ne 1) { throw 'Укажите -DockerNetwork: сеть контейнера нельзя определить однозначно.' }
    $DockerNetwork = $networks[0]
}
$helper = "cabochon-update-$runId"
$helperCreated = $false
try {
    $createArgs = @('create', '--name', $helper, '--volumes-from', $OdooContainer, '--network', $DockerNetwork, '--entrypoint', 'sleep')
    if ($PreflightOnly) {
        $releaseAddons = Join-Path $repositoryRoot 'addons'
        $createArgs += @('--mount', "type=bind,source=$releaseAddons,target=/mnt/extra-addons,readonly")
    }
    foreach ($item in $containerInfo.Config.Env) { $createArgs += @('--env', $item) }
    $consolidateValue = if ($ConsolidateFinishedStock) { '1' } else { '0' }
    $createArgs += @('--env', "CABOCHON_CONSOLIDATE_FINISHED=$consolidateValue")
    if ($containerInfo.Config.User) { $createArgs += @('--user', $containerInfo.Config.User) }
    $createArgs += @($containerInfo.Image, 'infinity')
    Invoke-NativeChecked 'docker' $createArgs
    $helperCreated = $true
    Invoke-NativeChecked 'docker' @('start', $helper)
    Invoke-NativeChecked 'docker' @('cp', $guardPath, "${helper}:/tmp/cabochon-check-upgrade.py")
    Invoke-NativeChecked 'docker' @('cp', $sourceManifestPath, "${helper}:/tmp/cabochon-sources.json")
    $guardArgs = @('--database', $Database, '--snapshot', '/tmp/cabochon-before.json', '--source-manifest', '/tmp/cabochon-sources.json') + $connection
    if ($Install) { $guardArgs += '--install' }
    if ($ConsolidateFinishedStock) { $guardArgs += '--consolidate-finished' }
    Invoke-NativeLogged 'docker' (@('exec', $helper, 'python3', '/tmp/cabochon-check-upgrade.py', 'preflight') + $guardArgs) $verificationLog
    if ($PreflightOnly) {
        Write-Host "PREFLIGHT_OK. База и рабочий контейнер не изменены. Журнал: $verificationLog"
        exit 0
    }
    Invoke-NativeChecked 'docker' @('stop', '--time', '120', $OdooContainer)
    Write-Host "Работа остановлена. Создается копия $Database с filestore..."
    Invoke-NativeChecked 'docker' (@('exec', $helper, 'odoo', 'db') + $connection + @('dump', $Database, '/tmp/cabochon-backup.zip'))
    Invoke-NativeChecked 'docker' @('cp', "${helper}:/tmp/cabochon-backup.zip", $backupPath)
    Test-BackupArchive $backupPath
    Invoke-NativeLogged 'docker' (@('exec', $helper, 'python3', '/tmp/cabochon-check-upgrade.py', 'snapshot') + $guardArgs + @('--backup', '/tmp/cabochon-backup.zip')) $verificationLog
    Invoke-NativeChecked 'docker' @('cp', "${helper}:/tmp/cabochon-before.json", $snapshotPath)
    $metadata = @{ database = $Database; image = $containerInfo.Image; backup = $backupPath; created = $runId }
    $metadata | ConvertTo-Json | Set-Content -LiteralPath "$backupPath.json" -Encoding UTF8
    Write-Host "Копия проверена. Обновление модулей; журнал: $logPath"
    Invoke-NativeLogged 'docker' (@('exec', $helper, 'odoo') + $updateArgs) $logPath
    Write-Host 'Сверяются исходные строки, связи, версии модулей и файлы filestore...'
    Invoke-NativeLogged 'docker' (@('exec', $helper, 'python3', '/tmp/cabochon-check-upgrade.py', 'verify') + $guardArgs + @('--report', '/tmp/cabochon-verification.json')) $verificationLog
    Invoke-NativeChecked 'docker' @('cp', "${helper}:/tmp/cabochon-verification.json", $verificationPath)
    Invoke-NativeChecked 'docker' @('cp', $httpCheckPath, "${OdooContainer}:/tmp/cabochon-check-http.py")
    Invoke-NativeChecked 'docker' @('start', $OdooContainer)
    & docker exec $OdooContainer python3 /tmp/cabochon-check-http.py --database $Database
    if ($LASTEXITCODE -ne 0) {
        & docker stop --time 120 $OdooContainer | Out-Null
        throw 'После обновления страница входа не прошла проверку. Контейнер остановлен; смотрите журнал Docker.'
    }
    Write-Host "Модули Cabochon обновлены; контейнер запущен с новым кодом. Копия: $backupPath"
    Write-Host "Сохранность данных проверена: $verificationPath"
    Write-Host 'Проверьте вход и производственные действия. Запуск контейнера не заменяет функциональную проверку.'
} catch {
    Write-Error "Обновление прервано: $($_.Exception.Message). Если основной контейнер был остановлен, он намеренно не запускается. Копия (если создана): $backupPath. Не повторяйте обновление до проверки журнала." -ErrorAction Continue
    exit 1
} finally {
    if ($helperCreated) {
        # Keep a failed verification report too; never restore automatically.
        & docker exec $helper test -f /tmp/cabochon-verification.json
        if ($LASTEXITCODE -eq 0) { & docker cp "${helper}:/tmp/cabochon-verification.json" $verificationPath | Out-Null }
        & docker rm --force $helper | Out-Null
        if ($LASTEXITCODE -ne 0) { Write-Warning "Удалите временный контейнер $helper после диагностики." }
    }
}
