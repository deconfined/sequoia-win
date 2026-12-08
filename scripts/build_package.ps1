<#
.SYNOPSIS
    Builds, tests, and stages a single Sequoia PGP package natively on Windows (MSVC + CNG).
.DESCRIPTION
    Fetches and verifies the pinned upstream tag via scripts/prepare_source.py,
    ensures Cap'n Proto (capnp.exe) is available if required without polluting PATH,
    compiles release artifacts with Cargo, verifies PE architecture, runs smoke and
    functional CNG crypto tests, and stages binaries, completions, licenses, and
    build provenance into StageDir/<Package>.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$Package,

    [string]$Manifest = "packages.toml",
    [string]$WorkDir = "work",
    [string]$StageDir = "dist/stage",
    [string]$SourceBundleDir = "dist/sources",
    [string]$Target = "x86_64-pc-windows-msvc",
    [switch]$SkipFetch,
    [switch]$SkipTests
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Invoke-Checked {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$Arguments = @(),
        [string]$WorkingDirectory = (Get-Location).Path
    )
    Write-Host "+ $FilePath $($Arguments -join ' ')" -ForegroundColor Cyan
    Push-Location $WorkingDirectory
    try {
        & $FilePath @Arguments
        if ($LASTEXITCODE -ne 0) {
            throw "Command failed with exit code ${LASTEXITCODE}: $FilePath $($Arguments -join ' ')"
        }
    }
    finally {
        Pop-Location
    }
}

function Ensure-Capnp {
    $capnpExe = $null

    if ($env:CAPNP -and (Test-Path $env:CAPNP)) {
        $capnpExe = $env:CAPNP
    }
    else {
        $onPath = Get-Command capnp.exe -ErrorAction SilentlyContinue
        if ($onPath) {
            $capnpExe = $onPath.Source
        }
    }

    # Prefer MSYS2 UCRT64 capnp appended to the END of PATH so MSVC link.exe/cl.exe are never shadowed.
    $msysCapnp = "C:\msys64\ucrt64\bin\capnp.exe"
    $msysBash = "C:\msys64\usr\bin\bash.exe"
    if (-not $capnpExe -and -not (Test-Path $msysCapnp) -and (Test-Path $msysBash)) {
        Write-Host "[capnp] Installing mingw-w64-ucrt-x86_64-capnproto via MSYS2..."
        Invoke-Checked -FilePath $msysBash -Arguments @(
            "-lc",
            "pacman -S --noconfirm --needed mingw-w64-ucrt-x86_64-capnproto"
        )
    }

    if (-not $capnpExe -and (Test-Path $msysCapnp)) {
        $capnpExe = $msysCapnp
    }

    # Fallback: Chocolatey (useful on local Windows dev machines without MSYS2).
    if (-not $capnpExe) {
        $choco = Get-Command choco.exe -ErrorAction SilentlyContinue
        if ($choco) {
            Write-Host "[capnp] Installing capnproto via Chocolatey..."
            Invoke-Checked -FilePath $choco.Source -Arguments @("install", "-y", "--no-progress", "capnproto")
            $onPath = Get-Command capnp.exe -ErrorAction SilentlyContinue
            if ($onPath) {
                $capnpExe = $onPath.Source
            }
        }
    }

    if (-not $capnpExe) {
        throw "capnp.exe is required to build $Package, but could not be found or installed."
    }

    $env:CAPNP = $capnpExe
    $capnpDir = Split-Path -Parent $capnpExe
    if (($env:PATH -split ';') -notcontains $capnpDir) {
        $env:PATH = "$env:PATH;$capnpDir"
    }
    Write-Host "[capnp] Using capnp on PATH: $capnpExe"
    Invoke-Checked -FilePath "capnp" -Arguments @("--version")
}

function Ensure-VendoredOpenSSLPerl {
    # openssl-src fails under Git's MSYS perl due to path translation; prefer Strawberry Perl.
    $strawberryBin = "C:\Strawberry\perl\bin"
    $strawberryPerl = Join-Path $strawberryBin "perl.exe"
    if (Test-Path $strawberryPerl) {
        $env:PERL = $strawberryPerl
        $env:PATH = "$strawberryBin;$env:PATH"
        Write-Host "[openssl] Using Strawberry Perl: $strawberryPerl"
        Invoke-Checked -FilePath $strawberryPerl -Arguments @("-v")
    }
    else {
        Write-Warning "Strawberry Perl not found at $strawberryPerl; relying on default perl on PATH."
    }
}

