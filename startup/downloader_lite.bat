@echo off
setlocal EnableExtensions DisableDelayedExpansion

if not defined TEMP (
    echo TEMP is undefined. Startup tasks cannot continue.
    endlocal & exit /b 1
)

set "STARTUP_SYNC_SOURCE=%~f0"
set "startupScript="
if /I "%~1"=="--sync-maintenance" goto :SyncMaintenanceOnly
set "startupScript=startup_tasks_lite.bat"

@REM Keep this run's scripts and private import separate from the shared public cache.
set "downloadDir=%TEMP%\Zerohazard8x-scripts\run-%RANDOM%-%RANDOM%-%RANDOM%"
mkdir "%downloadDir%" || (endlocal & exit /b 1)

call :Status "checking startup scripts"
call :SyncScripts
if errorlevel 1 goto :syncFailed

@REM Check the required files before calling either staged batch script.
for %%F in (common.bat "%startupScript%" tasks.ps1) do (
    if not exist "%downloadDir%\%%~F" (
        echo Required startup script %%~F was not staged.
        goto :syncFailed
    )
)

@REM Use the verified common script's idle check before running the remaining tasks.
if /I not "%SCRIPT_STARTUP_IDLE_DONE%"=="1" (
    findstr /X /L /C:":WaitForIdle" "%downloadDir%\common.bat" >nul 2>&1
    if not errorlevel 1 (
        call "%downloadDir%\common.bat" --wait-for-idle --allow-cancel
        if errorlevel 2 goto :cancelled
    )
    set "SCRIPT_STARTUP_IDLE_DONE=1"
)

call :Status "running %startupScript%"
call "%downloadDir%\%startupScript%"
set "rc=%errorlevel%"
goto :cleanup

:syncFailed
echo Startup script synchronization failed.
set "rc=1"
goto :cleanup

:cancelled
echo Startup tasks cancelled.
set "rc=0"

:cleanup
call :Status "cleaning up this run"
if exist "%downloadDir%\." rmdir /s /q "%downloadDir%"
endlocal & exit /b %rc%

:Status
title Now running: %~1
echo.
echo === Now running: %~1 ===
exit /b 0

:SyncMaintenanceOnly
@REM common.bat uses this entry point when run directly from the checkout.
set "downloadDir=%~2"
if not defined downloadDir (endlocal & exit /b 1)
call :SyncScripts
endlocal & exit /b %errorlevel%

:SyncScripts
@REM Wait for Windows PowerShell to finish before running or removing its staged scripts.
set "STARTUP_SYNC_DESTINATION=%downloadDir%"
set "STARTUP_SYNC_ENTRY=%startupScript%"
start "" /b /wait "%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -Command ^
    "$ErrorActionPreference = 'Stop'; try {" ^
    "$parts = [IO.File]::ReadAllText($env:STARTUP_SYNC_SOURCE) -split '(?m)^# Embedded startup synchronization\r?$', 2;" ^
    "if ($parts.Count -ne 2) { throw 'Embedded startup synchronization code was not found.' };" ^
    "$syncArgs = @{ Destination = $env:STARTUP_SYNC_DESTINATION; LauncherDirectory = [IO.Path]::GetDirectoryName($env:STARTUP_SYNC_SOURCE) };" ^
    "if ($env:STARTUP_SYNC_ENTRY) { $syncArgs.StartupScript = $env:STARTUP_SYNC_ENTRY };" ^
    "& ([scriptblock]::Create($parts[1])) @syncArgs; exit 0" ^
    "} catch { [Console]::Error.WriteLine(('Could not prepare startup scripts: {0}' -f $_.Exception.Message)); exit 1 }"
if errorlevel 1 exit /b 1
if not errorlevel 0 exit /b 1
exit /b 0

# Embedded startup synchronization
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string]$Destination,
    [Parameter(Mandatory)] [string]$LauncherDirectory,
    [ValidateSet('startup_tasks.bat', 'startup_tasks_lite.bat')] [string]$StartupScript
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

if (-not [IO.Directory]::Exists($Destination)) {
    throw "The startup run directory is missing: $Destination"
}

function Get-GitBlobHash([byte[]]$Bytes) {
    # Git hashes the blob header and the exact file bytes, including line endings.
    $header = [Text.Encoding]::ASCII.GetBytes("blob $($Bytes.Length)`0")
    $sha1 = [Security.Cryptography.SHA1]::Create()
    try {
        return [BitConverter]::ToString($sha1.ComputeHash([byte[]]($header + $Bytes))).Replace('-', '').ToLowerInvariant()
    }
    finally {
        $sha1.Dispose()
    }
}

