<#
.SYNOPSIS
Builds vodka.exe with Profile-Guided Optimization (PGO).
.DESCRIPTION
Three phases, run one at a time with -Phase:

  1. instrument  — builds an instrumented vodka.exe that records hot code paths
  2. merge       — merges the raw profiles (.profraw) into vodka.profdata
  3. optimize    — rebuilds vodka.exe using the merged profile (fat LTO + PGO)

Between phases 1 and 2, play the game for 5-10 minutes to generate profiles.
The merged vodka.profdata can be committed to the repo so CI uses it too.
.PARAMETER Phase
Which phase to run: instrument, merge, or optimize.
.PARAMETER TargetDir
Cargo output directory. Defaults to CARGO_TARGET_DIR, then target/.
.PARAMETER ProfileDir
Where .profraw files are written / read. Defaults to target/pgo-profiles.
.PARAMETER ProfileData
Path to the merged .profdata file. Defaults to pgo/vodka.profdata (repo-relative,
so it can be committed).
.EXAMPLE
.\scripts\pgo-build.ps1 -Phase instrument
# ... play the game for 5-10 min, then close it ...
.\scripts\pgo-build.ps1 -Phase merge
.\scripts\pgo-build.ps1 -Phase optimize
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('instrument', 'merge', 'optimize')]
    [string]$Phase,

    [string]$TargetDir = $env:CARGO_TARGET_DIR,
    [string]$ProfileDir,
    [string]$ProfileData
)

$ErrorActionPreference = 'Stop'

$repo = (Get-Item -LiteralPath (Join-Path $PSScriptRoot '..')).FullName
if (-not $TargetDir) { $TargetDir = Join-Path $repo 'target' }
$TargetDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($TargetDir)
if (-not $ProfileDir) { $ProfileDir = Join-Path $TargetDir 'pgo-profiles' }
if (-not $ProfileData) { $ProfileData = Join-Path $repo 'pgo\vodka.profdata' }

$targetTriple = 'x86_64-pc-windows-msvc'

function Find-LlvmProfdata {
    $sysroot = (rustc --print sysroot).Trim()
    $candidates = @(
        Join-Path $sysroot "lib\rustlib\$targetTriple\bin\llvm-profdata.exe"
        Join-Path $sysroot "lib\rustlib\$targetTriple\bin\llvm-profdata"
        Join-Path $sysroot "bin\llvm-profdata.exe"
    )
    foreach ($c in $candidates) {
        if (Test-Path $c) { return $c }
    }
    $cmd = Get-Command llvm-profdata -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    throw @"
llvm-profdata not found. Install it with:
  rustup component add llvm-tools
"@
}

function Find-Dxc {
    if ($env:DXC) {
        $command = Get-Command -Name $env:DXC -CommandType Application -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if (-not $command) { throw "DXC points to '$env:DXC', which could not be found." }
        return $command.Source
    }
    $kits = Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10\bin'
    foreach ($root in @($kits, 'C:\VulkanSDK')) {
        $relativeDxc = if ($root -eq $kits) { 'x64\dxc.exe' } else { 'Bin\dxc.exe' }
        $versions = Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue |
            Where-Object Name -Match '^\d+\.\d+(\.\d+){0,2}$' |
            Sort-Object { [version]$_.Name } -Descending
        foreach ($version in $versions) {
            $candidate = Join-Path $version.FullName $relativeDxc
            if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
        }
    }
    $command = Get-Command -Name dxc.exe -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($command) { return $command.Source }
    throw 'DXC could not be found. Install the Windows or Vulkan SDK, or set DXC to dxc.exe.'
}