function Assert-PeArchitecture {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter(Mandatory = $true)][string]$RustTarget
    )
    $bytes = [System.IO.File]::ReadAllBytes($FilePath)
    if ($bytes.Length -lt 64 -or $bytes[0] -ne 0x4D -or $bytes[1] -ne 0x5A) {
        throw "Not a valid PE binary (missing MZ header): $FilePath"
    }
    $peOffset = [System.BitConverter]::ToInt32($bytes, 60)
    if ($bytes[$peOffset] -ne 0x50 -or $bytes[$peOffset + 1] -ne 0x45) {
        throw "Invalid PE signature in: $FilePath"
    }
    $machine = [System.BitConverter]::ToUInt16($bytes, $peOffset + 4)
    $expected = switch -Wildcard ($RustTarget) {
        "x86_64-*"  { 0x8664 }
        "aarch64-*" { 0xAA64 }
        "i686-*"    { 0x014C }
        default     { 0 }
    }
    if ($expected -ne 0 -and $machine -ne $expected) {
        throw ("Unexpected PE machine type 0x{0:X4} for {1} (expected 0x{2:X4})" -f $machine, $FilePath, $expected)
    }
    Write-Host ("[verify] PE OK ({0}, machine=0x{1:X4}, {2:N0} bytes)" -f (Split-Path -Leaf $FilePath), $machine, $bytes.Length)
}

