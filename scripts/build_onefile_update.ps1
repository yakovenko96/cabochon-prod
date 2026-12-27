<#
.SYNOPSIS
Собирает один запускаемый CMD-файл со встроенным офлайн-релизом Cabochon.
.NOTES
Готовый файл запускается двойным щелчком и спрашивает имя базы. Контейнер: odoo19-web.
#>
[CmdletBinding()]
param([string]$OutputPath = '')
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = Split-Path -Parent $PSScriptRoot
if (-not $OutputPath) { $OutputPath = Join-Path $root 'backups/releases/Cabochon-Update.cmd' }
$OutputPath = [System.IO.Path]::GetFullPath($OutputPath)
$outputDirectory = Split-Path -Parent $OutputPath
$null = New-Item -ItemType Directory -Path $outputDirectory -Force
if (Test-Path -LiteralPath $OutputPath) { throw 'Файл с таким именем уже существует. Выберите новое имя сборки.' }
$manifest = Get-Content -LiteralPath (Join-Path $root 'addons/cabochon_manufacturing/__manifest__.py') -Raw -Encoding UTF8
$versionMatch = [regex]::Match($manifest, '"version"\s*:\s*"([0-9.]+)"')
if (-not $versionMatch.Success) { throw 'Не удалось определить версию релиза.' }
$version = $versionMatch.Groups[1].Value
$payloadPath = Join-Path $outputDirectory ('onefile-payload-' + [Guid]::NewGuid().ToString('N') + '.zip')
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'build_offline_release.ps1') -OutputPath $payloadPath
if ($LASTEXITCODE -ne 0) { throw 'Не удалось собрать встроенный релиз.' }
$payload = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($payloadPath), [Base64FormattingOptions]::InsertLineBreaks)
$payloadHash = (Get-FileHash -LiteralPath $payloadPath -Algorithm SHA256).Hash
$template = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'onefile_update_template.ps1') -Raw -Encoding UTF8
$body = $template.Replace('__CABOCHON_VERSION__', $version).Replace('__CABOCHON_SHA256__', $payloadHash).Replace('__CABOCHON_PAYLOAD__', $payload)
$bootstrap = @'
@echo off
setlocal DisableDelayedExpansion
set "CABOCHON_UPDATE_FILE=%~f0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "$s=[System.IO.File]::ReadAllText($env:CABOCHON_UPDATE_FILE,[System.Text.Encoding]::UTF8).Replace([string][char]13,''); $m=[string][char]10+'#<CABOCHON_POWERSHELL>'+[string][char]10; $i=$s.IndexOf($m); if($i -lt 0){exit 1}; & ([ScriptBlock]::Create($s.Substring($i+$m.Length)))"
set "CABOCHON_UPDATE_EXIT=%ERRORLEVEL%"
echo.
if not "%CABOCHON_UPDATE_NO_PAUSE%"=="1" pause
exit /b %CABOCHON_UPDATE_EXIT%
#<CABOCHON_POWERSHELL>
'@
$content = ($bootstrap.TrimEnd() + "`n" + $body).Replace("`r`n", "`n").Replace("`n", "`r`n")
[System.IO.File]::WriteAllText($OutputPath, $content, (New-Object System.Text.UTF8Encoding($false)))
Write-Host "Готов один файл: $OutputPath"
Write-Host "Версия: $version. Для переноса и запуска нужен только этот CMD-файл."
