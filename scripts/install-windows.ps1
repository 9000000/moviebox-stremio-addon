<#
.SYNOPSIS
  Zero-friction installer & updater for moviebox-stremio-addon on Windows (x64).
  Binds to 0.0.0.0:7000 by default so any device on your home Wi-Fi can connect.
.EXAMPLE
  irm https://raw.githubusercontent.com/Boss17536/moviebox-stremio-addon/main/scripts/install-windows.ps1 | iex
#>
$ErrorActionPreference = 'Stop'

$Repo       = if ($env:ADDON_REPO) { $env:ADDON_REPO } else { 'Boss17536/moviebox-stremio-addon' }
$InstallDir = if ($env:ADDON_DIR)  { $env:ADDON_DIR }  else { Join-Path $env:LOCALAPPDATA 'moviebox-stremio-addon' }
$BindAddr   = if ($env:LOCAL_ONLY -eq '1') { '127.0.0.1' } else { '0.0.0.0' }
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

function Get-LanIPv4 {
    try {
        $route = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
            Sort-Object RouteMetric, InterfaceMetric |
            Select-Object -First 1
        if ($route) {
            $ip = Get-NetIPAddress -InterfaceIndex $route.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' } |
                Select-Object -First 1 -ExpandProperty IPAddress
            if ($ip) { return $ip }
        }
        $fallback = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' } |
            Select-Object -First 1 -ExpandProperty IPAddress
        if ($fallback) { return $fallback }
    } catch {}
    return $null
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
if (Get-Command curl.exe -ErrorAction SilentlyContinue) {
    & curl.exe -fSL --retry 3 --retry-delay 2 -o $BinPath $DownloadUrl
    if ($LASTEXITCODE -ne 0) {
        Write-Host "[!] Download failed (exit $LASTEXITCODE). Make sure a GitHub Release exists at https://github.com/$Repo/releases" -ForegroundColor Red
        exit 1
    }
} else {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    Invoke-WebRequest -Uri $DownloadUrl -OutFile $BinPath -UseBasicParsing
}

# Create .env on first install; preserve existing SECRET_KEY on updates and enable LAN binding
if (Test-Path $EnvPath) {
    Write-Host "[*] Keeping existing .env at $EnvPath" -ForegroundColor Green
    $rawEnv = Get-Content -Path $EnvPath -Raw
    if ($BindAddr -eq '0.0.0.0' -and $rawEnv -match '(?m)^BIND_ADDR=127\.0\.0\.1\s*$') {
        $rawEnv = $rawEnv -replace '(?m)^BIND_ADDR=127\.0\.0\.1\s*$', 'BIND_ADDR=0.0.0.0'
        Set-Content -Path $EnvPath -Value $rawEnv -Encoding UTF8
        Write-Host '[*] Updated BIND_ADDR to 0.0.0.0 for Home Wi-Fi / LAN access' -ForegroundColor Cyan
    }
    $secretLine = Select-String -Path $EnvPath -Pattern '^SECRET_KEY=' | Select-Object -First 1
    $SecretKey = ($secretLine.Line -replace '^SECRET_KEY=', '').Trim().Trim('"').Trim("'")
} else {
    $SecretKey = New-RandomHex64
    $envContent = @"
SECRET_KEY=$SecretKey
BIND_ADDR=$BindAddr
PORT=7000
DIRECT_LINK_MODE=false
SQLITE_PATH=./data/moviebox_addon.db
RUST_LOG=info
"@
    Set-Content -Path $EnvPath -Value $envContent -Encoding UTF8
    Write-Host "[*] Created .env with a new 64-char SECRET_KEY at $EnvPath" -ForegroundColor Green
}

# Allow inbound TCP 7000 on Private (Home) networks if running elevated
$fwConfigured = $false
if ($BindAddr -eq '0.0.0.0') {
    $isAdmin = ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if ($isAdmin) {
        if (-not (Get-NetFirewallRule -DisplayName 'MovieBox Stremio Addon' -ErrorAction SilentlyContinue)) {
            New-NetFirewallRule -DisplayName 'MovieBox Stremio Addon' -Direction Inbound -Protocol TCP -LocalPort 7000 -Profile Private -Action Allow | Out-Null
            Write-Host '[*] Added Windows Firewall rule for TCP port 7000 (Private/Home network)' -ForegroundColor Green
        }
        $fwConfigured = $true
    }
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

$LanIp = Get-LanIPv4
$LocalManifest = "http://127.0.0.1:7000/$SecretKey/manifest.json"
Write-Host ''
Write-Host '============================================================' -ForegroundColor Green
Write-Host " Running! (PID $($proc.Id), listening on $BindAddr:7000)" -ForegroundColor Green
Write-Host " This PC URL         : $LocalManifest" -ForegroundColor White
if ($LanIp -and $BindAddr -eq '0.0.0.0') {
    Write-Host " Home Wi-Fi / LAN URL: http://${LanIp}:7000/$SecretKey/manifest.json" -ForegroundColor Cyan
}
Write-Host " Health Check        : http://127.0.0.1:7000/$SecretKey/health" -ForegroundColor Gray
Write-Host " Logs                : $LogPath" -ForegroundColor Gray
Write-Host ' Stop command        : Stop-Process -Name moviebox-stremio-addon' -ForegroundColor Gray
if ($BindAddr -eq '0.0.0.0' -and -not $fwConfigured) {
    Write-Host ''
    Write-Host ' [!] If other devices on your Wi-Fi cannot connect, run once in Admin PowerShell:' -ForegroundColor Yellow
    Write-Host '     New-NetFirewallRule -DisplayName "MovieBox Stremio Addon" -Direction Inbound -Protocol TCP -LocalPort 7000 -Profile Private -Action Allow' -ForegroundColor Yellow
}
Write-Host ' Re-run this script anytime to update to the latest release.' -ForegroundColor Gray
Write-Host '============================================================' -ForegroundColor Green
