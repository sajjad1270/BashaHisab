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
call bubblewrap update --skipVersionUpgrade
if errorlevel 1 exit /b 1

echo.
echo Disabling R8 minification in app\build.gradle...
powershell -NoProfile -Command "$p='app\build.gradle'; if(-not (Test-Path $p)){ exit 1 }; $t=[IO.File]::ReadAllText($p); $u=$t -replace 'minifyEnabled\s+true','minifyEnabled false' -replace 'shrinkResources\s+true','shrinkResources false'; [IO.File]::WriteAllText($p,$u,[Text.UTF8Encoding]::new($false)); if($u -match '(?m)^\s*minifyEnabled\s+true\b'){ exit 2 }"
if errorlevel 1 (
  echo Failed to disable minifyEnabled in app\build.gradle.
  exit /b 1
)

echo.
echo Checking Bubblewrap environment...
call bubblewrap doctor
if errorlevel 1 (
  echo Fix the JDK / Android SDK paths shown above, then run this script again.
  exit /b 1
)

echo.
echo Locating Android SDK build-tools...
set "BT_FILE=%TEMP%\bashahisab_bt.txt"
if exist "%BT_FILE%" del /q "%BT_FILE%"
powershell -NoProfile -Command "$c=@(); $cfg=Join-Path $env:USERPROFILE '.bubblewrap\config.json'; if(Test-Path $cfg){ try { $j=Get-Content $cfg -Raw | ConvertFrom-Json; if($j.androidSdkPath){ $c+=$j.androidSdkPath } } catch {} }; if($env:ANDROID_SDK_ROOT){ $c+=$env:ANDROID_SDK_ROOT }; if($env:ANDROID_HOME){ $c+=$env:ANDROID_HOME }; if($env:LOCALAPPDATA){ $c+=(Join-Path $env:LOCALAPPDATA 'Android\Sdk') }; foreach($s in $c){ $bt=Join-Path $s 'build-tools'; if(Test-Path $bt){ $d=@(Get-ChildItem $bt -Directory | Where-Object { (Test-Path (Join-Path $_.FullName 'zipalign.exe')) -and (Test-Path (Join-Path $_.FullName 'lib\apksigner.jar')) } | Sort-Object @{Expression={if($_.Name -match '^\d+\.\d+(\.\d+){0,2}$'){0}else{1}}}, @{Expression={if($_.Name -match '^\d+\.\d+(\.\d+){0,2}$'){[version]$_.Name}else{[version]'0.0.0'}};Descending=$true}, @{Expression={$_.Name};Descending=$true}); if($d.Count -gt 0){ [IO.File]::WriteAllText($env:BT_FILE,$d[0].FullName); break } } }"
set "BUILD_TOOLS="
if exist "%BT_FILE%" set /p BUILD_TOOLS=<"%BT_FILE%"
if exist "%BT_FILE%" del /q "%BT_FILE%"
if not defined BUILD_TOOLS (
  echo Could not find zipalign.exe and lib\apksigner.jar in Android SDK build-tools.
  exit /b 1
)
echo Using build-tools: %BUILD_TOOLS%

echo.
echo Building unsigned release APK...
call gradlew.bat assembleRelease
if errorlevel 1 exit /b 1

if not exist "app\build\outputs\apk\release\app-release-unsigned.apk" (
  echo Missing app\build\outputs\apk\release\app-release-unsigned.apk
  exit /b 1
)

echo.
echo Aligning APK...
"%BUILD_TOOLS%\zipalign.exe" -f -p 4 "app\build\outputs\apk\release\app-release-unsigned.apk" "app-release-unsigned-aligned.apk"
if errorlevel 1 exit /b 1

echo.
echo Signing APK interactively...
java -jar "%BUILD_TOOLS%\lib\apksigner.jar" sign -v --ks "android.keystore" --ks-key-alias bashahisab --out "app-release-signed.apk" "app-release-unsigned-aligned.apk"
if errorlevel 1 exit /b 1

echo.
echo Verifying signed APK...
java -jar "%BUILD_TOOLS%\lib\apksigner.jar" verify --print-certs "app-release-signed.apk"
if errorlevel 1 exit /b 1

echo.
echo Build complete. Check this folder for:
echo   app-release-signed.apk
endlocal