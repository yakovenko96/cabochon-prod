<#
.SYNOPSIS
Создает автономный ZIP исходников Cabochon и SHA-256 без баз, секретов и Docker pull.
#>
[CmdletBinding()]
param([string]$OutputPath = '')
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = Split-Path -Parent $PSScriptRoot
if (-not $OutputPath) { $OutputPath = Join-Path $root ('backups/releases/Cabochon-' + (Get-Date -Format 'yyyyMMdd-HHmmss-fff') + '.zip') }
$OutputPath = [System.IO.Path]::GetFullPath($OutputPath)
$null = New-Item -ItemType Directory -Path (Split-Path -Parent $OutputPath) -Force
if (Test-Path -LiteralPath $OutputPath) { throw 'Архив с таким именем уже существует.' }
$files = @()
foreach ($directory in @('addons/cabochon_base', 'addons/cabochon_manufacturing', 'scripts', 'docs')) {
    $files += @(Get-ChildItem -LiteralPath (Join-Path $root $directory) -Recurse -File | Where-Object {
        $_.FullName -notmatch '[\\/]__pycache__[\\/]' -and $_.Extension -notin @('.pyc', '.pyo') -and
        ($directory.StartsWith('addons/') -or $_.Extension -in @('.py', '.ps1', '.md'))
    })
}
$files += @(Get-Item -LiteralPath (Join-Path $root 'README.md'), (Join-Path $root 'PROJECT_CONTEXT.md'))
$manifest = @{ format = 1; created = [DateTime]::UtcNow.ToString('o'); files = @{} }
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
$zip = [System.IO.Compression.ZipFile]::Open($OutputPath, [System.IO.Compression.ZipArchiveMode]::Create)
try {
    foreach ($file in $files) {
        $relative = $file.FullName.Substring($root.Length + 1).Replace('\', '/')
        $manifest.files[$relative] = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash
        $null = [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $file.FullName, $relative)
    }
    $entry = $zip.CreateEntry('release-manifest.json')
    $writer = New-Object System.IO.StreamWriter($entry.Open(), (New-Object System.Text.UTF8Encoding($false)))
    try { $writer.Write(($manifest | ConvertTo-Json -Depth 5)) } finally { $writer.Dispose() }
} finally { $zip.Dispose() }
(Get-FileHash -LiteralPath $OutputPath -Algorithm SHA256).Hash | Set-Content -LiteralPath "$OutputPath.sha256" -Encoding ASCII
Write-Host "Офлайн-релиз: $OutputPath"
Write-Host "SHA-256: $OutputPath.sha256"
Write-Host 'База и filestore не включены. Оба существующих модуля обновляются на базе самого сервера.'
