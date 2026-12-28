<#
.SYNOPSIS
  Zero-friction installer & updater for moviebox-stremio-addon on Windows (x64).
  Binds to 0.0.0.0:7000 and starts a free Cloudflare Quick Tunnel (HTTPS) so any
  Stremio or Nuvio device (PC, phone, TV) works immediately with zero account setup.
.EXAMPLE
  irm https://raw.githubusercontent.com/Boss17536/moviebox-stremio-addon/main/scripts/install-windows.ps1 | iex
#>
$ErrorActionPreference = 'Stop'

$Repo            = if ($env:ADDON_REPO) { $env:ADDON_REPO } else { 'Boss17536/moviebox-stremio-addon' }
$InstallDir      = if ($env:ADDON_DIR)  { $env:ADDON_DIR }  else { Join-Path $env:LOCALAPPDATA 'moviebox-stremio-addon' }
$BindAddr        = if ($env:LOCAL_ONLY -eq '1') { '127.0.0.1' } else { '0.0.0.0' }
$EnableTunnel    = ($env:DISABLE_TUNNEL -ne '1')
$AssetName       = 'moviebox-stremio-addon-windows-x86_64.exe'
$BinPath         = Join-Path $InstallDir 'moviebox-stremio-addon.exe'
$CloudflaredPath = Join-Path $InstallDir 'cloudflared.exe'
$EnvPath         = Join-Path $InstallDir '.env'
$LogPath         = Join-Path $InstallDir 'addon.log'
$ErrLogPath      = Join-Path $InstallDir 'addon.err.log'
$TunnelLogPath   = Join-Path $InstallDir 'tunnel.log'
$TunnelErrPath   = Join-Path $InstallDir 'tunnel.err.log'
$UrlFilePath     = Join-Path $InstallDir 'current-url.txt'
$LauncherPath    = Join-Path $InstallDir 'start-addon.ps1'
$StartupDir      = [Environment]::GetFolderPath('Startup')
$StartupShortcut = Join-Path $StartupDir 'MovieBox Stremio Addon.lnk'
$EnableStartup   = ($env:NO_STARTUP -ne '1')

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

function Invoke-FileDownload {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][string]$Destination
    )
    if (Get-Command curl.exe -ErrorAction SilentlyContinue) {
        & curl.exe -fSL --retry 3 --retry-delay 2 -o $Destination $Url
        if ($LASTEXITCODE -ne 0) {
            throw "Download failed (curl exit $LASTEXITCODE) for $Url"
        }
    } else {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -Uri $Url -OutFile $Destination -UseBasicParsing
    }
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

# Stop any running addon instance so the binary can be replaced cleanly
$running = Get-Process -Name 'moviebox-stremio-addon' -ErrorAction SilentlyContinue
if ($running) {
    Write-Host '[*] Stopping running moviebox-stremio-addon process...' -ForegroundColor Yellow
    $running | Stop-Process -Force
    Start-Sleep -Milliseconds 500
}

# Stop only our managed cloudflared instance (never touch unrelated tunnels)
try {
    $managedTunnels = Get-CimInstance Win32_Process -Filter "Name='cloudflared.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.ExecutablePath -eq $CloudflaredPath -or $_.CommandLine -like '*127.0.0.1:7000*' }
    foreach ($t in $managedTunnels) {
        Stop-Process -Id $t.ProcessId -Force -ErrorAction SilentlyContinue
    }
} catch {}

$DownloadUrl = "https://github.com/$Repo/releases/latest/download/$AssetName"
$SumsUrl     = "https://github.com/$Repo/releases/latest/download/SHA256SUMS.txt"
$SumsPath    = Join-Path $InstallDir 'SHA256SUMS.txt'
Write-Host "[*] Downloading latest Windows release from $DownloadUrl ..." -ForegroundColor Cyan
try {
    Invoke-FileDownload -Url $DownloadUrl -Destination $BinPath
    Invoke-FileDownload -Url $SumsUrl -Destination $SumsPath
} catch {
    Write-Host "[!] $($_.Exception.Message). Make sure a GitHub Release exists at https://github.com/$Repo/releases" -ForegroundColor Red
    exit 1
}

# Verify SHA-256 checksum against the release SHA256SUMS.txt before executing
$expectedLine = Get-Content -Path $SumsPath | Where-Object { $_ -match "\s+\*?$([regex]::Escape($AssetName))$" } | Select-Object -First 1
if (-not $expectedLine) {
    Remove-Item $BinPath, $SumsPath -Force -ErrorAction SilentlyContinue
    Write-Host "[!] SHA-256 verification failed: $AssetName not found in SHA256SUMS.txt. Aborting." -ForegroundColor Red
    exit 1
}
$expectedHash = ($expectedLine -split '\s+')[0].Trim().ToLowerInvariant()
$actualHash   = (Get-FileHash -Path $BinPath -Algorithm SHA256).Hash.ToLowerInvariant()
Remove-Item $SumsPath -Force -ErrorAction SilentlyContinue
if ($actualHash -ne $expectedHash) {
    Remove-Item $BinPath -Force -ErrorAction SilentlyContinue
    Write-Host "[!] SHA-256 mismatch! Expected $expectedHash, got $actualHash. Deleted binary and aborted." -ForegroundColor Red
    exit 1
}
Write-Host "[OK] SHA-256 verified: $actualHash" -ForegroundColor Green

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

