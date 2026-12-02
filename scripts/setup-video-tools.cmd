@echo off
setlocal enabledelayedexpansion
rem ============================================================
rem  research-desk: install the OPTIONAL video transcription toolchain
rem  Downloads ~760 MB (faster-whisper + yt-dlp + speech model).
rem  Requires network access. Safe to re-run: it skips finished parts.
rem ============================================================

set HERE=%~dp0
set DEST=%USERPROFILE%\.dsh\research-desk\tools
set LOG=%DEST%\setup.log
if not exist "%DEST%\models" mkdir "%DEST%\models"
> "%LOG%" echo === research-desk video toolchain setup ===
echo Installing the optional video toolchain, please wait...
echo Log file: %LOG%

rem ---------- 1. locate a Python runtime ----------
set PY=
if exist "%USERPROFILE%\.dsh\dsh-runtimes\dsh-primary-runtime\dependencies\python\python.exe" (
  set PY=%USERPROFILE%\.dsh\dsh-runtimes\dsh-primary-runtime\dependencies\python\python.exe
)
if not defined PY (
  for /d %%D in ("%USERPROFILE%\.dsh\dsh-runtimes\*") do (
    if exist "%%~D\dependencies\python\python.exe" set PY=%%~D\dependencies\python\python.exe
  )
)
if not defined PY (
  for /f "delims=" %%P in ('where python 2^>nul') do (
    if not defined PY set PY=%%P
  )
)
if not defined PY (
  >> "%LOG%" echo ERROR: no python runtime found
  echo [X] No Python runtime found. DSH ships one; make sure DSH is installed.
  exit /b 1
)
>> "%LOG%" echo python=!PY!

rem ---------- 2. already installed? ----------
set READY=1
if not exist "%DEST%\pylibs\faster_whisper" set READY=0
if not exist "%DEST%\pylibs\yt_dlp" set READY=0
if not exist "%DEST%\models\small\model.bin" set READY=0
if "!READY!"=="1" (
  echo [i] Toolchain already present - refreshing the helper script only.
  copy /Y "%HERE%video_tool.py" "%DEST%\video_tool.py" >nul 2>&1
  >> "%LOG%" echo already-installed
  echo [OK] Done.
  exit /b 0
)

rem ---------- 3. python packages ----------
echo [1/3] Installing python packages (this is the long part)...
"%PY%" -m pip install --no-warn-script-location --disable-pip-version-check --target "%DEST%\pylibs" -i https://mirrors.aliyun.com/pypi/simple/ faster-whisper yt-dlp >> "%LOG%" 2>&1
>> "%LOG%" echo pip=%errorlevel%

rem faster-whisper 1.2.x calls av.open(metadata_errors=...), removed in av 19
echo [2/3] Pinning audio decoder (av 12.3.0)...
"%PY%" -m pip install --no-warn-script-location --disable-pip-version-check --upgrade --force-reinstall --target "%DEST%\pylibs" -i https://mirrors.aliyun.com/pypi/simple/ av==12.3.0 >> "%LOG%" 2>&1
>> "%LOG%" echo av=%errorlevel%

rem ---------- 4. speech model ----------
echo [3/3] Downloading the small speech model (~461 MB)...
set MODEL=%DEST%\models\small
if not exist "%MODEL%" mkdir "%MODEL%"
set REPO=https://www.modelscope.cn/models/pengzhendong/faster-whisper-small/resolve/master
curl -sS -L -m 120  -o "%MODEL%\config.json"    "%REPO%/config.json"    >> "%LOG%" 2>&1
curl -sS -L -m 180  -o "%MODEL%\tokenizer.json" "%REPO%/tokenizer.json" >> "%LOG%" 2>&1
curl -sS -L -m 180  -o "%MODEL%\vocabulary.txt" "%REPO%/vocabulary.txt" >> "%LOG%" 2>&1
curl -sS -L -m 3600 -o "%MODEL%\model.bin"      "%REPO%/model.bin"      >> "%LOG%" 2>&1
>> "%LOG%" echo model=%errorlevel%

copy /Y "%HERE%video_tool.py" "%DEST%\video_tool.py" >> "%LOG%" 2>&1

set OK=1
if not exist "%DEST%\models\small\model.bin" set OK=0
if not exist "%DEST%\pylibs\faster_whisper" set OK=0
if not exist "%DEST%\video_tool.py" set OK=0
if "!OK!"=="0" (
  echo [X] Setup incomplete. Check the log: %LOG%
  exit /b 1
)
>> "%LOG%" echo success
echo [OK] Video toolchain installed. rd_video is ready to use.
