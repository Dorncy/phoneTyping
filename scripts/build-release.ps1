<#
.SYNOPSIS
    Build slimmed release artifacts for phoneTyping (Windows Go pc-agent + Android split-ABI APKs).
#>
param(
    [switch]$SkipPC,
    [switch]$SkipAndroid
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot

if (-not $SkipPC) {
    Write-Output '[INFO] Building slim Windows pc-agent (CGO_ENABLED=0, stripped symbols)...'
    Push-Location (Join-Path $root 'pc-agent')
    $prevCgo = $env:CGO_ENABLED
    try {
        $env:CGO_ENABLED = '0'
        $outExe = Join-Path $root 'pc-agent\bin\phoneTyping.exe'
        go build -trimpath -ldflags '-H windowsgui -s -w' -o $outExe .\cmd\agent
        if ($LASTEXITCODE -ne 0) {
            throw 'Go build failed'
        }
        $info = Get-Item $outExe
        $mb = [math]::Round($info.Length / 1MB, 2)
        Write-Output "[OK] Built $outExe ($mb MB)"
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
    Write-Output '[INFO] Building slim Android release APKs (--split-per-abi, R8 minify + shrinkResources)...'
    Push-Location (Join-Path $root 'android-app')
    try {
        flutter build apk --release --split-per-abi
        if ($LASTEXITCODE -ne 0) {
            throw 'Flutter APK build failed'
        }
        $apkDir = Join-Path $root 'android-app\build\app\outputs\flutter-apk'
        Get-ChildItem $apkDir -Filter 'app-*-release.apk' | Sort-Object Name | ForEach-Object {
            $mb = [math]::Round($_.Length / 1MB, 2)
            Write-Output "[OK] Built $($_.Name) ($mb MB)"
        }
        Write-Output '[TIP] Most modern Android phones use app-arm64-v8a-release.apk'
    } finally {
        Pop-Location
    }
}
