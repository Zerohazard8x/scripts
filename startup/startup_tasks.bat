@echo off

@REM Disabled low-priority launch retained near the call site it would replace.
@REM It remains disabled because STARTing cmd.exe here creates a second console window.
@REM if /I not "%SCRIPT_LOWPRIO%"=="1" (
@REM     set "SCRIPT_LOWPRIO=1"
@REM     start "" /b /wait /low /min cmd /s /c ""%~f0" %*"
@REM     exit /b %errorlevel%
@REM )

setlocal EnableExtensions EnableDelayedExpansion
call :Status "startup task setup"
set "PIP_BREAK_SYSTEM_PACKAGES=1"
set "PIP_NO_CACHE_DIR=1"
set "UV_NO_CACHE=1"
set "USER_PATH=%PATH%"

@REM Decode the internal stage argument before normal prompts so an elevated child runs only its assigned section.
set "STARTUP_ADMIN_STAGE="
if /I "%~1"=="--admin-python" set "STARTUP_ADMIN_STAGE=python"
if /I "%~1"=="--admin-programs" set "STARTUP_ADMIN_STAGE=programs"
if /I "%STARTUP_ADMIN_STAGE%"=="python" goto ADMIN_PYTHON_TASKS
if /I "%STARTUP_ADMIN_STAGE%"=="programs" goto ADMIN_PROGRAM_TASKS

@REM minescule mouse
@REM Validation marker for older launchers.

@REM Use one extra loopback ping as a broadly available delay of roughly one second.
ping 127.0.0.1 -n 2 >nul

@REM @REM Clear screen
@REM cls

@REM Ask before Python maintenance; CHOICE returns 1 for Y and 2 for N, with Y selected after five seconds.
choice /C YN /N /D Y /T 5 /M "Python? (Y/N)"
@REM CHOICE can return 255 when Task Scheduler supplies no console input; treat that as the documented default.
if errorlevel 2 if not errorlevel 3 goto NOPYTHON

for /f "delims=" %%I in ('python -c "import sys;print(sys.executable)" 2^>nul') do set "PYEXE=%%I"
for /f "delims=" %%I in ('python3.12 -c "import sys;print(sys.executable)" 2^>nul') do set "PY312EXE=%%I"

@REM Run the Python block directly when already elevated; otherwise relaunch only that stage with UAC.
call :IsAdmin
if "%errorlevel%"=="0" goto ADMIN_PYTHON_TASKS

call :RunElevatedStage python
set "rc=%errorlevel%"
if "%rc%"=="255" (
    echo Python maintenance could not obtain an elevated interactive process.
    echo Configure the scheduled task to run with highest privileges, then run it while the user is logged on.
) else if not "%rc%"=="0" echo Python stage exited with code %rc%.
goto NOPYTHON

@REM Elevated Python stage begins here; direct GOTO avoids replaying the initial prompt.
:ADMIN_PYTHON_TASKS
call :Status "Python maintenance"
set "PY_DEP_RC=0"
call :WaitForIdle
if not defined PYEXE for /f "delims=" %%I in ('python -c "import sys;print(sys.executable)" 2^>nul') do set "PYEXE=%%I"
if not exist "%PYEXE%" (
    @REM If Chocolatey exists, upgrade Python via choco
    where choco >nul 2>&1 && (
        choco upgrade python3 -y||pause
        for /f "delims=" %%I in ('set "PATH=!USER_PATH!" ^& python -c "import sys;print(sys.executable)" 2^>nul') do set "PYEXE=%%I"
    )

    if not exist "!PYEXE!" (
        echo Python executable was not found after the Chocolatey upgrade.
        pause
    )
)

if not defined PY312EXE for /f "delims=" %%I in ('python3.12 -c "import sys;print(sys.executable)" 2^>nul') do set "PY312EXE=%%I"

