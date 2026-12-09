<#
.SYNOPSIS
    One-command release packaging script for phoneTyping (Windows Go pc-agent + Android slim split-ABI APKs).

.PARAMETER PCOnly
    Build only the Windows pc-agent executable.

.PARAMETER AndroidOnly
    Build only the Android release APKs.

.PARAMETER SkipPC
    Skip building the Windows pc-agent executable.

.PARAMETER SkipAndroid
    Skip building the Android release APKs.

.PARAMETER RunTests
    Run Go vet/tests and Flutter analyze/tests before building.

.PARAMETER InstallAndroid
    Automatically install the built arm64-v8a APK onto a connected USB ADB device after building.

.PARAMETER Version
    Optional semantic version string to inject into the PC binary (defaults to android-app/pubspec.yaml version).
#>
param(
    [switch]$PCOnly,
    [switch]$AndroidOnly,
    [switch]$SkipPC,
    [switch]$SkipAndroid,
    [switch]$RunTests,
    [switch]$InstallAndroid,
    [string]$Version = ''
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$distDir = Join-Path $root 'dist'

if ([string]::IsNullOrWhiteSpace($Version)) {
    $pubspecPath = Join-Path $root 'android-app\pubspec.yaml'
    if (Test-Path $pubspecPath) {
        $pubContent = Get-Content -Path $pubspecPath -Raw
        if ($pubContent -match '(?m)^version:\s*([^\s+#]+)') {
            $Version = $Matches[1]
        }
    }
    if ([string]::IsNullOrWhiteSpace($Version)) {
        $Version = '3.0.0'
    }
}
$Version = $Version -replace '^[vV]', ''
Write-Output "[INFO] Target release version: $Version"

if ($PCOnly -and $AndroidOnly) {
    throw 'Cannot specify both -PCOnly and -AndroidOnly.'
}
if ($PCOnly) {
    $SkipAndroid = $true
}
if ($AndroidOnly) {
    $SkipPC = $true
}

function Resolve-ToolPath {
    param(
        [string]$CommandName,
        [string[]]$FallbackPaths
    )
    $cmd = Get-Command $CommandName -ErrorAction SilentlyContinue
    if ($cmd) {
        return $cmd.Source
    }
    foreach ($candidate in $FallbackPaths) {
        if ($candidate -and (Test-Path $candidate)) {
            return $candidate
        }
    }
    throw "Required tool '$CommandName' was not found in PATH or fallback locations."
}

New-Item -ItemType Directory -Force -Path $distDir | Out-Null

if (-not $SkipPC) {
    $goExe = Resolve-ToolPath -CommandName 'go' -FallbackPaths @(
        'C:\Program Files\Go\bin\go.exe',
        'C:\Go\bin\go.exe'
    )
    Write-Output "[INFO] Using Go: $goExe"
    Push-Location (Join-Path $root 'pc-agent')
    $prevCgo = $env:CGO_ENABLED
    try {
        $env:CGO_ENABLED = '0'
        if ($RunTests) {
            Write-Output '[INFO] Running Go vet and unit tests...'
            & $goExe vet ./...
            if ($LASTEXITCODE -ne 0) {
                throw 'go vet failed'
            }
            & $goExe test ./...
            if ($LASTEXITCODE -ne 0) {
                throw 'go test failed'
            }
            Write-Output '[OK] Go vet and tests passed'
        }

        Write-Output "[INFO] Building slim Windows standalone desktop app v$Version (Wails v2, CGO_ENABLED=0, stripped symbols)..."
        $outExe = Join-Path $root 'pc-agent\bin\phoneTyping.exe'
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $outExe) | Out-Null
        $ldflags = "-H windowsgui -s -w -X phonetyping/pc-agent/internal/version.Version=$Version"
        & $goExe build -tags 'desktop,production' -trimpath -ldflags $ldflags -o $outExe .\cmd\agent
        if ($LASTEXITCODE -ne 0) {
            throw 'Go build failed'
        }
        $distExe = Join-Path $distDir 'phoneTyping.exe'
        Copy-Item -Force $outExe $distExe
        $info = Get-Item $outExe
        $mb = [math]::Round($info.Length / 1MB, 2)
        Write-Output "[OK] Built $outExe ($mb MB)"
        Write-Output "[OK] Copied to $distExe"
    } finally {
        if ($null -eq $prevCgo) {
            Remove-Item Env:CGO_ENABLED -ErrorAction SilentlyContinue
        } else {
            $env:CGO_ENABLED = $prevCgo
        }
        Pop-Location
    }
}

