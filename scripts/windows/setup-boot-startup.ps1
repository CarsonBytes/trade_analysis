# One-time setup for boot-time startup (RETRO_2FA_2026-12-03 fix F6b).
# RUN ONCE FROM AN ELEVATED POWERSHELL ("Run as administrator"). Registering a task that runs
# at startup without a signed-in user needs admin rights.
#
#   powershell -ExecutionPolicy Bypass -File D:\quant\scripts\windows\setup-boot-startup.ps1
#   ... -Remove      to unregister it again
#
# Registers \Quant\Boot Startup:
#   - trigger: AtStartup, 60 s delay;
#   - principal: the current user, LogonType S4U ("run whether user is logged on or not"; NO
#     password is stored -- S4U only works for local resources, which is all this needs);
#   - action: boot-startup.ps1.
# Before registering, it SELF-TESTS that wsl.exe works from an S4U (no-desktop) task: a temporary
# task writes a marker through WSL. If that fails, nothing is registered. Boot-time WSL would not
# work on this machine, and the only option left is Windows auto sign-in (see the retro).
param([switch]$Remove)
$ErrorActionPreference = "Stop"

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
           ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { Write-Host "Run this from an elevated PowerShell (Run as administrator)." -ForegroundColor Red; exit 1 }

$path = "\Quant\"; $name = "Boot Startup"
$user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
if ($Remove) {
    Unregister-ScheduledTask -TaskPath $path -TaskName $name -Confirm:$false -ErrorAction SilentlyContinue
    Write-Host "removed $path$name"; exit 0
}

# --- self-test: can an S4U task reach WSL? ---------------------------------------------
$marker = "D:\quant\logs\boot-s4u-test.txt"
Remove-Item $marker -ErrorAction SilentlyContinue
$testName = "S4U WSL Self-Test"
$cmd = "wsl.exe -d Ubuntu -u cap --cd / -e sh -c 'echo s4u-wsl-ok `$(date -u +%FT%TZ)' > `"$marker`" 2>&1"
$act = New-ScheduledTaskAction -Execute "cmd.exe" -Argument "/c $cmd"
$pri = New-ScheduledTaskPrincipal -UserId $user -LogonType S4U -RunLevel Limited
Register-ScheduledTask -TaskPath $path -TaskName $testName -Action $act -Principal $pri -Force | Out-Null
Start-ScheduledTask -TaskPath $path -TaskName $testName
$ok = $false
for ($i = 0; $i -lt 30; $i++) {
    Start-Sleep -Seconds 2
    if ((Test-Path $marker) -and ((Get-Content $marker -Raw) -match "s4u-wsl-ok")) { $ok = $true; break }
}
Unregister-ScheduledTask -TaskPath $path -TaskName $testName -Confirm:$false
if (-not $ok) {
    $got = if (Test-Path $marker) { Get-Content $marker -Raw } else { "(no output)" }
    Write-Host "SELF-TEST FAILED: wsl.exe does not work from an S4U task here. Got: $got" -ForegroundColor Red
    Write-Host "Nothing registered. Use Windows auto sign-in instead (RETRO_2FA_2026-12-03 F6a)." -ForegroundColor Yellow
    exit 2
}
Write-Host "self-test OK: $((Get-Content $marker -Raw).Trim())" -ForegroundColor Green

# --- the real task ------------------------------------------------------------------------
$script = "D:\quant\scripts\windows\boot-startup.ps1"
$act = New-ScheduledTaskAction -Execute "powershell.exe" `
    -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$script`""
$trg = New-ScheduledTaskTrigger -AtStartup
$trg.Delay = "PT1M"
$pri = New-ScheduledTaskPrincipal -UserId $user -LogonType S4U -RunLevel Limited
# No time limit: the script exits by itself, and a time-limit stop must never kill the
# long-running processes it started (WSL keepalive, cloudflared watchdog).
$set = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew
Register-ScheduledTask -TaskPath $path -TaskName $name -Action $act -Trigger $trg -Principal $pri `
    -Settings $set -Description "Quant stack at power-on without sign-in (RETRO_2FA_2026-12-03 F6b)" -Force | Out-Null
$t = Get-ScheduledTask -TaskPath $path -TaskName $name
Write-Host ("registered {0}{1}: trigger AtStartup (+1 min), logon {2}, state {3}" -f $path, $name, $t.Principal.LogonType, $t.State) -ForegroundColor Green
Write-Host "It runs at the next boot. To try it now (safe, idempotent): Start-ScheduledTask -TaskPath '$path' -TaskName '$name'"