@REM If python in PATH, purge cache and upgrade packages
if exist "%PYEXE%" (
    call :EnsurePip "%PYEXE%"
    if errorlevel 1 goto PRIMARY_PYTHON_DONE

    "%PYEXE%" -m pip install --upgrade pip||pause
    @REM Quote the version constraint so cmd.exe does not parse its greater-than sign as output redirection.
    "%PYEXE%" -m pip install setuptools pyreadline3 yt-dlp[default,curl-cffi] "curl-cffi>=0.15.0" mutagen||pause

    @REM Install and resolve Python 3.12 through uv
    if not exist "%PY312EXE%" (
        "%PYEXE%" -m uv -V >nul 2>&1
        if errorlevel 1 (
            "%PYEXE%" -m pip install uv||pause
        )

        "%PYEXE%" -m uv python install 3.12||pause
        "%PYEXE%" -m uv python update-shell||pause

        for /f "delims=" %%I in ('"%PYEXE%" -m uv python find 3.12 2^>nul') do set "PY312EXE=%%I"
    )


    @REM Install the selected VapourSynth plugins only when the local vsrepo entry point exists.
    if exist "%ProgramFiles%\vapoursynth\vsrepo\vsrepo.py" (
        "%PYEXE%" "%ProgramFiles%\vapoursynth\vsrepo\vsrepo.py" install havsfunc mvsfunc vsrife lsmas||pause
    )

    call :UpgradeFrozenRequirements "%PYEXE%"
    if errorlevel 1 (
        set "PY_DEP_RC=!errorlevel!"
        pause
    )

    @REM @REM packages not dependencies of any other package
    @REM python -m pip install pipdeptree
    @REM python -m pipdeptree --warn silence
    @REM findstr /R "^[A-Za-z0-9_-]"
)

:PRIMARY_PYTHON_DONE

@REM If python3.12 in PATH, purge cache and upgrade packages
if exist "%PY312EXE%" (
    call :EnsurePip "%PY312EXE%"
    if errorlevel 1 goto PYTHON_MAINTENANCE_DONE

    "%PY312EXE%" -m pip install --upgrade pip||pause
    "%PY312EXE%" -m pip install whisperx ffsubsync demucs||pause

    where nvidia-smi >nul 2>&1 && (
        "%PY312EXE%" -m pip install torch torchvision torchaudio --index-url https://download.pytorch.org/whl/cu128||pause
    )

    call :UpgradeFrozenRequirements "%PY312EXE%"
    if errorlevel 1 (
        set "PY_DEP_RC=!errorlevel!"
        pause
    )
)

:PYTHON_MAINTENANCE_DONE
@REM Propagate dependency maintenance failures
set "rc=%PY_DEP_RC%"
if /I not "%STARTUP_ADMIN_STAGE%"=="python" (
    if not "%rc%"=="0" echo Python dependency maintenance exited with code %rc%.
    goto NOPYTHON
)
if not "%rc%"=="0" (
    echo A stage exited with non-zero code %rc%.
    pause
)
endlocal & exit /b %rc%

:NOPYTHON
call :Status "program installation prompt"

@REM @REM Clear screen
@REM cls

@REM Ask before package-manager upgrades; N skips directly to the shared startup stage.
choice /C YN /N /D Y /T 5 /M "Install programs? (Y/N)"
if errorlevel 2 if not errorlevel 3 goto NOPROGRAMS

@REM Keep all package-manager changes in one elevated child instead of prompting for each command.
call :IsAdmin
if "%errorlevel%"=="0" goto ADMIN_PROGRAM_TASKS

call :RunElevatedStage programs
set "rc=%errorlevel%"
if not "%rc%"=="0" (
    echo Programs stage exited with code %rc%.
    pause
)
goto NOPROGRAMS