function Save-CachedScript([string]$Path, [byte[]]$Bytes) {
    $pending = "$Path.$([guid]::NewGuid()).tmp"
    try {
        [IO.File]::WriteAllBytes($pending, $Bytes)
        if ([IO.File]::Exists($Path)) {
            [IO.File]::Replace($pending, $Path, [NullString]::Value)
        }
        else {
            [IO.File]::Move($pending, $Path)
        }
    }
    catch [IO.IOException] {
        # Another run can update the shared cache. This run already has its verified copy.
        Write-Warning "Could not update the cache for $(Split-Path -Leaf $Path): $_"
    }
    finally {
        Remove-Item -LiteralPath $pending -Force -ErrorAction SilentlyContinue
    }
}

$repo = 'https://codeberg.org/Zerohazard8x/scripts'
$api = 'https://codeberg.org/api/v1/repos/Zerohazard8x/scripts'
$cache = Join-Path $env:TEMP 'Zerohazard8x-scripts/cache'
[void][IO.Directory]::CreateDirectory($cache)

$paths = @('tasks.ps1', 'wifi/import.ps1')
if ($StartupScript) {
    $paths = @('startup/common.bat', "startup/$StartupScript") + $paths
}

# Pin both the hash lookup and any downloads to the same revision of main.
if ($PSVersionTable.PSEdition -eq 'Desktop') {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
}
$request = @{ UseBasicParsing = $true; TimeoutSec = 30 }
$revision = (Invoke-RestMethod @request -Uri "$api/branches/main").commit.id
if ($revision -notmatch '^[0-9a-f]{40}$') {
    throw 'Codeberg did not return a valid commit ID for main.'
}

$hashes = @{}
$page = 1
do {
    $tree = Invoke-RestMethod @request -Uri "$api/git/trees/${revision}?recursive=true&page=$page"
    foreach ($entry in $tree.tree) {
        if ($entry.path -cin $paths -and $entry.type -eq 'blob' -and $entry.mode -in '100644', '100755' -and $entry.sha -match '^[0-9a-f]{40}$') {
            $hashes[$entry.path] = $entry.sha
        }
    }
    $page++
} while ($tree.truncated -and $hashes.Count -lt $paths.Count)

foreach ($repoPath in $paths) {
    $name = Split-Path -Leaf $repoPath
    $cachedFile = Join-Path $cache $name
    $stagedFile = Join-Path $Destination $name
    $expectedHash = $hashes[$repoPath]

    try {
        if (-not $expectedHash) {
            throw "No Git blob hash was found for $repoPath at $revision."
        }

        if ([IO.File]::Exists($cachedFile)) {
            $bytes = [IO.File]::ReadAllBytes($cachedFile)
            if ((Get-GitBlobHash $bytes) -eq $expectedHash) {
                Write-Host "Using cached $name"
                [IO.File]::WriteAllBytes($stagedFile, $bytes)
                continue
            }
        }

        Write-Host "Downloading $name"
        Invoke-WebRequest @request -Uri "$repo/raw/commit/$revision/$repoPath" -OutFile "$stagedFile.download"
        $bytes = [IO.File]::ReadAllBytes("$stagedFile.download")
        if ((Get-GitBlobHash $bytes) -ne $expectedHash) {
            throw "Git blob hash did not match for $repoPath at $revision."
        }
        [IO.File]::Move("$stagedFile.download", $stagedFile)
        Save-CachedScript $cachedFile $bytes
    }
    catch {
        if ($repoPath -ne 'wifi/import.ps1') { throw }
        Write-Warning "Skipping the optional public Wi-Fi import: $_"
    }
    finally {
        Remove-Item -LiteralPath "$stagedFile.download" -Force -ErrorAction SilentlyContinue
    }
}

# The scheduler's working directory can supply a private import. Keep it out of the shared cache.
$privateImport = Join-Path (Get-Location).Path 'import_private.ps1'
if (-not [IO.File]::Exists($privateImport)) {
    $privateImport = Join-Path $LauncherDirectory 'import_private.ps1'
}
if ([IO.File]::Exists($privateImport)) {
    [IO.File]::Copy($privateImport, (Join-Path $Destination 'import_private.ps1'))
}