# Optional built-in Cloudflare Quick Tunnel (default: enabled) for universal HTTPS access
$TunnelUrl = $null
$TunnelPid = $null
if ($EnableTunnel) {
    $CfUrl = 'https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-windows-amd64.exe'
    if (-not (Test-Path $CloudflaredPath) -or $env:UPDATE_TUNNEL -eq '1') {
        Write-Host '[*] Downloading Cloudflare Tunnel (cloudflared) for universal HTTPS access...' -ForegroundColor Cyan
        try {
            Invoke-FileDownload -Url $CfUrl -Destination $CloudflaredPath
        } catch {
            Write-Host "[!] Could not download cloudflared ($($_.Exception.Message)). Continuing with local/LAN URLs only." -ForegroundColor Yellow
        }
    }

    if (Test-Path $CloudflaredPath) {
        Remove-Item $TunnelLogPath, $TunnelErrPath -ErrorAction SilentlyContinue
        Write-Host '[*] Starting Cloudflare HTTPS Tunnel (takes ~5 seconds)...' -ForegroundColor Cyan
        $tunnelProc = Start-Process -FilePath $CloudflaredPath `
            -ArgumentList @('tunnel', '--no-autoupdate', '--url', 'http://127.0.0.1:7000') `
            -WorkingDirectory $InstallDir `
            -WindowStyle Hidden `
            -RedirectStandardOutput $TunnelLogPath `
            -RedirectStandardError $TunnelErrPath `
            -PassThru
        $TunnelPid = $tunnelProc.Id

        for ($i = 0; $i -lt 40; $i++) {
            Start-Sleep -Milliseconds 500
            if ($tunnelProc.HasExited) { break }
            foreach ($logFile in @($TunnelErrPath, $TunnelLogPath)) {
                if (Test-Path $logFile) {
                    $content = Get-Content -Path $logFile -Raw -ErrorAction SilentlyContinue
                    if ($content -match '(https://[a-z0-9-]+\.trycloudflare\.com)') {
                        $TunnelUrl = $Matches[1]
                        break
                    }
                }
            }
            if ($TunnelUrl) { break }
        }
    }
}

# Save a silent startup launcher script and optional Windows Startup shortcut (no admin required)
$launcherContent = @"
`$ErrorActionPreference = 'SilentlyContinue'
`$InstallDir      = '$InstallDir'
`$BinPath         = Join-Path `$InstallDir 'moviebox-stremio-addon.exe'
`$CloudflaredPath = Join-Path `$InstallDir 'cloudflared.exe'
`$EnvPath         = Join-Path `$InstallDir '.env'
`$LogPath         = Join-Path `$InstallDir 'addon.log'
`$ErrLogPath      = Join-Path `$InstallDir 'addon.err.log'
`$TunnelLogPath   = Join-Path `$InstallDir 'tunnel.log'
`$TunnelErrPath   = Join-Path `$InstallDir 'tunnel.err.log'
`$UrlFilePath     = Join-Path `$InstallDir 'current-url.txt'
`$EnableTunnel    = `$$($EnableTunnel.ToString().ToLowerInvariant())

# Stop duplicate addon / managed tunnel processes
Get-Process -Name 'moviebox-stremio-addon' -ErrorAction SilentlyContinue | Stop-Process -Force
Get-CimInstance Win32_Process -Filter "Name='cloudflared.exe'" -ErrorAction SilentlyContinue |
    Where-Object { `$_.ExecutablePath -eq `$CloudflaredPath -or `$_.CommandLine -like '*127.0.0.1:7000*' } |
    ForEach-Object { Stop-Process -Id `$_.ProcessId -Force -ErrorAction SilentlyContinue }
Start-Sleep -Milliseconds 400

