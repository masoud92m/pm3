#Requires -Version 5.1
<#
.SYNOPSIS
    Uninstaller for PM3 on Windows. Keeps %USERPROFILE%\.pm2 dumps, backups, and logs untouched.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = "Continue"

$UserDir = Join-Path $env:LOCALAPPDATA "Programs\pm3"
$SysDir = Join-Path $env:ProgramFiles "pm3"

foreach ($dir in @($UserDir, $SysDir)) {
    $bin = Join-Path $dir "pm3.exe"
    if (Test-Path -LiteralPath $bin) {
        try { & $bin unstartup 2>$null | Out-Null } catch {}
        try { & $bin kill 2>$null | Out-Null } catch {}
        Start-Sleep -Milliseconds 150
        Remove-Item -LiteralPath $bin -Force -ErrorAction SilentlyContinue
    }
    $shim = Join-Path $dir "pm2.cmd"
    if (Test-Path -LiteralPath $shim) {
        Remove-Item -LiteralPath $shim -Force -ErrorAction SilentlyContinue
    }
    if ((Test-Path -LiteralPath $dir) -and ((Get-ChildItem -LiteralPath $dir -Force | Measure-Object).Count -eq 0)) {
        Remove-Item -LiteralPath $dir -Force -ErrorAction SilentlyContinue
    }
}

# Remove User PATH entry if present
$curPath = [Environment]::GetEnvironmentVariable("Path", "User")
if ($curPath) {
    $normUserDir = $UserDir.TrimEnd('\')
    $filtered = ($curPath -split ';' | Where-Object { $_ -ne "" -and ($_.TrimEnd('\') -ine $normUserDir) }) -join ';'
    if ($filtered -ne $curPath) {
        [Environment]::SetEnvironmentVariable("Path", $filtered, "User")
    }
}

Write-Host "[PM3] Uninstalled pm3.exe (your ~/.pm2 dumps, backups, and logs were kept untouched)." -ForegroundColor Green
