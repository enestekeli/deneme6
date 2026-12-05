# Run without the game, in Windows PowerShell 5.1 or newer.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
foreach ($file in @('release\VIctory.ps1','scripts\build-cpu-profile.ps1','scripts\summarize-frames.ps1','scripts\compare-benchmarks.ps1','scripts\summarize-runtime.ps1')) {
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
    $log = Join-Path $tmp 'runtime.log'
    @(
        'gpu memory heartbeat vram_mb=7500 vram_budget_mb=10000 shared_mb=7000 shared_budget_mb=8000 available_commit_mib=Some(900) available_physical_mib=Some(200)',
        '2026-11-30T13:23:58.305640Z INFO gpu memory heartbeat vram_mb=8207 vram_budget_mb=4894 shared_mb=6000 shared_budget_mb=8000 available_commit_mib=Some(1200) available_physical_mib=Some(300)',
        'emergency GPU/commit reclaim finished force_settle=false commit_before_mb=455 commit_after_mb=455 shared_pct=87',
        'emergency GPU/commit reclaim finished force_settle=true commit_before_mb=900 commit_after_mb=1000 shared_pct=80',
        'depth-dependent draws skipped since start: 12; incomplete render target bindings skipped: 3; transient texture host retries: 19; builder dispatches suppressed since start: 400;',
        'texture readback requires an unsupported console swizzle',
        'textures picked by index, the queue: 36565 slots, 3144 of them due (the oldest written 191 frames ago), 23625 waiting for their memory, 15 uploaded in part;',
        'textures blurry instead of black (VICTORY_PRESSURE_LEVELS=2), since start: 21226 made without their largest levels, 17 given them back, 35410 asks while still no room',
        'TEX_HEALTH (totals): flip_ok=78584 refused_no_room=1061183 ahead_req=0',
        '12.3 fps, 81.2 ms/frame (28.8 preparing: copies 9.6 ms 61.2 MB, textures 0.8 ms 22.3 MB; 2.3 on the GPU; 12.5 copying back 21.3 MB), 5062 draws/frame, dropped 282 draws/dispatches',
        'the card about 44% busy by this count',
        'a pipeline creation method that is not implemented slot=0x1c8 calls=8',
        'a pipeline creation method that is not implemented slot=0x1c8 calls=4',
        'thin recording admission above pressure cap; allowing progress active=3 cap=1 escapes=1024'
    ) | Set-Content -LiteralPath $log -Encoding ASCII
    $health = & (Join-Path $PSScriptRoot 'summarize-runtime.ps1') -Path $log
    if ($health.Heartbeats -ne 2 -or $health.LocalOverBudgetHeartbeats -ne 1 -or $health.MinReclaimCommitMiB -ne 455 -or $health.LastHeartbeatUtc -ne '2026-11-30T13:23:58.305640Z' -or $health.PeakSharedPct -ne 87.5 -or $health.MinFreeCommitMiB -ne 900 -or $health.ProactiveReclaims -ne 1 -or $health.ForcedReclaims -ne 1 -or $health.ProactiveWithoutCommitGain -ne 1 -or $health.DepthDropsLastReport -ne 12 -or $health.TargetBindingDropsLastReport -ne 3 -or $health.TextureHostRetriesLastReport -ne 19 -or $health.UnsupportedReadbackSwizzleWarnings -ne 1 -or $health.BuilderSuppressedLastReport -ne 400 -or $health.AboveCapAdmissionsLowerBound -ne 1024 -or $health.UnknownPipelineCallsLowerBound -ne '0x1c8=8') { throw 'Synthetic runtime health mismatch.' }
    if ($health.TextureSlotsLastReport -ne 36565 -or $health.TextureDueLastReport -ne 3144 -or $health.TextureMemoryWaitingLastReport -ne 23625 -or $health.ReducedMipsLastReport -ne 21226 -or $health.RestoredMipsLastReport -ne 17 -or $health.TextureRoomRefusalsLastReport -ne 1061183 -or $health.FPSLastReport -ne 12.3 -or $health.CPUPrepareMsLastReport -ne 28.8 -or $health.DrawsLastReport -ne 5062 -or $health.DroppedLastReport -ne 282 -or $health.GPUQueueBusyEstimateLastReport -ne 44) { throw 'Synthetic texture and rendering telemetry mismatch.' }
    Write-Host 'PowerShell parsing, synthetic frame and runtime health checks passed.'
} finally { Remove-Item -LiteralPath $tmp -Recurse -Force }
