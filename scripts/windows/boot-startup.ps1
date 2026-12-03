# Boot-time startup for the quant stack: runs at power-on WITHOUT anyone signing in.
# (RETRO_2FA_2026-12-03 fix F6b. User, 2026-12-03: "Yes, build it".)
#
# WHY: on Wed 2 Dec 2026 a power loss rebooted the PC at 21:47 HKT. It then sat at the Windows
# sign-in screen for 24 h. Every quant launcher is a *logon* task, so WSL/Docker (both dashboards,
# the paper gateway, cron), the Cloudflare tunnel and the LIVE gateway all stayed down until
# someone signed in. That cost a whole US session.
#
# WHAT THIS DOES (run by the \Quant\Boot Startup task: AtStartup, S4U = "run whether user is
# logged on or not", no stored password):
#   1. Start the WSL keepalive (C:\Scripts\wsl-keepalive.ps1). WSL then brings up systemd,
#      dockerd and every restart:unless-stopped container, plus cron (weekend sleep, gateway
#      logins for PAPER). The keepalive holds Global\WSLKeepAliveMutex, so the normal logon
#      copy later is a no-op.
#   2. Start the Cloudflare tunnel supervisor (C:\cloudflared\ensure-watchdog.ps1: one-shot
#      and idempotent). This brings quant.carsonng.com / quant-live.carsonng.com back.
#   3. Wait BOOT_NOTICE_DELAY_SEC. If nobody has signed in by then (no explorer.exe), send ONE
#      critical push: the LIVE gateway needs a signed-in desktop and a YubiKey touch, which no
#      boot task can do.
#
# WHAT IT CANNOT DO: log the LIVE gateway in. That needs an interactive desktop (the IBC GUI and
# the Windows passkey dialog) and a human touch; after a reboot IBKR always requires a full 2FA.
# It still comes up at sign-in via \IBKR\Live Auto-Start, as before.
#
# Log: D:\quant\logs\boot-startup.log.  Safe to run by hand (everything it starts is idempotent).
param([int]$NoticeDelaySec = 300, [switch]$NoPush)

$ErrorActionPreference = "Continue"
$log = "D:\quant\logs\boot-startup.log"
New-Item -ItemType Directory -Force -Path (Split-Path $log) | Out-Null
function Write-BootLog([string]$m) {
    ("{0}  {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $m) | Out-File -Append -Encoding utf8 $log
}

$who = [Security.Principal.WindowsIdentity]::GetCurrent().Name
$boot = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime
$unexpected = Get-WinEvent -FilterHashtable @{LogName = 'System'; Id = 41, 6008; StartTime = $boot.AddMinutes(-5)} `
    -MaxEvents 1 -ErrorAction SilentlyContinue
$cause = if ($unexpected) { "unexpected shutdown (power loss?)" } else { "clean boot" }
Write-BootLog "=== boot-startup as $who; boot $boot; $cause"

# 1. WSL keepalive (detached; holds a Global mutex so duplicates exit at once)
$keepalive = "C:\Scripts\wsl-keepalive.ps1"
if (Test-Path $keepalive) {
    Start-Process -FilePath "powershell.exe" -WindowStyle Hidden `
        -ArgumentList '-NoProfile', '-WindowStyle', 'Hidden', '-ExecutionPolicy', 'Bypass', '-File', $keepalive
    Write-BootLog "started WSL keepalive"
} else { Write-BootLog "MISSING $keepalive" }

# 2. Cloudflare tunnel supervisor (one-shot; relaunches watchdog.ps1 -> cloudflared.exe)
$tunnel = "C:\cloudflared\ensure-watchdog.ps1"
if (Test-Path $tunnel) {
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $tunnel
    Write-BootLog "ran tunnel supervisor (exit $LASTEXITCODE)"
} else { Write-BootLog "MISSING $tunnel" }

# Wait for WSL + the dashboards, then record what came up.
$deadline = (Get-Date).AddSeconds($NoticeDelaySec)
$dash = @{}
while ((Get-Date) -lt $deadline) {
    foreach ($p in 18080, 18081) {
        if (-not $dash[$p]) {
            try { $r = Invoke-WebRequest -Uri "http://localhost:$p/favicon.ico" -UseBasicParsing -TimeoutSec 5
                  if ($r.StatusCode -eq 200) { $dash[$p] = (Get-Date -Format "HH:mm:ss") } } catch {}
        }
    }
    if ((Get-Process explorer -ErrorAction SilentlyContinue) -and $dash[18080] -and $dash[18081]) { break }
    Start-Sleep -Seconds 15
}
$paper = if ($dash[18080]) { "up $($dash[18080])" } else { "NOT up" }
$live = if ($dash[18081]) { "up $($dash[18081])" } else { "NOT up" }
$cf = if (Get-Process cloudflared -ErrorAction SilentlyContinue) { "running" } else { "NOT running" }
$signedIn = [bool](Get-Process explorer -ErrorAction SilentlyContinue)
Write-BootLog "paper dashboard $paper; live dashboard $live; cloudflared $cf; signed in: $signedIn"

# 3. One push if nobody is signed in: LIVE needs a human.
if (-not $signedIn -and -not $NoPush) {
    $msg = "PC rebooted ($cause, $boot) and is at the Windows sign-in screen. " +
           "Dashboards: paper $paper, live $live; tunnel $cf. " +
           "LIVE gateway is DOWN until you sign in and touch the YubiKey."
    $out = & wsl.exe -d Ubuntu -u cap --cd / -e bash /home/cap/quant/scripts/gateway-push.sh critical boot-not-signed-in "$msg" 2>&1
    Write-BootLog "pushed not-signed-in notice (wsl exit $LASTEXITCODE) $out"
}
Write-BootLog "=== boot-startup done"
