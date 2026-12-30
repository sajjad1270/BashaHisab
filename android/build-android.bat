@echo off
setlocal
cd /d "%~dp0"

where node >nul 2>nul
if errorlevel 1 (
  echo Node.js 18 or later is required.
  exit /b 1
)
where java >nul 2>nul
if errorlevel 1 (
  echo JDK 17 is required. Install JDK 17 and reopen this terminal.
  exit /b 1
)
where keytool >nul 2>nul
if errorlevel 1 (
  echo keytool was not found. Make sure JDK 17 bin is on PATH.
  exit /b 1
)
where bubblewrap >nul 2>nul
if errorlevel 1 (
  echo Installing Bubblewrap CLI 1.28.1...
  call npm install --global @bubblewrap/cli@1.28.1
  if errorlevel 1 exit /b 1
)

if not exist android.keystore (
  echo Missing android.keystore.
  echo Create it once with:
  echo keytool -genkeypair -v -keystore android.keystore -alias bashahisab -keyalg RSA -keysize 2048 -validity 10000
  exit /b 1
)

echo.
echo Updating Android project from twa-manifest.json...
echo On first use, Bubblewrap may install or configure JDK / Android SDK tools.
call bubblewrap update
if errorlevel 1 exit /b 1

echo.
echo Checking Bubblewrap environment...
call bubblewrap doctor
if errorlevel 1 (
  echo Fix the JDK / Android SDK paths shown above, then run this script again.
  exit /b 1
)

echo.
echo Building signed APK and AAB...
call bubblewrap build
if errorlevel 1 exit /b 1

echo.
echo Build complete. Check this folder for:
echo   app-release-signed.apk
echo   app-release-bundle.aab
endlocal