if (-not $SkipAndroid) {
    $flutterBat = Resolve-ToolPath -CommandName 'flutter' -FallbackPaths @(
        (Join-Path $env:USERPROFILE 'develop\flutter\bin\flutter.bat'),
        'C:\src\flutter\bin\flutter.bat',
        'C:\flutter\bin\flutter.bat'
    )
    Write-Output "[INFO] Using Flutter: $flutterBat"
    Push-Location (Join-Path $root 'android-app')
    try {
        if ($RunTests) {
            Write-Output '[INFO] Running Flutter analyze and tests...'
            & $flutterBat analyze
            if ($LASTEXITCODE -ne 0) {
                throw 'flutter analyze failed'
            }
            & $flutterBat test
            if ($LASTEXITCODE -ne 0) {
                throw 'flutter test failed'
            }
            Write-Output '[OK] Flutter analyze and tests passed'
        }

        Write-Output "[INFO] Building slim Android release APKs v$Version (--split-per-abi, R8 minify + shrinkResources)..."
        & $flutterBat build apk --release --split-per-abi "--build-name=$Version"
        if ($LASTEXITCODE -ne 0) {
            throw 'Flutter APK build failed'
        }

        $apkDir = Join-Path $root 'android-app\build\app\outputs\flutter-apk'
        Get-ChildItem $apkDir -Filter 'app-*-release.apk' | Sort-Object Name | ForEach-Object {
            $mb = [math]::Round($_.Length / 1MB, 2)
            Write-Output "[OK] Built $($_.Name) ($mb MB)"
        }

        $arm64Apk = Join-Path $apkDir 'app-arm64-v8a-release.apk'
        if (Test-Path $arm64Apk) {
            $distApk = Join-Path $distDir 'phoneTyping-android-arm64.apk'
            Copy-Item -Force $arm64Apk $distApk
            Write-Output "[OK] Copied arm64 APK to $distApk"
        }

        $arm32Apk = Join-Path $apkDir 'app-armeabi-v7a-release.apk'
        if (Test-Path $arm32Apk) {
            $distArm32Apk = Join-Path $distDir 'phoneTyping-android-armeabi-v7a.apk'
            Copy-Item -Force $arm32Apk $distArm32Apk
            Write-Output "[OK] Copied armeabi-v7a APK to $distArm32Apk"
        }

        if ($InstallAndroid) {
            $adbExe = Resolve-ToolPath -CommandName 'adb' -FallbackPaths @(
                (Join-Path $env:LOCALAPPDATA 'Android\Sdk\platform-tools\adb.exe')
            )
            Write-Output "[INFO] Installing $arm64Apk via $adbExe..."
            & $adbExe install -r $arm64Apk
            if ($LASTEXITCODE -ne 0) {
                throw 'adb install failed'
            }
            Write-Output '[OK] Installed latest APK to connected Android device'
        } else {
            Write-Output '[TIP] Run with -InstallAndroid to push app-arm64-v8a-release.apk to a USB-connected phone automatically'
        }
    } finally {
        Pop-Location
    }
}

$checksumTargets = Get-ChildItem -Path $distDir -File | Where-Object {
    $_.Name -in @('phoneTyping.exe', 'phoneTyping-android-arm64.apk', 'phoneTyping-android-armeabi-v7a.apk')
} | Sort-Object Name

if ($checksumTargets.Count -gt 0) {
    $sumLines = foreach ($f in $checksumTargets) {
        $hash = (Get-FileHash -Path $f.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        "$hash  $($f.Name)"
    }
    $sumFile = Join-Path $distDir 'SHA256SUMS.txt'
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllLines($sumFile, $sumLines, $utf8NoBom)
    Write-Output "[OK] Generated $sumFile"
}

Write-Output "[OK] Packaging complete. Output directory: $distDir"
