param(
    [Parameter(Mandatory)][string]$SDK,
    [Parameter(Mandatory)][string]$OutputIPA
)

$ErrorActionPreference = 'Stop'
$SDK = (Resolve-Path -LiteralPath $SDK).Path
$sdkVersion = (Get-Content -LiteralPath "$SDK/SDKSettings.json" -Raw | ConvertFrom-Json).Version
$webKitFrameworks = "$SDK/System/Cryptexes/OS/System/Library/Frameworks"
$webKitSearch = if (Test-Path "$webKitFrameworks/WebKit.framework/Headers") { @('-F', $webKitFrameworks) } else { @() }
$stage = Join-Path ([IO.Path]::GetTempPath()) ("devuntag-" + [guid]::NewGuid().ToString())
$app = "$stage/Payload/DevUntag.app"

try {
    New-Item -ItemType Directory -Path $app -Force | Out-Null
    $objects = foreach ($name in 'Main', 'Cleaner') {
        $object = "$stage/$name.o"
        & clang --no-default-config -target arm64-apple-ios14.0 -isysroot $SDK @webKitSearch `
            -fobjc-arc -fblocks -Os -Wall -Werror=unguarded-availability-new -c "$PSScriptRoot/$name.m" -o $object
        if ($LASTEXITCODE) { throw "Failed to compile $name.m" }
        $object
    }

    if (Get-Command ld.lld -ErrorAction SilentlyContinue) {
        & ld.lld -flavor darwin -arch arm64 -platform_version ios 14.0 $sdkVersion -syslibroot $SDK `
            @webKitSearch -o "$app/DevUntag" -adhoc_codesign -dead_strip @objects `
            -framework UIKit -framework Foundation -framework CoreFoundation -framework CoreGraphics `
            -framework ImageIO -framework WebKit -framework PhotosUI -framework UniformTypeIdentifiers `
            "$SDK/usr/lib/libz.1.tbd" "$SDK/usr/lib/libSystem.B.tbd" "$SDK/usr/lib/libobjc.A.tbd"
    } else {
        & clang -target arm64-apple-ios14.0 -isysroot $SDK @webKitSearch `
            -o "$app/DevUntag" -Xlinker -adhoc_codesign -Xlinker -dead_strip @objects `
            -framework UIKit -framework Foundation -framework CoreFoundation -framework CoreGraphics `
            -framework ImageIO -framework WebKit -framework PhotosUI -framework UniformTypeIdentifiers `
            -lz -lobjc
    }
    if ($LASTEXITCODE) { throw 'Failed to link DevUntag' }

    Copy-Item -LiteralPath "$PSScriptRoot/Info.plist", "$PSScriptRoot/AppIcon60@2x.png", "$PSScriptRoot/AppIcon60@3x.png" -Destination $app
    Copy-Item -LiteralPath "$PSScriptRoot/Web" -Destination $app -Recurse

    & python -c @'
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo
import sys

stage, output = map(Path, sys.argv[1:])
output.parent.mkdir(parents=True, exist_ok=True)
with ZipFile(output, "w", compression=ZIP_DEFLATED) as ipa:
    for path in sorted((stage / "Payload").rglob("*")):
        if path.is_file():
            member = ZipInfo(f"{path.relative_to(stage).as_posix()}")
            member.create_system = 3
            mode = 0o755 if path.name == "DevUntag" else 0o644
            member.external_attr = (0o100000 | mode) << 16
            ipa.writestr(member, path.read_bytes(), compress_type=ZIP_DEFLATED)
'@ $stage $OutputIPA
    if ($LASTEXITCODE) { throw 'Failed to package the IPA' }
}
finally {
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    $verifiedStage = [IO.Path]::GetFullPath($stage)
    if ($verifiedStage.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase) -and
        [IO.Path]::GetFileName($verifiedStage) -match '^devuntag-[0-9a-f-]{36}$' -and
        (Test-Path -LiteralPath $verifiedStage)) {
        Remove-Item -LiteralPath $verifiedStage -Recurse -Force
    }
}
