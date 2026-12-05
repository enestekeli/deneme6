# Summarize whole-session health; not a scene-aligned FPS measurement.
param([Parameter(Mandatory)][string]$Path)
$ErrorActionPreference = 'Stop'
$file = (Resolve-Path -LiteralPath $Path).Path
$heartbeats = 0; $local = $null; $shared = $null; $commit = $null; $physical = $null
$proactive = 0; $forced = 0; $noCommitGain = 0
$overBudgetSamples = 0; $minReclaimCommit = $null; $lastHeartbeat = $null; $lastLogTime = $null
$depthDrops = $null; $builder = $null; $unknown = @{}; $admissions = $null
$targetDrops = $null; $textureRetries = $null; $unsupportedSwizzle = 0
$textureSlots = $null; $textureDue = $null; $textureWaiting = $null
$reduced = $null; $restored = $null; $roomRefused = $null
$draws = $null; $dropped = $null; $fps = $null; $prepareMs = $null; $busy = $null
foreach ($line in [IO.File]::ReadLines($file)) {
    if ($line -match '^(\d{4}-\d{2}-\d{2}T\S+)') { $lastLogTime = $Matches[1] }
    if ($line -match 'gpu memory heartbeat') {
        $lastHeartbeat = $lastLogTime
        $heartbeats++
        if ($line -match 'vram_mb=(\d+) vram_budget_mb=(\d+)' -and [double]$Matches[2] -gt 0) {
            $p = 100.0 * [double]$Matches[1] / [double]$Matches[2]
            if ($null -eq $local -or $p -gt $local) { $local = $p }
            if ($p -ge 100) { $overBudgetSamples++ }
        }
        if ($line -match 'shared_mb=(\d+) shared_budget_mb=(\d+)' -and [double]$Matches[2] -gt 0) {
            $p = 100.0 * [double]$Matches[1] / [double]$Matches[2]
            if ($null -eq $shared -or $p -gt $shared) { $shared = $p }
        }
        if ($line -match 'available_commit_mib=Some\((\d+)\)') {
            $n = [long]$Matches[1]
            if ($null -eq $commit -or $n -lt $commit) { $commit = $n }
        }
        if ($line -match 'available_physical_mib=Some\((\d+)\)') {
            $n = [long]$Matches[1]
            if ($null -eq $physical -or $n -lt $physical) { $physical = $n }
        }
    }
    if ($line -match 'emergency GPU/commit reclaim finished') {
        if ($line -match 'commit_before_mb=(\d+) commit_after_mb=(\d+)') {
            $n = [math]::Min([long]$Matches[1], [long]$Matches[2])
            if ($null -eq $minReclaimCommit -or $n -lt $minReclaimCommit) { $minReclaimCommit = $n }
        }
        if ($line -match 'force_settle=true') { $forced++ }
        elseif ($line -match 'force_settle=false') {
            $proactive++
            if ($line -match 'commit_before_mb=(\d+) commit_after_mb=(\d+)' -and [long]$Matches[2] -le [long]$Matches[1]) {
                $noCommitGain++
            }
        }
    }
    if ($line -match 'depth-dependent draws skipped since start: (\d+)') { $depthDrops = [long]$Matches[1] }
    if ($line -match 'incomplete render target bindings skipped: (\d+)') { $targetDrops = [long]$Matches[1] }
    if ($line -match 'transient texture host retries: (\d+)') { $textureRetries = [long]$Matches[1] }
    if ($line -match 'texture readback requires an unsupported console swizzle') { $unsupportedSwizzle++ }
    if ($line -match 'textures picked by index, the queue: (\d+) slots, (\d+) of them due.*?, (\d+) waiting for their memory') {
        $textureSlots = [long]$Matches[1]; $textureDue = [long]$Matches[2]; $textureWaiting = [long]$Matches[3]
    }
    if ($line -match 'textures blurry instead of black.*?: (\d+) made without their largest levels, (\d+) given them back') {
        $reduced = [long]$Matches[1]; $restored = [long]$Matches[2]
    }
    if ($line -match 'TEX_HEALTH.*refused_no_room=(\d+)') { $roomRefused = [long]$Matches[1] }
    if ($line -match '(\d+(?:\.\d+)?) fps, \d+(?:\.\d+)? ms/frame \((\d+(?:\.\d+)?) preparing:.*?(\d+) draws/frame, dropped (\d+) draws/dispatches') {
        $fps = [double]::Parse($Matches[1],[Globalization.CultureInfo]::InvariantCulture)
        $prepareMs = [double]::Parse($Matches[2],[Globalization.CultureInfo]::InvariantCulture)
        $draws = [long]$Matches[3]; $dropped = [long]$Matches[4]
    }
    if ($line -match 'the card about (\d+)% busy by this count') { $busy = [int]$Matches[1] }
    if ($line -match 'builder dispatches suppressed since start: (\d+)') { $builder = [long]$Matches[1] }
    if ($line -match 'pipeline creation method that is not implemented.*slot=(0x[0-9a-f]+) calls=(\d+)') {
        $key = $Matches[1]; $n = [long]$Matches[2]
        if (-not $unknown.ContainsKey($key) -or $n -gt $unknown[$key]) { $unknown[$key] = $n }
    }
    if ($line -match 'thin (?:worker pressure gate timed out|recording admission above pressure cap).*escapes=(\d+)') {
        $n = [long]$Matches[1]
        if ($null -eq $admissions -or $n -gt $admissions) { $admissions = $n }
    }
}
[pscustomobject]@{
    Heartbeats = $heartbeats
    PeakLocalPct = if ($null -ne $local) { [math]::Round($local,1) }
    PeakSharedPct = if ($null -ne $shared) { [math]::Round($shared,1) }
    MinFreeCommitMiB = $commit; MinFreePhysicalMiB = $physical
    LocalOverBudgetHeartbeats = $overBudgetSamples; MinReclaimCommitMiB = $minReclaimCommit
    LastHeartbeatUtc = $lastHeartbeat; LastRuntimeLogUtc = $lastLogTime
    ProactiveReclaims = $proactive; ForcedReclaims = $forced
    ProactiveWithoutCommitGain = $noCommitGain
    DepthDropsLastReport = $depthDrops; BuilderSuppressedLastReport = $builder
    TargetBindingDropsLastReport = $targetDrops; TextureHostRetriesLastReport = $textureRetries
    UnsupportedReadbackSwizzleWarnings = $unsupportedSwizzle
    TextureSlotsLastReport = $textureSlots; TextureDueLastReport = $textureDue; TextureMemoryWaitingLastReport = $textureWaiting
    ReducedMipsLastReport = $reduced; RestoredMipsLastReport = $restored; TextureRoomRefusalsLastReport = $roomRefused
    FPSLastReport = $fps; CPUPrepareMsLastReport = $prepareMs; DrawsLastReport = $draws; DroppedLastReport = $dropped
    GPUQueueBusyEstimateLastReport = $busy
    AboveCapAdmissionsLowerBound = $admissions
    UnknownPipelineCallsLowerBound = (($unknown.GetEnumerator() | Sort-Object Key | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join '; ')
}
