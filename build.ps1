$ErrorActionPreference="Stop"
Set-Location $PSScriptRoot
$env:TEMP='D:\Image Metadata Cleaner\Pixelproof Build\tmp'
$env:TMP=$env:TEMP
$sdk="$env:LOCALAPPDATA\Android\Sdk"
$bt="$sdk\build-tools\35.0.0"
$android="$sdk\platforms\android-35\android.jar"
function Check-Result { if ($LASTEXITCODE -ne 0) { throw "Build step failed" } }
& "$bt\aapt.exe" package -f -M AndroidManifest.xml -S res -A assets -I $android -F base.apk
Check-Result
javac -encoding UTF-8 -source 8 -target 8 -cp "$android;lib/*" -d classes Main.java Cleaner.java
Check-Result
jar cf app.jar -C classes .
Check-Result
& "$bt\d8.bat" --min-api 29 --lib $android --output . app.jar lib/metadata-extractor-2.19.0.jar lib/xmpcore-6.1.11.jar
Check-Result
& "$bt\aapt.exe" add base.apk classes.dex
Check-Result
& "$bt\zipalign.exe" -f 4 base.apk aligned.apk
Check-Result
$apk="../../outputs/DevUntag.apk"
& "$bt\apksigner.bat" sign --ks "$env:USERPROFILE\.android\debug.keystore" --ks-key-alias androiddebugkey --ks-pass pass:android --v4-signing-enabled false --out $apk aligned.apk
Check-Result
& "$bt\apksigner.bat" verify --verbose $apk
Check-Result