switch ($Phase) {
    'instrument' {
        Write-Host "`n=== PGO Phase 1: Instrumented build ===" -ForegroundColor Cyan
        Write-Host "Profile output: $ProfileDir"

        if (Test-Path $ProfileDir) {
            Write-Host "Clearing old profiles in $ProfileDir"
            Remove-Item "$ProfileDir\*" -Force -ErrorAction SilentlyContinue
        } else {
            New-Item -ItemType Directory -Path $ProfileDir -Force | Out-Null
        }

        $dxc = Find-Dxc
        Write-Host "DXC: $dxc"

        $env:DXC = $dxc
        $env:RUSTFLAGS = "-C target-cpu=x86-64-v3 -Cprofile-generate=$ProfileDir"
        $env:CARGO_ENCODED_RUSTFLAGS = $null
        $env:CARGO_TARGET_DIR = $TargetDir
        $env:CARGO_PROFILE_RELEASE_LTO = 'thin'
        $env:CARGO_PROFILE_RELEASE_CODEGEN_UNITS = $null

        Push-Location $repo
        try {
            cargo build --release --locked -p larp --target $targetTriple
            if ($LASTEXITCODE -ne 0) { throw "Instrumented build failed." }
        } finally {
            Pop-Location
        }

        $exe = Join-Path $TargetDir "$targetTriple\release\vodka.exe"
        Write-Host "`nInstrumented build: $exe" -ForegroundColor Green
        Write-Host @"

Next steps:
  1. Copy this vodka.exe to your vodka-win64 folder (back up the original first)
  2. Launch the game and play for 5-10 minutes (varied scenes = better profile)
  3. Close the game — .profraw files appear in: $ProfileDir
  4. Run: .\scripts\pgo-build.ps1 -Phase merge
"@
    }

    'merge' {
        Write-Host "`n=== PGO Phase 2: Merge profiles ===" -ForegroundColor Cyan

        $profdata = Find-LlvmProfdata
        Write-Host "llvm-profdata: $profdata"

        $profraw = @(Get-ChildItem -LiteralPath $ProfileDir -Filter '*.profraw' -ErrorAction SilentlyContinue)
        if ($profraw.Count -eq 0) {
            throw "No .profraw files found in $ProfileDir. Play the game with the instrumented build first."
        }
        Write-Host "Found $($profraw.Count) profile file(s)"

        $outDir = Split-Path $ProfileData -Parent
        if (-not (Test-Path $outDir)) {
            New-Item -ItemType Directory -Path $outDir -Force | Out-Null
        }

        & $profdata merge -o $ProfileData $ProfileDir
        if ($LASTEXITCODE -ne 0) { throw "llvm-profdata merge failed." }

        $size = [math]::Round((Get-Item $ProfileData).Length / 1KB)
        Write-Host "`nMerged profile: $ProfileData ($size KB)" -ForegroundColor Green
        Write-Host @"

Next steps:
  1. Run: .\scripts\pgo-build.ps1 -Phase optimize
  2. Optionally commit pgo\vodka.profdata to the repo for CI builds:
       git add pgo\vodka.profdata
       git commit -m "pgo: update profile data"
"@
    }

    'optimize' {
        Write-Host "`n=== PGO Phase 3: Optimized build (fat LTO + PGO) ===" -ForegroundColor Cyan

        if (-not (Test-Path $ProfileData)) {
            throw "Profile data not found at $ProfileData. Run the merge phase first."
        }
        $size = [math]::Round((Get-Item $ProfileData).Length / 1KB)
        Write-Host "Using profile: $ProfileData ($size KB)"

        $dxc = Find-Dxc
        Write-Host "DXC: $dxc"

        $env:DXC = $dxc
        $env:RUSTFLAGS = "-C target-cpu=x86-64-v3 -Cprofile-use=$ProfileData"
        $env:CARGO_ENCODED_RUSTFLAGS = $null
        $env:CARGO_TARGET_DIR = $TargetDir
        $env:CARGO_PROFILE_RELEASE_LTO = 'fat'
        $env:CARGO_PROFILE_RELEASE_CODEGEN_UNITS = '1'

        Push-Location $repo
        try {
            cargo build --release --locked -p larp --target $targetTriple
            if ($LASTEXITCODE -ne 0) { throw "PGO-optimized build failed." }
        } finally {
            Pop-Location
        }

        $exe = Join-Path $TargetDir "$targetTriple\release\vodka.exe"
        $exeSize = [math]::Round((Get-Item $exe).Length / 1MB, 1)
        Write-Host "`nPGO-optimized build: $exe ($exeSize MB)" -ForegroundColor Green
        Write-Host "Copy this vodka.exe to your vodka-win64 folder and test!"
    }
}
