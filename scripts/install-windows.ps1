<#
.SYNOPSIS
  Zero-friction installer & updater for moviebox-stremio-addon on Windows (x64).
.EXAMPLE
  irm https://raw.githubusercontent.com/Boss17536/moviebox-stremio-addon/main/scripts/install-windows.ps1 | iex
#>
$ErrorActionPreference = 'Stop'

$Repo       = if ($env:ADDON_REPO) { $env:ADDON_REPO } else { 'Boss17536/moviebox-stremio-addon' }
$InstallDir = if ($env:ADDON_DIR)  { $env:ADDON_DIR }  else { Join-Path $env:LOCALAPPDATA 'moviebox-stremio-addon' }
$AssetName  = 'moviebox-stremio-addon-windows-x86_64.exe'
$BinPath    = Join-Path $InstallDir 'moviebox-stremio-addon.exe'
$EnvPath    = Join-Path $InstallDir '.env'
$LogPath    = Join-Path $InstallDir 'addon.log'
$ErrLogPath = Join-Path $InstallDir 'addon.err.log'

function New-RandomHex64 {
    $bytes = New-Object byte[] 32
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $rng.GetBytes($bytes)
    } finally {
        $rng.Dispose()
    }
    return ([System.BitConverter]::ToString($bytes) -replace '-', '').ToLowerInvariant()
}

New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
New-Item -ItemType Directory -Force -Path (Join-Path $InstallDir 'data') | Out-Null

# Stop any running instance so the binary can be replaced cleanly
$running = Get-Process -Name 'moviebox-stremio-addon' -ErrorAction SilentlyContinue
if ($running) {
    Write-Host '[*] Stopping running moviebox-stremio-addon process...' -ForegroundColor Yellow
    $running | Stop-Process -Force
    Start-Sleep -Milliseconds 500
}

$DownloadUrl = "https://github.com/$Repo/releases/latest/download/$AssetName"
Write-Host "[*] Downloading latest Windows release from $DownloadUrl ..." -ForegroundColor Cyan
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
Invoke-WebRequest -Uri $DownloadUrl -OutFile $BinPath -UseBasicParsing

# Create .env on first install; preserve existing SECRET_KEY on updates
if (Test-Path $EnvPath) {
    Write-Host "[*] Keeping existing .env at $EnvPath" -ForegroundColor Green
    $secretLine = Select-String -Path $EnvPath -Pattern '^SECRET_KEY=' | Select-Object -First 1
    $SecretKey = ($secretLine.Line -replace '^SECRET_KEY=', '').Trim().Trim('"').Trim("'")
} else {
    $SecretKey = New-RandomHex64
    $envContent = @"
SECRET_KEY=$SecretKey
BIND_ADDR=127.0.0.1
PORT=7000
DIRECT_LINK_MODE=false
SQLITE_PATH=./data/moviebox_addon.db
RUST_LOG=info
"@
    Set-Content -Path $EnvPath -Value $envContent -Encoding UTF8
    Write-Host "[*] Created .env with a new 64-char SECRET_KEY at $EnvPath" -ForegroundColor Green
}

Write-Host '[*] Starting moviebox-stremio-addon in the background...' -ForegroundColor Cyan
$proc = Start-Process -FilePath $BinPath `
    -WorkingDirectory $InstallDir `
    -WindowStyle Hidden `
    -RedirectStandardOutput $LogPath `
    -RedirectStandardError $ErrLogPath `
    -PassThru

Start-Sleep -Seconds 1
if ($proc.HasExited) {
    Write-Host "[!] Process exited early (code $($proc.ExitCode)). Check $ErrLogPath" -ForegroundColor Red
    exit 1
}

$ManifestUrl = "http://127.0.0.1:7000/$SecretKey/manifest.json"
Write-Host ''
Write-Host '============================================================' -ForegroundColor Green
Write-Host " Running! (PID $($proc.Id))" -ForegroundColor Green
Write-Host " Stremio Desktop URL : $ManifestUrl" -ForegroundColor White
Write-Host " Health Check        : http://127.0.0.1:7000/$SecretKey/health" -ForegroundColor Gray
Write-Host " Logs                : $LogPath" -ForegroundColor Gray
Write-Host ' Stop command        : Stop-Process -Name moviebox-stremio-addon' -ForegroundColor Gray
Write-Host ' Re-run this script anytime to update to the latest release.' -ForegroundColor Gray
Write-Host '============================================================' -ForegroundColor Green