@REM Elevated program-upgrade stage begins here; package managers generally require administrator rights.
:ADMIN_PROGRAM_TASKS
call :Status "program upgrades"
@REM Upgrade Chocolatey itself before upgrading its installed packages.
where choco >nul 2>&1
if errorlevel 1 (
    echo Chocolatey was not found in the elevated process PATH.
    pause
) else (
    choice /C YN /N /D N /T 5 /M "Upgrade primary Chocolatey packages? (Y/N)"
    if not errorlevel 2 (
        call :WaitForIdle
        choco upgrade chocolatey curl firefox ffmpeg git jq mpv nomacs peazip phantomjs vlc -y||pause
        choco upgrade 7zip aria2 adb dos2unix nano scrcpy vscode thunderbird -y||pause
    )
    
    call :WaitForIdle
    choco upgrade all -y||pause

    @REM to update choco version without installing
    @REM choco upgrade <program> --skip-powershell
)

@REM where wsl >nul 2>&1 && (
@REM     wsl --install --no-launch
@REM     wsl --update
@REM )

if /I "%STARTUP_ADMIN_STAGE%"=="programs" (endlocal & exit /b 0)

:NOPROGRAMS
call :Status "common startup tasks"

@REM Call common.bat in the current console so execution waits and its exit status can be propagated.
if exist "%~dp0common.bat" (
    @REM Disabled low-priority launch retained near the call site it would replace.
    @REM It remains disabled because START /WAIT through cmd.exe opens another console window.
    @REM start "" /wait /low /min cmd /c "%~dp0common.bat"

    call "%~dp0common.bat"
    set "rc=!errorlevel!"
) else (
    echo \*\*\* ERROR: common.bat not found! \*\*\*
    set "rc=1"
)

@REM If common.bat failed
if not "%rc%"=="0" (
    echo.
    echo common.bat exited with code %rc%. Writing to %~dp0startup_tasks.log and closing.
    >>"%~dp0startup_tasks.log" echo [%date% %time%] common.bat exited with code %rc%
    pause
    endlocal & exit /b %rc%
)

@REM @REM Success path: auto-close unless user presses Y within 5 seconds
@REM choice /C YN /N /T 5 /D N /M "Stay open? (Y/N)"
@REM if errorlevel 2 endlocal & exit /b 0
endlocal & exit /b 0
@REM cmd /k
@REM endlocal & exit /b %errorlevel%

@REM Older staged copies of common.bat ignore the switch and would run the full menu.
:WaitForIdle
findstr /X /L /C:":WaitForIdle" "%~dp0common.bat" >nul 2>&1
if not errorlevel 1 call "%~dp0common.bat" --wait-for-idle
exit /b 0

@REM Return zero when elevated and nonzero otherwise, matching normal batch errorlevel conventions.
:IsAdmin
@REM Use FLTMC as a lightweight administrator check because it fails for a standard token.
fltmc >nul 2>&1
exit /b %errorlevel%

@REM Relaunch this script through PowerShell Start-Process -Verb RunAs and wait for the selected stage.
:RunElevatedStage
@REM Pass only the requested stage to the elevated child, preventing completed sections from running twice.
set "STARTUP_ELEVATE_STAGE=%~1"
call :IsAdmin
if "%errorlevel%"=="0" exit /b 0

echo Requesting administrator approval for %STARTUP_ELEVATE_STAGE% tasks...
echo The elevated tasks will open in another window; this window will wait for them to finish.
call :Status "waiting for elevated %STARTUP_ELEVATE_STAGE% tasks"
set "STARTUP_ELEVATE_TARGET=%~f0"
@REM WaitForExit tracks only the elevated cmd process; Start-Process -Wait also tracks long-lived GUI descendants.
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "$stageArg = '--admin-' + $env:STARTUP_ELEVATE_STAGE; $target = $env:STARTUP_ELEVATE_TARGET; $cmdLine = 'set ' + [char]34 + 'PYEXE=' + $env:PYEXE + [char]34 + ' & set ' + [char]34 + 'PY312EXE=' + $env:PY312EXE + [char]34 + ' & call ' + [char]34 + $target + [char]34 + ' ' + $stageArg; try { $p = Start-Process -FilePath $env:ComSpec -ArgumentList @('/d', '/c', $cmdLine) -Verb RunAs -WindowStyle Minimized -PassThru -ErrorAction Stop; $p.WaitForExit(); exit $p.ExitCode } catch { Write-Host $_.Exception.Message; exit 1 }"
exit /b %errorlevel%

