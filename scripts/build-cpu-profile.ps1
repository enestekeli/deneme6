# Build explicit portable or Zen 3 candidate; do not install into a runtime.
param([ValidateSet('portable','zen3')][string]$Profile = 'portable')
$ErrorActionPreference = 'Stop'
if ($env:OS -ne 'Windows_NT' -or -not [Environment]::Is64BitProcess) { throw 'Use 64-bit Windows PowerShell with the MSVC Rust toolchain.' }
if (@(Get-Process -Name victory,RAZDA4A_XEN -ErrorAction SilentlyContinue).Count) { throw 'Close runtime and warm processes before building.' }
if ($Profile -eq 'zen3') {
    $cpu = (Get-CimInstance Win32_Processor | Select-Object -First 1).Name
    if ($cpu -notmatch 'AMD Ryzen 5 5600(\s|$)') { throw "Zen 3 candidate is restricted to the target Ryzen 5 5600; detected $cpu." }
}
$root = Split-Path -Parent $PSScriptRoot
$old = $env:RUSTFLAGS
$encoded = $env:CARGO_ENCODED_RUSTFLAGS
if ($encoded) { throw 'Unset CARGO_ENCODED_RUSTFLAGS before selecting a CPU profile.' }
Push-Location $root
try {
    $metaJson = cargo metadata --offline --locked --no-deps --format-version 1
    if ($LASTEXITCODE -ne 0) { throw 'Cargo metadata failed.' }
    $meta = $metaJson | ConvertFrom-Json
    $target = 'x86_64-pc-windows-msvc'
    # The explicit --target adds a target-triple directory. Put the pinned
    # SDK there BEFORE compilation so build.rs emits the matching exports.
    $sdkSource = Join-Path $meta.target_directory 'release\D3D12'
    if (-not (Test-Path -LiteralPath (Join-Path $sdkSource 'D3D12Core.dll') -PathType Leaf)) {
        cargo xtask agility --target-dir $meta.target_directory
        if ($LASTEXITCODE -ne 0) { throw 'Agility SDK preparation failed.' }
    }
    $sdkDest = Join-Path $meta.target_directory "$target\release\D3D12"
    New-Item -ItemType Directory -Force $sdkDest | Out-Null
    foreach ($dll in @('D3D12Core.dll','d3d12SDKLayers.dll')) {
        Copy-Item -LiteralPath (Join-Path $sdkSource $dll) -Destination (Join-Path $sdkDest $dll) -Force
    }
    $cpuTarget = if ($Profile -eq 'zen3') { 'znver3' } else { 'x86-64-v3' }
    $env:RUSTFLAGS = "-C target-cpu=$cpuTarget"
    cargo build --release --offline --locked -p victory --target $target
    if ($LASTEXITCODE -ne 0) { throw 'Release build failed.' }
    $exe = Join-Path $meta.target_directory "$target\release\victory.exe"
    $out = Join-Path $meta.target_directory 'cpu-profiles'
    New-Item -ItemType Directory -Force $out | Out-Null
    $candidate = Join-Path $out "victory-$Profile.exe"
    Copy-Item -LiteralPath $exe -Destination $candidate -Force
    $outSdk = Join-Path $out 'D3D12'
    New-Item -ItemType Directory -Force $outSdk | Out-Null
    foreach ($dll in @('D3D12Core.dll','d3d12SDKLayers.dll')) {
        Copy-Item -LiteralPath (Join-Path $sdkDest $dll) -Destination (Join-Path $outSdk $dll) -Force
    }
    Get-FileHash -Algorithm SHA256 -LiteralPath $candidate | Format-List
} finally {
    $env:RUSTFLAGS = $old
    Pop-Location
}
