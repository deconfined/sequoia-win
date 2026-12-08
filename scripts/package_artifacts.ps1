<#
.SYNOPSIS
    Packages staged Sequoia PGP Windows builds into portable .zip archives,
    a combined suite .zip, a WiX v5 .msi installer, and SHA256SUMS.txt.
.DESCRIPTION
    Supports packaging either a single staged package (-Package <id>) or the
    full suite (default, builds per-package zips + suite zip + WiX MSI + checksums).
#>

[CmdletBinding()]
param(
    [string]$ReleaseVersion = "0.1.0",
    [string]$StageDir = "dist/stage",
    [string]$SourceBundleDir = "dist/sources",
    [string]$OutDir = "dist/release",
    [string]$Target = "x86_64-pc-windows-msvc",
    [string]$Package = "",
    [switch]$SkipMsi
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function ConvertTo-MsiVersion {
    param([Parameter(Mandatory = $true)][string]$RawVersion)

    $clean = $RawVersion.TrimStart("v", "V")
    # Strip pre-release/build metadata if present.
    $clean = ($clean -split '[-+]')[0]
    $parts = $clean.Split(".")

    if ($parts.Length -lt 3) {
        throw "ReleaseVersion '$RawVersion' must have at least 3 numeric components (e.g. 1.5.1 or 2026.12.7)."
    }

    $major = [int]$parts[0]
    $minor = [int]$parts[1]
    $build = [int]$parts[2]

    # MSI ProductVersion requires Major <= 255, Minor <= 255, Build <= 65535.
    # Map 4-digit CalVer years (e.g. 2026.12.7) to 2-digit year (26.12.7).
    if ($major -ge 2000) {
        $major = $major - 2000
    }
    if ($major -lt 0 -or $major -gt 255 -or $minor -lt 0 -or $minor -gt 255 -or $build -lt 0 -or $build -gt 65535) {
        throw "Computed MSI version '$major.$minor.$build' from '$RawVersion' exceeds Windows Installer limits (255.255.65535)."
    }

    return "$major.$minor.$build"
}

function Copy-TreeContent {
    param(
        [Parameter(Mandatory = $true)][string]$SourceDir,
        [Parameter(Mandatory = $true)][string]$DestDir
    )
    if (-not (Test-Path $SourceDir)) { return }
    New-Item -ItemType Directory -Path $DestDir -Force | Out-Null
    Copy-Item -Path (Join-Path $SourceDir "*") -Destination $DestDir -Recurse -Force
}

function New-ZipArchiveClean {
    param(
        [Parameter(Mandatory = $true)][string]$SourceDir,
        [Parameter(Mandatory = $true)][string]$ZipPath
    )
    if (Test-Path $ZipPath) { Remove-Item -Path $ZipPath -Force }
    Compress-Archive -Path (Join-Path $SourceDir "*") -DestinationPath $ZipPath -CompressionLevel Optimal
    Write-Host "[zip] Created $ZipPath" -ForegroundColor Green
}

$repoRoot = (Get-Location).Path
$stageRootAbs = Join-Path $repoRoot $StageDir
$outAbs = Join-Path $repoRoot $OutDir
$sourceBundleAbs = Join-Path $repoRoot $SourceBundleDir

New-Item -ItemType Directory -Path $outAbs -Force | Out-Null

if (-not (Test-Path $stageRootAbs)) {
    throw "Stage directory not found: $stageRootAbs"
}

$stagedDirs = if ($Package) {
    $d = Join-Path $stageRootAbs $Package
    if (-not (Test-Path $d)) { throw "Staged package directory not found: $d" }
    @(Get-Item $d)
} else {
    @(Get-ChildItem -Path $stageRootAbs -Directory | Sort-Object Name)
}

if ($stagedDirs.Count -eq 0) {
    throw "No staged packages found in $stageRootAbs"
}

# 1. Build per-package portable ZIP archives.
foreach ($dir in $stagedDirs) {
    $metaPath = Join-Path $dir.FullName "package-meta.json"
    if (-not (Test-Path $metaPath)) {
        Write-Warning "Skipping $($dir.Name): missing package-meta.json"
        continue
    }
    $meta = Get-Content -Raw -Path $metaPath | ConvertFrom-Json
    $pkg = $meta.package

    $zipStage = Join-Path $outAbs ("_tmp_zip_" + $pkg.id)
    if (Test-Path $zipStage) { Remove-Item -Path $zipStage -Recurse -Force }
    $innerRoot = Join-Path $zipStage ("$($pkg.id)-$($pkg.version)-$Target")
    Copy-TreeContent -SourceDir (Join-Path $dir.FullName "files") -DestDir $innerRoot

    if ($pkg.id -eq "sequoia-octopus-librnp") {
        $tbReadme = Join-Path $repoRoot "packaging\README-THUNDERBIRD.txt"
        if (Test-Path $tbReadme) {
            Copy-Item -Path $tbReadme -Destination (Join-Path $innerRoot "thunderbird\README-THUNDERBIRD.txt") -Force
        }
    }

    $zipName = "$($pkg.id)-$($pkg.version)-$Target.zip"
    New-ZipArchiveClean -SourceDir $zipStage -ZipPath (Join-Path $outAbs $zipName)
    Remove-Item -Path $zipStage -Recurse -Force
}

# Copy corresponding copyleft source tarballs into release output directory if present.
if (Test-Path $sourceBundleAbs) {
    $tarballs = if ($Package) {
        @(Get-ChildItem -Path $sourceBundleAbs -Filter "$Package-*-source.tar.gz" -ErrorAction SilentlyContinue)
    } else {
        @(Get-ChildItem -Path $sourceBundleAbs -Filter "*-source.tar.gz" -ErrorAction SilentlyContinue)
    }
    foreach ($tb in $tarballs) {
        Copy-Item -Path $tb.FullName -Destination (Join-Path $outAbs $tb.Name) -Force
    }
}

# 2. If packaging the full suite (no -Package filter), assemble suite ZIP + WiX MSI.
if (-not $Package) {
    $suiteCleanVer = $ReleaseVersion.TrimStart("v", "V")
    $suiteStage = Join-Path $outAbs "_tmp_suite_root"
    if (Test-Path $suiteStage) { Remove-Item -Path $suiteStage -Recurse -Force }
    New-Item -ItemType Directory -Path $suiteStage -Force | Out-Null

    foreach ($dir in $stagedDirs) {
        Copy-TreeContent -SourceDir (Join-Path $dir.FullName "files") -DestDir $suiteStage
    }

    # Ensure completions/powershell and thunderbird readme exist for WiX harvesting.
    New-Item -ItemType Directory -Path (Join-Path $suiteStage "completions\powershell") -Force | Out-Null
    $tbDir = Join-Path $suiteStage "thunderbird"
    if (Test-Path $tbDir) {
        Copy-Item -Path (Join-Path $repoRoot "packaging\README-THUNDERBIRD.txt") -Destination (Join-Path $tbDir "README-THUNDERBIRD.txt") -Force
    }

    # Build combined portable suite ZIP.
    $suiteZipWrap = Join-Path $outAbs "_tmp_suite_zip_wrap"
    if (Test-Path $suiteZipWrap) { Remove-Item -Path $suiteZipWrap -Recurse -Force }
    $suiteInner = Join-Path $suiteZipWrap ("sequoia-pgp-suite-$suiteCleanVer-$Target")
    Copy-TreeContent -SourceDir $suiteStage -DestDir $suiteInner
    New-ZipArchiveClean -SourceDir $suiteZipWrap -ZipPath (Join-Path $outAbs "sequoia-pgp-suite-$suiteCleanVer-$Target.zip")
    Remove-Item -Path $suiteZipWrap -Recurse -Force

    # Build WiX v5 MSI installer unless skipped.
    if (-not $SkipMsi) {
        $wix = Get-Command wix.exe -ErrorAction SilentlyContinue
        if (-not $wix) {
            throw "wix.exe not found on PATH. Install WiX v5 via 'dotnet tool install --global wix --version 5.0.2' and add WixToolset.UI.wixext."
        }

        $msiVersion = ConvertTo-MsiVersion -RawVersion $ReleaseVersion
        $msiArch = switch -Wildcard ($Target) {
            "x86_64-*"  { "x64" }
            "aarch64-*" { "arm64" }
            "i686-*"    { "x86" }
            default     { "x64" }
        }
        $msiPath = Join-Path $outAbs "sequoia-pgp-$suiteCleanVer-$Target.msi"
        $wxsPath = Join-Path $repoRoot "packaging\wix\SequoiaPGP.wxs"
        $licenseRtf = Join-Path $repoRoot "packaging\wix\License.rtf"

        Write-Host "[wix] Building MSI v$msiVersion ($msiArch) -> $msiPath" -ForegroundColor Cyan
        & $wix.Source build `
            -arch $msiArch `
            -ext WixToolset.UI.wixext `
            -d "MsiVersion=$msiVersion" `
            -d "SuiteRoot=$suiteStage" `
            -d "LicenseRtf=$licenseRtf" `
            -o $msiPath `
            $wxsPath

        if ($LASTEXITCODE -ne 0) {
            throw "wix build failed with exit code $LASTEXITCODE"
        }
        Write-Host "[wix] Created $msiPath" -ForegroundColor Green
    }

    Remove-Item -Path $suiteStage -Recurse -Force
}

# 3. Generate SHA256SUMS.txt covering all release artifacts.
$checksumFile = Join-Path $outAbs "SHA256SUMS.txt"
$artifacts = @(Get-ChildItem -Path $outAbs -File |
    Where-Object { $_.Name -ne "SHA256SUMS.txt" -and $_.Extension -in @(".zip", ".msi", ".gz") } |
    Sort-Object Name)

$lines = foreach ($a in $artifacts) {
    $hash = (Get-FileHash -Path $a.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    "$hash  $($a.Name)"
}
Set-Content -Path $checksumFile -Value ($lines -join "`n") -Encoding ascii
Write-Host "[checksum] Wrote $checksumFile ($($artifacts.Count) artifacts)" -ForegroundColor Green