@REM Bootstrap pip for Python installations that omitted it, then verify it before package maintenance.
:EnsurePip
"%~1" -m pip --version >nul 2>&1
if not errorlevel 1 exit /b 0

echo pip was not found for %~1. Bootstrapping it with ensurepip...
"%~1" -m ensurepip --upgrade
if errorlevel 1 (
    echo pip could not be installed for %~1. Skipping package maintenance for this interpreter.
    exit /b 1
)

"%~1" -m pip --version >nul 2>&1
if errorlevel 1 (
    echo pip is still unavailable for %~1. Skipping package maintenance for this interpreter.
    exit /b 1
)
exit /b 0

@REM Upgrade an interpreter from its current package inventory while preserving dependency compatibility.
:UpgradeFrozenRequirements
call :Status "Python dependency upgrades"
setlocal DisableDelayedExpansion
"%~1" -c "import sys,pathlib; exec(pathlib.Path(sys.argv[1]).read_bytes().split(b'\n# BEGIN PYTHON',1)[1])" "%~f0"
endlocal & exit /b %errorlevel%

:Status
title Now running: %~1
echo.
echo === Now running: %~1 ===
exit /b 0
# BEGIN PYTHON
import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

from pip._vendor.packaging.requirements import Requirement
from pip._vendor.packaging.utils import canonicalize_name as key
from pip._vendor.packaging.version import Version

# Keep resolution work bounded 
BATCH_SIZE = 8
PLAN_TIMEOUT = 120


def pip(*args, capture=False, timeout=None):
    return subprocess.run(
        [sys.executable, "-Xutf8", "-m", "pip", *args],
        stdout=subprocess.PIPE if capture else None,
        timeout=timeout,
    )


def inventory():
    result = pip("inspect", capture=True)
    result.check_returncode()
    return {key(item["metadata"]["name"]): item
            for item in json.loads(result.stdout)["installed"]}


def metadata(items):
    return {name: item["metadata"] for name, item in items.items()}


def check():
    return pip("check").returncode


def active_requirements(metas):
    parsed = {name: [Requirement(s) for s in meta.get("requires_dist", [])]
                    for name, meta in metas.items()}
    extras = {name: {""} for name in metas}
    while True:
        changed = False
        active = {}
        for name, requirements in parsed.items():
            active[name] = []
            for req in requirements:
                if req.marker and not any(req.marker.evaluate({"extra": e})
                                                for e in extras[name]):
                    continue
                active[name].append(req)
                dep = extras.setdefault(key(req.name), {""})
                new = {key(e) for e in req.extras} - dep
                if new:
                    dep.update(new)
                    changed = True
        if not changed:
            return active


def conflicts(metas):
    problems = []
    for owner, reqs in active_requirements(metas).items():
        for req in reqs:
            dep = metas.get(key(req.name))
            if dep is None:
                problems.append((owner, str(req), "missing"))
            elif req.specifier and not req.specifier.contains(
                    dep["version"], prereleases=True):
                problems.append((owner, str(req), dep["version"]))
    return set(problems)


def requirement(name, version, exact=False):
    return f"{name}{''}{'==' if exact else '>='}{version}"


def write_lines(path, lines):
    path.write_text("\n".join(sorted(set(lines))) + "\n", encoding="utf-8")