function Invoke-FunctionalCryptoSmokeTest {
    param(
        [Parameter(Mandatory = $true)][string]$PackageId,
        [Parameter(Mandatory = $true)][string]$BinDir
    )
    $tmpDir = Join-Path ([System.IO.Path]::GetTempPath()) ("sequoia-win-smoke-" + [System.Guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null
    try {
        if ($PackageId -eq "sequoia-sop") {
            Write-Host "[smoke] Running end-to-end CNG sign/verify/encrypt/decrypt test with sqop.exe..."
            $sqop = Join-Path $BinDir "sqop.exe"
            $keyFile = Join-Path $tmpDir "alice.key"
            $certFile = Join-Path $tmpDir "alice.cert"
            $msgFile = Join-Path $tmpDir "hello.txt"
            $sigFile = Join-Path $tmpDir "hello.sig"
            $encFile = Join-Path $tmpDir "hello.pgp"
            $decFile = Join-Path $tmpDir "hello.dec"

            Set-Content -Path $msgFile -Value "Hello from Sequoia PGP on native Windows CNG!" -NoNewline -Encoding UTF8

            & $sqop generate-key "Alice <alice@example.org>" | Out-File -FilePath $keyFile -Encoding ascii
            if ($LASTEXITCODE -ne 0) { throw "sqop generate-key failed" }

            Get-Content -Raw $keyFile | & $sqop extract-cert | Out-File -FilePath $certFile -Encoding ascii
            if ($LASTEXITCODE -ne 0) { throw "sqop extract-cert failed" }

            Get-Content -Raw $msgFile | & $sqop sign $keyFile | Out-File -FilePath $sigFile -Encoding ascii
            if ($LASTEXITCODE -ne 0) { throw "sqop sign failed" }

            Get-Content -Raw $msgFile | & $sqop verify $sigFile $certFile
            if ($LASTEXITCODE -ne 0) { throw "sqop verify failed" }

            Get-Content -Raw $msgFile | & $sqop encrypt $certFile | Out-File -FilePath $encFile -Encoding ascii
            if ($LASTEXITCODE -ne 0) { throw "sqop encrypt failed" }

            Get-Content -Raw $encFile | & $sqop decrypt $keyFile | Out-File -FilePath $decFile -Encoding utf8 -NoNewline
            if ($LASTEXITCODE -ne 0) { throw "sqop decrypt failed" }

            $roundTrip = Get-Content -Raw $decFile
            if ($roundTrip -notlike "*Hello from Sequoia PGP on native Windows CNG!*") {
                throw "Decrypted payload mismatch: $roundTrip"
            }
            Write-Host "[smoke] sqop.exe CNG round-trip passed!" -ForegroundColor Green
        }
        elseif ($PackageId -eq "sequoia-sq") {
            Write-Host "[smoke] Running end-to-end CNG + SQLite + Keystore round-trip test with sq.exe..."
            $sq = Join-Path $BinDir "sq.exe"
            $sqHome = Join-Path $tmpDir "sq-home"
            $msgFile = Join-Path $tmpDir "msg.txt"
            $sigFile = Join-Path $tmpDir "msg.sig"

            Set-Content -Path $msgFile -Value "Sequoia sq Windows CNG verification test" -NoNewline -Encoding UTF8

            Invoke-Checked -FilePath $sq -Arguments @(
                "--home", $sqHome, "--batch",
                "key", "generate",
                "--own-key",
                "--without-password",
                "--name", "Alice",
                "--email", "alice@example.org"
            )
            Invoke-Checked -FilePath $sq -Arguments @(
                "--home", $sqHome, "--batch",
                "sign",
                "--signer-email", "alice@example.org",
                "--signature-file", $sigFile,
                $msgFile
            )
            Invoke-Checked -FilePath $sq -Arguments @(
                "--home", $sqHome, "--batch",
                "verify",
                "--signature-file", $sigFile,
                $msgFile
            )
            Write-Host "[smoke] sq.exe CNG + SQLite + Keystore round-trip passed!" -ForegroundColor Green
        }
    }
    finally {
        if (Test-Path $tmpDir) {
            Remove-Item -Path $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

$repoRoot = (Get-Location).Path
$manifestPath = Resolve-Path $Manifest
$workAbs = Join-Path $repoRoot $WorkDir
$stageRootAbs = Join-Path $repoRoot $StageDir
$sourceBundleAbs = Join-Path $repoRoot $SourceBundleDir

if (-not $SkipFetch) {
    $python = if (Get-Command python3 -ErrorAction SilentlyContinue) { "python3" } else { "python" }
    Invoke-Checked -FilePath $python -Arguments @(
        (Join-Path $repoRoot "scripts\prepare_source.py"),
        "--manifest", $manifestPath.Path,
        "--package", $Package,
        "--work-dir", $workAbs,
        "--patches-dir", (Join-Path $repoRoot "patches"),
        "--source-bundle-dir", $sourceBundleAbs
    )
}

$metaPath = Join-Path (Join-Path $workAbs $Package) "package-meta.json"
if (-not (Test-Path $metaPath)) {
    throw "Missing metadata file: $metaPath"
}
$meta = Get-Content -Raw -Path $metaPath | ConvertFrom-Json
$pkg = $meta.package
$srcDir = $meta.source_dir

Write-Host "============================================================" -ForegroundColor Yellow
Write-Host "Building $($pkg.id) v$($pkg.version) ($($pkg.tag)) for $Target" -ForegroundColor Yellow
Write-Host "============================================================" -ForegroundColor Yellow

Invoke-Checked -FilePath "rustc" -Arguments @("--version", "--verbose")
Invoke-Checked -FilePath "cargo" -Arguments @("--version")

if ($pkg.needs_capnp) {
    Ensure-Capnp
}

if ($pkg.PSObject.Properties["needs_vendored_openssl"] -and $pkg.needs_vendored_openssl) {
    Ensure-VendoredOpenSSLPerl
}

# Save and apply per-package build environment variables.
$savedEnv = @{}
if ($pkg.PSObject.Properties["build_env"] -and $pkg.build_env) {
    foreach ($prop in $pkg.build_env.PSObject.Properties) {
        $savedEnv[$prop.Name] = [Environment]::GetEnvironmentVariable($prop.Name, "Process")
        [Environment]::SetEnvironmentVariable($prop.Name, [string]$prop.Value, "Process")
        Write-Host "[env] $($prop.Name)=$($prop.Value)"
    }
}

$assetsDir = Join-Path (Join-Path $workAbs $Package) "assets"
if ($pkg.asset_out_dir) {
    if (Test-Path $assetsDir) { Remove-Item -Path $assetsDir -Recurse -Force }
    New-Item -ItemType Directory -Path $assetsDir -Force | Out-Null
    $savedEnv["ASSET_OUT_DIR"] = $env:ASSET_OUT_DIR
    $env:ASSET_OUT_DIR = $assetsDir
    Write-Host "[env] ASSET_OUT_DIR=$assetsDir"
}

$cargoBaseArgs = @("--target", $Target, "-p", $pkg.cargo_package)
if ($pkg.no_default_features) {
    $cargoBaseArgs += "--no-default-features"
}
$featureList = @($pkg.features)
if ($featureList.Count -gt 0) {
    $cargoBaseArgs += @("--features", ($featureList -join ","))
}

$buildArgs = @("build", "--release") + $cargoBaseArgs

try {
    Invoke-Checked -FilePath "cargo" -Arguments $buildArgs -WorkingDirectory $srcDir

    if ($pkg.run_cargo_test -and -not $SkipTests) {
        $testArgs = @("test", "--release") + $cargoBaseArgs
        if ($pkg.PSObject.Properties["cargo_test_args"] -and $pkg.cargo_test_args) {
            $testArgs += @($pkg.cargo_test_args)
        }
        Invoke-Checked -FilePath "cargo" -Arguments $testArgs -WorkingDirectory $srcDir
    }
}
finally {
    foreach ($k in $savedEnv.Keys) {
        [Environment]::SetEnvironmentVariable($k, $savedEnv[$k], "Process")
    }
}

# Stage built artifacts.
$pkgStage = Join-Path $stageRootAbs $Package
if (Test-Path $pkgStage) { Remove-Item -Path $pkgStage -Recurse -Force }
$filesRoot = Join-Path $pkgStage "files"
$installDir = Join-Path $filesRoot $pkg.install_subdir
New-Item -ItemType Directory -Path $installDir -Force | Out-Null

$releaseOut = Join-Path $srcDir "target\$Target\release"

foreach ($bin in $pkg.binaries) {
    $srcBin = Join-Path $releaseOut $bin
    if (-not (Test-Path $srcBin)) {
        throw "Expected compiled binary not found: $srcBin"
    }
    $dstBin = Join-Path $installDir $bin
    Copy-Item -Path $srcBin -Destination $dstBin -Force
    Assert-PeArchitecture -FilePath $dstBin -RustTarget $Target
}

if ($pkg.PSObject.Properties["libraries"] -and $pkg.libraries) {
    foreach ($lib in $pkg.libraries) {
        $srcLib = Join-Path $releaseOut $lib.source
        if (-not (Test-Path $srcLib)) {
            throw "Expected compiled library not found: $srcLib"
        }
        $dstLib = Join-Path $installDir $lib.dest
        Copy-Item -Path $srcLib -Destination $dstLib -Force
        Assert-PeArchitecture -FilePath $dstLib -RustTarget $Target
    }
}

# Stage shell completions and man pages if generated.
if ($pkg.asset_out_dir -and (Test-Path $assetsDir)) {
    $psCompletions = @(Get-ChildItem -Path $assetsDir -Recurse -Filter "*.ps1" -ErrorAction SilentlyContinue)
    if ($psCompletions.Count -gt 0) {
        $compDir = Join-Path $filesRoot "completions\powershell"
        New-Item -ItemType Directory -Path $compDir -Force | Out-Null
        foreach ($f in $psCompletions) {
            Copy-Item -Path $f.FullName -Destination (Join-Path $compDir $f.Name) -Force
        }
    }
}

# Stage license file.
$licenseOutDir = Join-Path $filesRoot "licenses\$($pkg.id)"
New-Item -ItemType Directory -Path $licenseOutDir -Force | Out-Null
$licenseCandidates = @($pkg.license_file, "LICENSE.txt", "LICENSE", "COPYING") | Where-Object { $_ }
$copiedLicense = $false
foreach ($cand in $licenseCandidates) {
    $p = Join-Path $srcDir $cand
    if (Test-Path $p) {
        Copy-Item -Path $p -Destination (Join-Path $licenseOutDir (Split-Path -Leaf $p)) -Force
        $copiedLicense = $true
        break
    }
}
if (-not $copiedLicense) {
    Write-Warning "No upstream license file found in $srcDir"
}

# Stage resolved Cargo.lock for auditability.
$cargoLock = Join-Path $srcDir "Cargo.lock"
if (Test-Path $cargoLock) {
    Copy-Item -Path $cargoLock -Destination (Join-Path $pkgStage "Cargo.lock") -Force
}

# Write BUILD_INFO.txt for package transparency.
$rustcVer = (& rustc --version) -join " "
$appliedPatchList = @($meta.applied_patches)
$appliedPatches = if ($appliedPatchList.Count -gt 0) { $appliedPatchList -join ", " } else { "(none)" }
$buildInfo = @(
    "Package:         $($pkg.id)"
    "Version:         $($pkg.version)"
    "Upstream Repo:   $($pkg.repo)"
    "Upstream Tag:    $($pkg.tag)"
    "Upstream Commit: $($pkg.commit)"
    "License:         $($pkg.license)"
    "Target Triple:   $Target"
    "Rust Compiler:   $rustcVer"
    "Cargo Args:      cargo $($buildArgs -join ' ')"
    "Applied Patches: $appliedPatches"
    "Built At (UTC):  $((Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'))"
) -join "`r`n"
Set-Content -Path (Join-Path $licenseOutDir "BUILD_INFO.txt") -Value $buildInfo -Encoding UTF8

# Save staged metadata for downstream packaging scripts.
Copy-Item -Path $metaPath -Destination (Join-Path $pkgStage "package-meta.json") -Force

# Run declared CLI smoke tests against staged binaries.
if ($pkg.smoke_tests) {
    foreach ($cmd in @($pkg.smoke_tests)) {
        $cmdParts = @($cmd)
        $exePath = Join-Path $installDir $cmdParts[0]
        $exeArgs = if ($cmdParts.Count -gt 1) { @($cmdParts[1..($cmdParts.Count - 1)]) } else { @() }
        Invoke-Checked -FilePath $exePath -Arguments $exeArgs
    }
}

# Run functional Windows CNG crypto round-trip test where supported.
Invoke-FunctionalCryptoSmokeTest -PackageId $pkg.id -BinDir $installDir

Write-Host "[done] Successfully built and verified $($pkg.id) v$($pkg.version)." -ForegroundColor Green
