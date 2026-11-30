# Run without the game, in Windows PowerShell 5.1 or newer.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
foreach ($file in @('release\VIctory.ps1','scripts\build-cpu-profile.ps1','scripts\summarize-frames.ps1','scripts\compare-benchmarks.ps1')) {
    $tokens = $null; $errors = $null
    $null = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $root $file),[ref]$tokens,[ref]$errors)
    if ($errors.Count) { throw "$file : $($errors -join '; ')" }
}
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("victory-bench-test-" + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp | Out-Null
try {
    $csv = Join-Path $tmp 'frames.csv'
    $culture = [Globalization.CultureInfo]::InvariantCulture
    $lines = @('elapsed_s,dt_ms,draws,presented') + @(0..640 | ForEach-Object { '{0},50.000,4000,1' -f (($_ * 0.05).ToString('F3',$culture)) })
    $lines | Set-Content -LiteralPath $csv -Encoding ASCII
    $summarize = Join-Path $PSScriptRoot 'summarize-frames.ps1'
    $result = & $summarize -Path $csv -StartSeconds 1 -DurationSeconds 30
    if ($result.AvgFPS -ne 20 -or $result.Low1FPS -ne 20 -or $result.P99ms -ne 50 -or $result.Frames -ne 600) { throw 'Synthetic metrics mismatch.' }
    $lines[201] = $lines[201] -replace ',1$',',0'
    $lines | Set-Content -LiteralPath $csv -Encoding ASCII
    $failed = $false
    try { $null = & $summarize -Path $csv -StartSeconds 1 -DurationSeconds 30 } catch { $failed = $_.Exception.Message -match 'occluded' }
    if (-not $failed) { throw 'Occluded interval was not rejected.' }
    $lines[201] = $lines[201] -replace ',0$',',1'
    $lines = @($lines[0..200]) + @($lines[202..($lines.Count-1)])
    $lines | Set-Content -LiteralPath $csv -Encoding ASCII
    $failed = $false
    try { $null = & $summarize -Path $csv -StartSeconds 1 -DurationSeconds 30 } catch { $failed = $_.Exception.Message -match 'Missing or inconsistent' }
    if (-not $failed) { throw 'Missing sample was not rejected.' }
    Write-Host 'PowerShell parsing and synthetic frame checks passed.'
} finally { Remove-Item -LiteralPath $tmp -Recurse -Force }