def upgrade(folder):
    print(f"Checking dependency upgrades for {sys.executable}", flush=True)
    # Do not automatically uninstall packages to repair an existing conflict.
    initial = check()
    if initial:
        print("Existing dependency problems detected; automatic upgrades stopped.",
                    flush=True)
        return initial

    items = inventory()
    targets = sorted(items.keys())
    print(f"Checking {len(targets)} packages in groups of up to {BATCH_SIZE}.",
                flush=True)

    reqfile = folder / "upgrade.txt"
    constraints = folder / "constraints.txt"
    report = folder / "plan.json"
    apply_constraints = folder / "apply-constraints.txt"
    skipped = []
    updated = set()

    def attempt(names):
        nonlocal items
        current = metadata(items)
        names = [n for n in names if n in current]
        if not names:
            return 0

        def retry(reason):
            print(reason, flush=True)
            if len(names) == 1:
                skipped.append(names[0])
                print("Deferred:", names[0], flush=True)
                return 0
            mid = len(names) // 2
            return attempt(names[:mid]) or attempt(names[mid:])

        print("Checking:", ", ".join(names), flush=True)
        write_lines(reqfile, (requirement(n, current[n]["version"])
                                    for n in names))
        # Keep requirements of applications in view
        lines = []
        for owner, reqs in active_requirements(current).items():
            if owner in names:
                continue
            lines.extend(f"{r.name}{' @ ' + r.url if r.url else r.specifier}" for r in reqs)
        write_lines(constraints, lines)

        args = ("install", "--upgrade", "--upgrade-strategy", "only-if-needed",
                "-r", str(reqfile))
        report.unlink(missing_ok=True)
        try:
            rc = pip(*args, "-c", str(constraints), "--dry-run",
                        "--report", str(report), timeout=PLAN_TIMEOUT).returncode
        except subprocess.TimeoutExpired:
            return retry(f"Resolution timed out after {PLAN_TIMEOUT} seconds.")
        if rc:
            return retry(f"Resolver could not plan this group (exit {rc}).")

        plan = json.loads(report.read_bytes())["install"]
        if not plan:
            return 0
        proposed = dict(current)
        for item in plan:
            meta = item["metadata"]
            name = key(meta["name"])
            if name in current and Version(meta["version"]) < Version(current[name]["version"]):
                return retry(f"Plan would downgrade {name}.")
            proposed[name] = meta
        issues = conflicts(proposed) - conflicts(current)
        if issues:
            for owner, spec, found in sorted(issues):
                print(f"Rejected plan: {owner} requires {spec}; found {found}",
                            flush=True)
            return retry("The proposed changes would introduce dependency conflicts.")

        # Pin the entire checked plan before applying it; pip still resolves normally.
        write_lines(apply_constraints, (requirement(n, m["version"], exact=True)
                                        for n, m in proposed.items()))
        rc = pip(*args, "-c", str(constraints), "-c", str(apply_constraints)).returncode
        status = check()
        if rc or status:
            print("Installation or dependency verification failed; stopping upgrades.",
                        flush=True)
            return rc or status

        items = inventory()
        after = metadata(items)
        for name, meta in proposed.items():
            if name not in after or after[name]["version"] != meta["version"]:
                print(f"Installed version differs from the checked plan: {name}",
                            flush=True)
                return 1
        if conflicts(after) - conflicts(current):
            print("New dependency issues detected after installation; stopping.",
                        flush=True)
            return 1
        updated.update(n for n, m in after.items()
                                if n not in current or m["version"] != current[n]["version"])
        return 0

    for start in range(0, len(targets), BATCH_SIZE):
        rc = attempt(targets[start:start + BATCH_SIZE])
        if rc:
            return rc

    print(f"Upgrade summary: {len(updated)} packages changed; "
                f"{len(skipped)} packages deferred.",
                flush=True)
    if skipped:
        print("Deferred packages (could not safely resolve): "
                    + ", ".join(sorted(set(skipped))), flush=True)
    return check()


if __name__ == "__main__":
    with TemporaryDirectory(prefix="startup-upgrade-") as tmp:
        sys.exit(upgrade(Path(tmp)))