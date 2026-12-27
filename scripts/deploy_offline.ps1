<#
.SYNOPSIS
Развертывает проверенный ZIP-релиз Cabochon на существующем Windows Docker.
.NOTES
Запускать из нового распакованного релиза после репетиции на копии серверной базы.
Старые исходники сохраняются отдельно. При ошибке сервис остается остановленным.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][ValidatePattern('^[A-Za-z0-9_-]+$')][string]$Database,
    [string]$OdooContainer = 'odoo19-web',
    [string]$BackupDirectory = '',
    [switch]$ConsolidateFinishedStock
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$releaseRoot = Split-Path -Parent $PSScriptRoot
$installer = Join-Path $PSScriptRoot 'install_modules.ps1'
& powershell -NoProfile -ExecutionPolicy Bypass -File $installer -Database $Database -ValidateReleaseOnly -RequireReleaseManifest
if ($LASTEXITCODE -ne 0) { throw 'Проверка файлов релиза не пройдена. Сервер не изменен.' }
$inspection = & docker inspect $OdooContainer
if ($LASTEXITCODE -ne 0) { throw 'Контейнер не найден.' }
$info = ($inspection | ConvertFrom-Json)[0]
if (-not $info.State.Running) { throw 'До развертывания выясните причину остановки существующего контейнера.' }
$mounts = @($info.Mounts | Where-Object { $_.Destination -eq '/mnt/extra-addons' -and $_.Type -eq 'bind' })
if ($mounts.Count -ne 1 -or -not $mounts[0].RW) { throw 'Нужен доступный для записи bind mount /mnt/extra-addons.' }
$bindSource = $mounts[0].Source
if ($bindSource -match '^/(?:run/desktop/mnt/host|host_mnt)/([A-Za-z])/(.*)$') {
    $bindSource = $Matches[1] + ':\' + $Matches[2].Replace('/', '\')
}
$addonsRoot = (Resolve-Path -LiteralPath $bindSource).Path.TrimEnd('\', '/')
$newAddonsRoot = (Resolve-Path -LiteralPath (Join-Path $releaseRoot 'addons')).Path.TrimEnd('\', '/')
if ($addonsRoot -eq $newAddonsRoot) { throw 'Релиз уже находится в подключенном addons. Используйте install_modules.ps1 с отдельно сохраненным предыдущим кодом.' }
if (-not $BackupDirectory) { $BackupDirectory = Join-Path $releaseRoot 'backups' }
$null = New-Item -ItemType Directory -Path $BackupDirectory -Force
$BackupDirectory = (Resolve-Path -LiteralPath $BackupDirectory).Path
if ($BackupDirectory.StartsWith($addonsRoot + '\', [StringComparison]::OrdinalIgnoreCase)) { throw 'Резервные копии должны храниться вне подключенного addons.' }
$runId = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
$previousRoot = Join-Path $BackupDirectory "$Database-$runId-previous-addons"
$null = New-Item -ItemType Directory -Path $previousRoot
$modules = @('cabochon_base', 'cabochon_manufacturing')
foreach ($module in $modules) {
    $current = (Resolve-Path -LiteralPath (Join-Path $addonsRoot $module)).Path
    if ((Split-Path -Parent $current) -ne $addonsRoot -or (Split-Path -Leaf $current) -ne $module) {
        throw 'Путь перемещения выходит за ожидаемую папку активного модуля.'
    }
    if (-not (Test-Path -LiteralPath (Join-Path $newAddonsRoot "$module/__manifest__.py"))) { throw "В релизе отсутствует модуль $module." }
}
$preflight = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $installer, '-Database', $Database,
    '-OdooContainer', $OdooContainer, '-BackupDirectory', $BackupDirectory, '-PreflightOnly', '-RequireReleaseManifest')
if ($ConsolidateFinishedStock) { $preflight += '-ConsolidateFinishedStock' }
& powershell @preflight
if ($LASTEXITCODE -ne 0) { throw 'Предварительная проверка сервера не пройдена. Сервис и старые исходники не изменены.' }
try {
    & docker stop --time 120 $OdooContainer
    if ($LASTEXITCODE -ne 0) { throw 'Не удалось остановить Odoo.' }
    foreach ($module in $modules) {
        Move-Item -LiteralPath (Join-Path $addonsRoot $module) -Destination (Join-Path $previousRoot $module)
        Copy-Item -LiteralPath (Join-Path $newAddonsRoot $module) -Destination (Join-Path $addonsRoot $module) -Recurse
    }
    @{ database = $Database; container = $OdooContainer; previous_addons = $previousRoot;
       mounted_addons = $addonsRoot; release = $releaseRoot } | ConvertTo-Json |
        Set-Content -LiteralPath (Join-Path $previousRoot 'deployment.json') -Encoding UTF8
    $arguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $installer, '-Database', $Database,
        '-OdooContainer', $OdooContainer, '-BackupDirectory', $BackupDirectory, '-ServiceStopped', '-RequireReleaseManifest')
    if ($ConsolidateFinishedStock) { $arguments += '-ConsolidateFinishedStock' }
    & powershell @arguments
    if ($LASTEXITCODE -ne 0) { throw 'Обновление базы или проверка сохранности не пройдены. Смотрите журналы.' }
    Write-Host "OFFLINE_DEPLOY_OK. Предыдущие исходники: $previousRoot"
} catch {
    Write-Error "Развертывание прервано: $($_.Exception.Message). Предыдущие исходники: $previousRoot. Не запускайте контейнер до проверки согласованности кода, базы и filestore." -ErrorAction Continue
    exit 1
}
