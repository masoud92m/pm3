#Requires -Version 5.1
<#
.SYNOPSIS
    PM3 Windows Installer, Updater, and PM2 <-> PM3 Switcher.
.DESCRIPTION
    Installs pm3.exe to %LOCALAPPDATA%\Programs\pm3 (no Administrator rights required, or %ProgramFiles%\pm3 with -System),
    adds it to PATH, configures Windows logon startup, and losslessly migrates from/to Node.js PM2 via %USERPROFILE%\.pm2.
#>
[CmdletBinding()]
param(
    [switch]$Install,
    [switch]$Update,
    [switch]$RestorePm2,
    [switch]$Shortcut,
    [switch]$Status,
    [switch]$System,
    [switch]$Yes,
    [switch]$Help
)

$ErrorActionPreference = "Stop"
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

if ($Help) {
    Write-Host @"
Usage: .\install.ps1 [OPTIONS]

Interactive installer, updater, and switcher between PM2 (Node.js) and PM3 (Rust) on Windows.
Both share ~/.pm2 (%USERPROFILE%\.pm2: dump.pm2, logs, pids, module_conf.json).

Options:
  (no args)      Show live status dashboard and interactive menu
  -Install       Install pm3.exe, add to PATH, enable startup, and migrate from PM2 to PM3
  -Update        Update installed pm3.exe binary and hot-reload PM3 daemon
  -RestorePm2    Save PM3 state and switch back to Node.js PM2
  -Shortcut      Create pm2.cmd shim forwarding `pm2` commands to `pm3.exe`
  -Status        Print current PM2 / PM3 status and exit
  -System        Install into C:\Program Files\pm3 (requires Administrator)
  -Yes           Auto-confirm prompts in non-interactive runs
  -Help          Show this help message
"@
    exit 0
}

function Test-IsAdmin {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Resolve-SourceBinary {
    $candidates = @(
        (Join-Path $ScriptDir "pm3.exe"),
        (Join-Path $ScriptDir "target\release\pm3.exe"),
        (Join-Path $ScriptDir "target\x86_64-pc-windows-msvc\release\pm3.exe"),
        (Join-Path $ScriptDir "target\aarch64-pc-windows-msvc\release\pm3.exe")
    )
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c -PathType Leaf) {
            return (Resolve-Path -LiteralPath $c).Path
        }
    }
    return $null
}

$InstallDir = if ($System) {
    if (-not (Test-IsAdmin)) {
        Write-Host "[PM3][ERROR] -System requires an elevated Administrator PowerShell window." -ForegroundColor Red
        exit 1
    }
    Join-Path $env:ProgramFiles "pm3"
} else {
    Join-Path $env:LOCALAPPDATA "Programs\pm3"
}

$DestBin = Join-Path $InstallDir "pm3.exe"
$ShimCmd = Join-Path $InstallDir "pm2.cmd"
$Pm2Home = if ($env:PM3_HOME) {
    $env:PM3_HOME
} elseif ($env:PM2_HOME) {
    $env:PM2_HOME
} else {
    Join-Path $env:USERPROFILE ".pm2"
}