if (Test-Path `$BinPath) {
    Start-Process -FilePath `$BinPath -WorkingDirectory `$InstallDir -WindowStyle Hidden ``
        -RedirectStandardOutput `$LogPath -RedirectStandardError `$ErrLogPath | Out-Null
}

if (`$EnableTunnel -and (Test-Path `$CloudflaredPath)) {
    Remove-Item `$TunnelLogPath, `$TunnelErrPath -ErrorAction SilentlyContinue
    `$tProc = Start-Process -FilePath `$CloudflaredPath ``
        -ArgumentList @('tunnel', '--no-autoupdate', '--url', 'http://127.0.0.1:7000') ``
        -WorkingDirectory `$InstallDir -WindowStyle Hidden ``
        -RedirectStandardOutput `$TunnelLogPath -RedirectStandardError `$TunnelErrPath -PassThru
    `$secretLine = Select-String -Path `$EnvPath -Pattern '^SECRET_KEY=' | Select-Object -First 1
    `$SecretKey = (`$secretLine.Line -replace '^SECRET_KEY=', '').Trim().Trim('"').Trim("'")
    for (`$i = 0; `$i -lt 40; `$i++) {
        Start-Sleep -Milliseconds 500
        if (`$tProc.HasExited) { break }
        foreach (`$f in @(`$TunnelErrPath, `$TunnelLogPath)) {
            if (Test-Path `$f) {
                `$c = Get-Content -Path `$f -Raw -ErrorAction SilentlyContinue
                if (`$c -match '(https://[a-z0-9-]+\.trycloudflare\.com)') {
                    Set-Content -Path `$UrlFilePath -Value "`$(`$Matches[1])/`$SecretKey/manifest.json" -Encoding UTF8
                    exit 0
                }
            }
        }
    }
}
"@
Set-Content -Path $LauncherPath -Value $launcherContent -Encoding UTF8

$startupConfigured = $false
if ($EnableStartup -and $StartupDir) {
    try {
        $ws = New-Object -ComObject WScript.Shell
        $sc = $ws.CreateShortcut($StartupShortcut)
        $sc.TargetPath = 'powershell.exe'
        $sc.Arguments = "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$LauncherPath`""
        $sc.WorkingDirectory = $InstallDir
        $sc.Description = 'MovieBox Stremio Addon (background server & HTTPS tunnel)'
        $sc.WindowStyle = 7
        $sc.Save()
        $startupConfigured = $true
        Write-Host "[OK] Enabled Windows Startup shortcut (no admin): $StartupShortcut" -ForegroundColor Green
    } catch {
        Write-Host "[!] Could not create Startup shortcut ($($_.Exception.Message))." -ForegroundColor Yellow
    }
}

$LanIp = Get-LanIPv4
$LocalManifest = "http://127.0.0.1:7000/$SecretKey/manifest.json"
if ($TunnelUrl) {
    Set-Content -Path $UrlFilePath -Value "$TunnelUrl/$SecretKey/manifest.json" -Encoding UTF8
} else {
    Set-Content -Path $UrlFilePath -Value $LocalManifest -Encoding UTF8
}
Write-Host ''
Write-Host '============================================================' -ForegroundColor Green
Write-Host " Running! (Addon PID $($proc.Id), listening on ${BindAddr}:7000)" -ForegroundColor Green
if ($TunnelUrl) {
    Write-Host ''
    Write-Host ' [BEST] Universal HTTPS URL (Stremio & Nuvio on PC, Phone, TV):' -ForegroundColor Cyan
    Write-Host "   $TunnelUrl/$SecretKey/manifest.json" -ForegroundColor White
    Write-Host "   (Tunnel PID $TunnelPid - note: free Quick Tunnel URL resets on PC reboot)" -ForegroundColor DarkGray
    Write-Host ''
} elseif ($EnableTunnel) {
    Write-Host " [!] Tunnel URL not ready yet. Check: $TunnelErrPath" -ForegroundColor Yellow
}
Write-Host " This PC URL (Stremio/Nuvio) : $LocalManifest" -ForegroundColor White
if ($LanIp -and $BindAddr -eq '0.0.0.0') {
    Write-Host " Home Wi-Fi LAN (Nuvio/HTTP) : http://${LanIp}:7000/$SecretKey/manifest.json" -ForegroundColor Gray
}
Write-Host " Health Check                : http://127.0.0.1:7000/$SecretKey/health" -ForegroundColor Gray
Write-Host " Saved URL file              : $UrlFilePath" -ForegroundColor Gray
Write-Host " Logs                        : $LogPath" -ForegroundColor Gray
if ($startupConfigured) {
    Write-Host " Auto-start on login         : Enabled (remove: Remove-Item '$StartupShortcut')" -ForegroundColor Gray
}
Write-Host ' Stop all                    : Stop-Process -Name moviebox-stremio-addon,cloudflared -ErrorAction SilentlyContinue' -ForegroundColor Gray
Write-Host ' Privacy                     : Keep your manifest URL private (it contains your SECRET_KEY).' -ForegroundColor Yellow
if ($BindAddr -eq '0.0.0.0' -and -not $fwConfigured -and -not $TunnelUrl) {
    Write-Host ''
    Write-Host ' [!] If LAN devices cannot connect, run once in Admin PowerShell:' -ForegroundColor Yellow
    Write-Host '     New-NetFirewallRule -DisplayName "MovieBox Stremio Addon" -Direction Inbound -Protocol TCP -LocalPort 7000 -Profile Private -Action Allow' -ForegroundColor Yellow
}
Write-Host ' Re-run this script anytime to update or get a fresh HTTPS URL.' -ForegroundColor Gray
Write-Host '============================================================' -ForegroundColor Green
