# Embedded launcher template. Expanded by build_onefile_update.ps1.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$exitCode = 1
$transcriptStarted = $false
$runDirectory = ''
$updateLock = $null
$lockTaken = $false
try {
    $database = ''
    $container = 'odoo19-web'
    # Test overrides cannot point at Prod or another production container.
    if ($env:CABOCHON_UPDATE_TEST -eq '1') {
        if ($env:CABOCHON_UPDATE_TEST_DATABASE -notmatch '^Cabochon[A-Za-z0-9_]*Test$' -or
            $env:CABOCHON_UPDATE_TEST_CONTAINER -notmatch '^cabochon-[a-z0-9-]+$') {
            throw 'Некорректная изолированная тестовая цель.'
        }
        $database = $env:CABOCHON_UPDATE_TEST_DATABASE
        $container = $env:CABOCHON_UPDATE_TEST_CONTAINER
    } elseif ($env:CABOCHON_UPDATE_VALIDATE_ONLY -eq '1') {
        $database = 'PackageValidation'
    } else {
        while ($true) {
            $database = Read-Host 'Введите имя базы для обновления (Enter — отмена)'
            if ([string]::IsNullOrWhiteSpace($database)) {
                Write-Host 'Обновление отменено: имя базы не введено.'
                exit 0
            }
            $database = $database.Trim()
            if ($database -cmatch '^[A-Za-z0-9_-]+$') { break }
            Write-Host 'Недопустимое имя базы. Используйте латинские буквы, цифры, дефис и подчеркивание.' -ForegroundColor Yellow
        }
    }
    if ($env:CABOCHON_UPDATE_VALIDATE_ONLY -ne '1') {
        $updateLock = New-Object System.Threading.Mutex($false, "Local\CabochonUpdate-$container-$database")
        try { $lockTaken = $updateLock.WaitOne(0) } catch [System.Threading.AbandonedMutexException] {
            $lockTaken = $true
            throw 'Предыдущее обновление было прервано. Проверьте его журнал и состояние сервера перед повторным запуском.'
        }
        if (-not $lockTaken) { throw 'Обновление этого сервера уже выполняется. Дождитесь завершения первого окна.' }
    }
    $stateRoot = Join-Path $env:LOCALAPPDATA 'Cabochon'
    $runId = (Get-Date -Format 'yyyyMMdd-HHmmss-fff') + '-' + [Guid]::NewGuid().ToString('N').Substring(0, 8)
    $runDirectory = Join-Path $stateRoot "Updates/$runId"
    $releaseRoot = Join-Path $runDirectory 'release'
    $backupRoot = Join-Path $stateRoot 'Backups'
    $null = New-Item -ItemType Directory -Path $releaseRoot -Force
    Start-Transcript -LiteralPath (Join-Path $runDirectory 'update.log') | Out-Null
    $transcriptStarted = $true
    Write-Host 'Обновление Кабошонов — __CABOCHON_VERSION__' -ForegroundColor Cyan
    Write-Host "База: $database. Контейнер: $container."
    Write-Host "Журнал: $(Join-Path $runDirectory 'update.log')"
    Write-Host "Резервные копии и предыдущий код: $backupRoot"

    $payload = @'
__CABOCHON_PAYLOAD__
'@
    $bytes = [Convert]::FromBase64String($payload)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $actualHash = ([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace('-', '') } finally { $sha.Dispose() }
    if ($actualHash -ne '__CABOCHON_SHA256__') { throw 'Файл обновления поврежден: контрольная сумма встроенного релиза не совпала.' }
    $archivePath = Join-Path $runDirectory 'release.zip'
    [System.IO.File]::WriteAllBytes($archivePath, $bytes)
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $archive = [System.IO.Compression.ZipFile]::OpenRead($archivePath)
    try {
        foreach ($entry in $archive.Entries) {
            $entryPath = [System.IO.Path]::GetFullPath((Join-Path $releaseRoot $entry.FullName))
            if (-not $entryPath.StartsWith($releaseRoot + [System.IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
                throw 'Недопустимый путь во встроенном релизе.'
            }
        }
    } finally { $archive.Dispose() }
    [System.IO.Compression.ZipFile]::ExtractToDirectory($archivePath, $releaseRoot)
    if ($env:CABOCHON_UPDATE_VALIDATE_ONLY -eq '1') {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $releaseRoot 'scripts/install_modules.ps1') -Database $database -RequireReleaseManifest -ValidateReleaseOnly
        if ($LASTEXITCODE -ne 0) { throw 'Проверка файлов встроенного релиза не пройдена.' }
        Write-Host 'ONEFILE_PACKAGE_OK. Проверка завершена без обращения к базе и Docker.' -ForegroundColor Green
    } else {
        if (-not (Get-Command docker -ErrorAction SilentlyContinue)) { throw 'Docker не найден. Запустите обновление на сервере с установленным Docker Desktop.' }
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $releaseRoot 'scripts/deploy_offline.ps1') -Database $database -OdooContainer $container -BackupDirectory $backupRoot -ConsolidateFinishedStock
        if ($LASTEXITCODE -ne 0) { throw 'Обновление не завершено. Подробности находятся в журнале и папке резервных копий.' }
        Write-Host 'ONEFILE_UPDATE_OK. Обновление завершено, данные проверены, Odoo запущена.' -ForegroundColor Green
    }
    $exitCode = 0
} catch {
    Write-Host "ОШИБКА: $($_.Exception.Message)" -ForegroundColor Red
    if ($runDirectory) { Write-Host "Сохраните журнал: $(Join-Path $runDirectory 'update.log')" }
    Write-Host 'Если Odoo уже была остановлена, не запускайте ее до проверки журнала обновления.'
} finally {
    if ($transcriptStarted) { Stop-Transcript | Out-Null }
    if ($lockTaken) { $updateLock.ReleaseMutex() }
    if ($null -ne $updateLock) { $updateLock.Dispose() }
}
exit $exitCode