function Add-ToPathIfMissing([string]$Dir, [bool]$MachineScope) {
    $scope = if ($MachineScope) { "Machine" } else { "User" }
    $current = [Environment]::GetEnvironmentVariable("Path", $scope)
    if (-not $current) { $current = "" }
    $parts = $current -split ';' | Where-Object { $_ -ne "" }
    $normDir = $Dir.TrimEnd('\')
    $exists = $false
    foreach ($p in $parts) {
        if ($p.TrimEnd('\') -ieq $normDir) {
            $exists = $true
            break
        }
    }
    if (-not $exists) {
        $newPath = if ($current.Trim() -eq "") { $Dir } else { "$current;$Dir" }
        [Environment]::SetEnvironmentVariable("Path", $newPath, $scope)
        Write-Host "[PM3] Added '$Dir' to $scope PATH." -ForegroundColor Green
    }
    if (($env:Path -split ';') -notcontains $Dir) {
        $env:Path = "$Dir;$env:Path"
    }
}

function Find-RealPm2 {
    $cmds = Get-Command pm2 -All -ErrorAction SilentlyContinue
    foreach ($c in $cmds) {
        if ($c.Source -and ($c.Source -ine $ShimCmd)) {
            return $c.Source
        }
    }
    return $null
}

function Show-StatusDashboard {
    $srcBin = Resolve-SourceBinary
    $installedVer = if (Test-Path -LiteralPath $DestBin) {
        try { (& $DestBin --version 2>$null) -join "" } catch { "installed" }
    } else {
        "not installed"
    }
    $pkgVer = if ($srcBin) {
        try { (& $srcBin --version 2>$null) -join "" } catch { "present" }
    } else {
        "not found (run cargo build --release first)"
    }
    $realPm2 = Find-RealPm2
    $dumpFile = Join-Path $Pm2Home "dump.pm2"
    $dumpState = if (Test-Path -LiteralPath $dumpFile) {
        $sz = (Get-Item -LiteralPath $dumpFile).Length
        "present ($sz bytes)"
    } else {
        "none"
    }
    $pm3PidFile = Join-Path $Pm2Home "pm3.pid"
    $pm3Proc = $null
    if (Test-Path -LiteralPath $pm3PidFile) {
        $rawPid = (Get-Content -LiteralPath $pm3PidFile -ErrorAction SilentlyContinue | Select-Object -First 1).Trim()
        if ($rawPid -match '^\d+$') {
            $pm3Proc = Get-Process -Id ([int]$rawPid) -ErrorAction SilentlyContinue
        }
    }

    Write-Host "==========================================================================" -ForegroundColor Cyan
    Write-Host "                 PM3 Windows Installer & Migration Manager                " -ForegroundColor Cyan
    Write-Host "==========================================================================" -ForegroundColor Cyan
    Write-Host ("  PM2_HOME Directory : {0}" -f $Pm2Home)
    Write-Host ("  Saved dump.pm2     : {0}" -f $dumpState)
    Write-Host ("  Package Binary     : {0}" -f $pkgVer)
    Write-Host ("  Installed PM3      : {0} ({1})" -f $installedVer, $DestBin)
    if ($pm3Proc) {
        $rssMb = [math]::Round($pm3Proc.WorkingSet64 / 1MB, 1)
        Write-Host ("  PM3 Daemon         : ONLINE (PID {0}, RAM {1} MB)" -f $pm3Proc.Id, $rssMb) -ForegroundColor Green
    } else {
        Write-Host "  PM3 Daemon         : offline" -ForegroundColor DarkGray
    }
    if ($realPm2) {
        Write-Host ("  Node.js PM2        : detected ({0})" -f $realPm2) -ForegroundColor Yellow
    } else {
        Write-Host "  Node.js PM2        : not installed" -ForegroundColor DarkGray
    }
    if (Test-Path -LiteralPath $ShimCmd) {
        Write-Host ("  `pm2` Shortcut     : active ({0} -> pm3.exe)" -f $ShimCmd) -ForegroundColor Green
    }
    Write-Host "==========================================================================" -ForegroundColor Cyan
}

function Invoke-InstallPm3 {
    $srcBin = Resolve-SourceBinary
    if (-not $srcBin) {
        throw "Could not find pm3.exe next to install.ps1 or under target\release\pm3.exe. Build first with `cargo build --release`."
    }

    $realPm2 = Find-RealPm2
    if ($realPm2) {
        Write-Host "[PM3] Saving & stopping running Node.js PM2 daemon (without uninstalling PM2)..." -ForegroundColor Cyan
        try { & $realPm2 save 2>$null | Out-Null } catch {}
        try { & $realPm2 kill 2>$null | Out-Null } catch {}
    }

    if (Test-Path -LiteralPath $DestBin) {
        try { & $DestBin save 2>$null | Out-Null } catch {}
        try { & $DestBin kill 2>$null | Out-Null } catch {}
        Start-Sleep -Milliseconds 150
    }

    New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
    Copy-Item -LiteralPath $srcBin -Destination $DestBin -Force
    Write-Host "[PM3] Installed binary to $DestBin" -ForegroundColor Green

    Add-ToPathIfMissing -Dir $InstallDir -MachineScope:$System

    if ($System) {
        & $DestBin startup windows
    } else {
        & $DestBin startup windows --user
    }

    $dumpFile = Join-Path $Pm2Home "dump.pm2"
    if (Test-Path -LiteralPath $dumpFile) {
        Write-Host "[PM3] Resurrecting saved processes under PM3..." -ForegroundColor Cyan
        & $DestBin resurrect
    } else {
        & $DestBin ping
    }
    Write-Host "`n[PM3] Installation complete! Open a new terminal or run: pm3 ls" -ForegroundColor Green
}

function Invoke-UpdatePm3 {
    $srcBin = Resolve-SourceBinary
    if (-not $srcBin) {
        throw "Could not find pm3.exe to update from."
    }
    if (Test-Path -LiteralPath $DestBin) {
        Write-Host "[PM3] Saving running PM3 process list & stopping daemon for binary update..." -ForegroundColor Cyan
        try { & $DestBin save --force 2>$null | Out-Null } catch {}
        try { & $DestBin kill 2>$null | Out-Null } catch {}
        Start-Sleep -Milliseconds 150
    }
    New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
    Copy-Item -LiteralPath $srcBin -Destination $DestBin -Force
    Add-ToPathIfMissing -Dir $InstallDir -MachineScope:$System
    $dumpFile = Join-Path $Pm2Home "dump.pm2"
    if (Test-Path -LiteralPath $dumpFile) {
        & $DestBin resurrect
    } else {
        & $DestBin ping
    }
    Write-Host "[PM3] Updated PM3 to $(& $DestBin --version)" -ForegroundColor Green
}

function Invoke-RestorePm2 {
    $realPm2 = Find-RealPm2
    if (-not $realPm2) {
        throw "Node.js PM2 was not found in PATH (`npm install -g pm2`)."
    }
    if (Test-Path -LiteralPath $DestBin) {
        Write-Host "[PM3] Saving PM3 process list back to dump.pm2 and stopping PM3..." -ForegroundColor Cyan
        try { & $DestBin save 2>$null | Out-Null } catch {}
        try { & $DestBin unstartup 2>$null | Out-Null } catch {}
        try { & $DestBin kill 2>$null | Out-Null } catch {}
    }
    if (Test-Path -LiteralPath $ShimCmd) {
        Remove-Item -LiteralPath $ShimCmd -Force -ErrorAction SilentlyContinue
    }
    Write-Host "[PM3] Resurrecting processes back under Node.js PM2..." -ForegroundColor Cyan
    & $realPm2 resurrect
    Write-Host "[PM3] Rollback to Node.js PM2 complete." -ForegroundColor Green
}

function Invoke-CreateShortcut {
    if (-not (Test-Path -LiteralPath $DestBin)) {
        Invoke-InstallPm3
    }
    $shimBody = "@echo off`r`n`"%~dp0pm3.exe`" %*`r`n"
    Set-Content -LiteralPath $ShimCmd -Value $shimBody -Encoding ASCII
    Write-Host "[PM3] Created shortcut shim: $ShimCmd -> pm3.exe" -ForegroundColor Green
}

if ($Status) {
    Show-StatusDashboard
    exit 0
}
if ($Install) {
    Invoke-InstallPm3
    exit 0
}
if ($Update) {
    Invoke-UpdatePm3
    exit 0
}
if ($RestorePm2) {
    Invoke-RestorePm2
    exit 0
}
if ($Shortcut) {
    Invoke-CreateShortcut
    exit 0
}

Show-StatusDashboard
Write-Host ""
Write-Host "  1) Install & Switch to PM3" -ForegroundColor Green
Write-Host "  2) Update PM3 Binary & Reload Daemon" -ForegroundColor Cyan
Write-Host "  3) Create `pm2` -> `pm3` Shortcut Shim" -ForegroundColor Cyan
Write-Host "  4) Rollback & Switch Back to Node.js PM2" -ForegroundColor Yellow
Write-Host "  5) Exit"
Write-Host ""
$choice = Read-Host "Select an option [1-5]"
switch ($choice.Trim()) {
    "1" { Invoke-InstallPm3 }
    "2" { Invoke-UpdatePm3 }
    "3" { Invoke-CreateShortcut }
    "4" { Invoke-RestorePm2 }
    default { Write-Host "Exited without changes." }
}
