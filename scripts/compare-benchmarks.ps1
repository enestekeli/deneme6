# Screen native benchmark trials. Human checks of scene, rendering and memory remain required.
param(
    [Parameter(Mandatory)][string]$Manifest,
    [ValidateRange(30,3600)][double]$DurationSeconds = 180,
    [switch]$SameSettings,
    [string[]]$AllowedSettingChanges = @()
)
$ErrorActionPreference = 'Stop'
if ($SameSettings -and $AllowedSettingChanges.Count) { throw 'Choose engine-only SameSettings or an explicit one-variable A/B test.' }
if ($AllowedSettingChanges.Count -gt 1) { throw 'Change one effective setting per A/B comparison.' }
$manifestPath = (Resolve-Path -LiteralPath $Manifest).Path
$rows = @(Import-Csv -LiteralPath $manifestPath)
if ($rows.Count -lt 6) { throw 'At least three trials per group are required.' }
$seen = @{}
$reference = $null
$groupIdentity = @{}
$referenceSettings = $null
$results = foreach ($row in $rows) {
    if ($row.Group -notin @('baseline','candidate')) { throw 'Group must be baseline or candidate.' }
    $path = if ([IO.Path]::IsPathRooted($row.Path)) { $row.Path } else { Join-Path (Split-Path -Parent $manifestPath) $row.Path }
    $path = (Resolve-Path -LiteralPath $path).Path
    if ($seen.ContainsKey($path)) { throw "Duplicate trial: $path" }
    $seen[$path] = $true
    $leaf = Split-Path -Leaf $path
    if ($leaf -notmatch '^frames-(bench-.+)\.csv$') { throw "Not a benchmark frame CSV: $path" }
    $stamp = $Matches[1]
    $dir = Split-Path -Parent $path
    $meta = Get-Content -LiteralPath (Join-Path $dir "meta-$stamp.json") -Raw | ConvertFrom-Json
    $timer = $meta.Termination -eq 'benchmark-timer' -and [int]$meta.RequestedDurationSeconds -gt 0
    if ($meta.Schema -ne 2 -or $null -eq $meta.ExitCode -or ($meta.ExitCode -ne 0 -and -not $timer) -or -not $meta.EndedUtc) { throw "Incomplete or failed trial: $path" }
    if ($timer) {
        $elapsed = ([datetimeoffset]::Parse($meta.EndedUtc) - [datetimeoffset]::Parse($meta.StartedUtc)).TotalSeconds
        if ($elapsed -lt ([int]$meta.RequestedDurationSeconds - 1)) { throw "Timer metadata inconsistent: $path" }
    }
    if ([string]$meta.FrameGen -ne '0') { throw "FG trial excluded from native comparison: $path" }
    if (-not $meta.ExeSHA256 -or -not $meta.GameSHA256 -or -not $meta.Driver -or -not $meta.EffectiveSettings) { throw "Missing binary/driver/settings identity: $path" }
    if ($meta.Case -in @('profile','fg3','render-diagnostic','recovery-profile','recovery-readback-profile','recovery-serialized-profile','recovery-depth1080','recovery-full-mips','recovery-wc-full')) { throw "Diagnostic/FG case is not a native FPS trial: $path" }
    if ($row.Group -eq 'baseline' -and $meta.Case -notin @('baseline','baseline-native','recovery-native')) { throw "Baseline group must use baseline, baseline-native or recovery-native case: $path" }
    if ($SameSettings -or $AllowedSettingChanges.Count) {
        $settings = if ($SameSettings) {
            "$($meta.Case)|$($meta.EffectiveSettings)"
        } else {
            # Canonicalize only the setting explicitly named by the caller.
            # All other effective settings must still match across trials.
            $effective = $meta.EffectiveSettings | ConvertFrom-Json
            $normalized = [ordered]@{}
            foreach ($property in ($effective.PSObject.Properties | Sort-Object Name)) {
                if ($property.Name -notin $AllowedSettingChanges) { $normalized[$property.Name] = $property.Value }
            }
            $normalized | ConvertTo-Json -Compress
        }
        if ($null -eq $referenceSettings) { $referenceSettings = $settings }
        if ($referenceSettings -ne $settings) { throw "Engine-only comparison requires identical case and effective settings: $path" }
    }
    $identity = @($meta.Cpu,$meta.Threads,$meta.RamGB,$meta.Gpu,$meta.VramGB,$meta.Driver,$meta.OSBuild,$meta.Console,$meta.DisplayMode,$meta.IntervalMs,$meta.GameSHA256) -join '|'
    if ($null -eq $reference) { $reference = $identity }
    if ($reference -ne $identity) { throw "Hardware, driver, console, resolution or cap differs: $path" }
    $groupKey = "$($meta.ExeSHA256)|$($meta.Case)|$($meta.EffectiveSettings)"
    if ($groupIdentity.ContainsKey($row.Group) -and $groupIdentity[$row.Group] -ne $groupKey) { throw "Mixed binaries or cases within $($row.Group)" }
    $groupIdentity[$row.Group] = $groupKey
    $log = Join-Path $dir "run-$stamp.log"
    if (-not (Test-Path -LiteralPath $log -PathType Leaf)) { throw "Missing runtime log: $log" }
    $adapter = Select-String -LiteralPath $log -Pattern 'host D3D12 adapter' | Select-Object -First 1
    if (-not $adapter -or $adapter.Line -notmatch [regex]::Escape([string]$meta.Gpu)) { throw "Runtime GPU could not be matched to the launcher GPU: $log" }
    $fatal = Select-String -LiteralPath $log -Pattern 'host GPU device removed|DXGI_ERROR_DEVICE_REMOVED|DXGI_ERROR_DEVICE_HUNG|E_OUTOFMEMORY|0x8007000E|panicked at|fatal error' -Quiet
    if ($fatal) { throw "Fatal/OOM marker in $log; inspect before accepting." }
    $start = [double]::Parse($row.StartSeconds,[Globalization.CultureInfo]::InvariantCulture)
    $stats = & (Join-Path $PSScriptRoot 'summarize-frames.ps1') -Path $path -StartSeconds $start -DurationSeconds $DurationSeconds
    $health = & (Join-Path $PSScriptRoot 'summarize-runtime.ps1') -Path $log
    $stats | Add-Member -NotePropertyName Group -NotePropertyValue $row.Group
    $stats | Add-Member -NotePropertyName RuntimeHealth -NotePropertyValue $health -PassThru
}
function Median($values) {
    $s = @($values | Sort-Object)
    $m = [int][math]::Floor($s.Count / 2)
    if ($s.Count % 2) { return [double]$s[$m] }
    ([double]$s[$m - 1] + [double]$s[$m]) / 2
}
$groups = foreach ($name in @('baseline','candidate')) {
    $g = @($results | Where-Object Group -eq $name)
    if ($g.Count -lt 3) { throw "Need at least three $name trials." }
    [pscustomobject]@{
        Group=$name; Trials=$g.Count; AvgFPS=(Median $g.AvgFPS); Low1FPS=(Median $g.Low1FPS)
        P99ms=(Median $g.P99ms); Stalls100ms=(Median $g.Stalls100ms); MedianDraws=(Median $g.MedianDraws)
    }
}
$results | Format-Table Group,File,AvgFPS,Low1FPS,P99ms,Stalls100ms,MedianDraws -AutoSize
$groups | Format-Table -AutoSize
Write-Host 'Whole-session health (not restricted to the measured scene):'
$results | ForEach-Object {
    $h = $_.RuntimeHealth
    [pscustomobject]@{ Group=$_.Group; File=$_.File; PeakLocalPct=$h.PeakLocalPct; PeakSharedPct=$h.PeakSharedPct; MinCommitMiB=$h.MinFreeCommitMiB; MinPhysicalMiB=$h.MinFreePhysicalMiB; OverBudget=$h.LocalOverBudgetHeartbeats; Reclaims=$h.ProactiveReclaims; Forced=$h.ForcedReclaims; DepthDrops=$h.DepthDropsLastReport; BuilderSuppressed=$h.BuilderSuppressedLastReport; Unknown=$h.UnknownPipelineCallsLowerBound }
} | Format-Table -AutoSize
$b = $groups[0]; $c = $groups[1]
if ($b.AvgFPS -le 0 -or $b.Low1FPS -le 0 -or $b.P99ms -le 0) { throw 'Invalid baseline metrics.' }
$drawRatio = if ($b.MedianDraws -gt 0) { $c.MedianDraws / $b.MedianDraws } else { 0 }
[pscustomobject]@{
    MedianDrawsRatio = [math]::Round($drawRatio,3)
    AvgFPSChangePct = [math]::Round(100*($c.AvgFPS/$b.AvgFPS-1),2)
    Low1FPSChangePct = [math]::Round(100*($c.Low1FPS/$b.Low1FPS-1),2)
    P99ChangePct = [math]::Round(100*($c.P99ms/$b.P99ms-1),2)
    Screening = if ($drawRatio -lt 0.95 -or $drawRatio -gt 1.05) { 'Draw count differs; inspect route and rendering before comparing' } elseif ($c.AvgFPS -ge $b.AvgFPS -and $c.Low1FPS -ge $b.Low1FPS -and $c.P99ms -le $b.P99ms -and $c.Stalls100ms -le $b.Stalls100ms) { 'No median regression detected; manual validation required' } else { 'Regression detected; investigate' }
}
