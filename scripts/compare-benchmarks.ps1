# Screen native benchmark trials. Human checks of scene, rendering and memory remain required.
param(
    [Parameter(Mandatory)][string]$Manifest,
    [ValidateRange(30,3600)][double]$DurationSeconds = 180
)
$ErrorActionPreference = 'Stop'
$manifestPath = (Resolve-Path -LiteralPath $Manifest).Path
$rows = @(Import-Csv -LiteralPath $manifestPath)
if ($rows.Count -lt 6) { throw 'At least three trials per group are required.' }
$seen = @{}
$reference = $null
$groupIdentity = @{}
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
    if ($meta.Schema -ne 1 -or $null -eq $meta.ExitCode -or $meta.ExitCode -ne 0 -or -not $meta.EndedUtc) { throw "Incomplete or failed trial: $path" }
    if ([string]$meta.FrameGen -ne '0') { throw "FG trial excluded from native comparison: $path" }
    if (-not $meta.ExeSHA256 -or -not $meta.Driver) { throw "Missing binary/driver identity: $path" }
    $identity = @($meta.Cpu,$meta.Threads,$meta.RamGB,$meta.Gpu,$meta.VramGB,$meta.Driver,$meta.OSBuild,$meta.Console,$meta.DisplayMode,$meta.IntervalMs) -join '|'
    if ($null -eq $reference) { $reference = $identity }
    if ($reference -ne $identity) { throw "Hardware, driver, console, resolution or cap differs: $path" }
    $groupKey = "$($meta.ExeSHA256)|$($meta.Case)"
    if ($groupIdentity.ContainsKey($row.Group) -and $groupIdentity[$row.Group] -ne $groupKey) { throw "Mixed binaries or cases within $($row.Group)" }
    $groupIdentity[$row.Group] = $groupKey
    $log = Join-Path $dir "run-$stamp.log"
    if (-not (Test-Path -LiteralPath $log -PathType Leaf)) { throw "Missing runtime log: $log" }
    $fatal = Select-String -LiteralPath $log -Pattern 'host GPU device removed|DXGI_ERROR_DEVICE_REMOVED|DXGI_ERROR_DEVICE_HUNG|E_OUTOFMEMORY|0x8007000E|panicked at|fatal error' -Quiet
    if ($fatal) { throw "Fatal/OOM marker in $log; inspect before accepting." }
    $start = [double]::Parse($row.StartSeconds,[Globalization.CultureInfo]::InvariantCulture)
    $stats = & (Join-Path $PSScriptRoot 'summarize-frames.ps1') -Path $path -StartSeconds $start -DurationSeconds $DurationSeconds
    $stats | Add-Member -NotePropertyName Group -NotePropertyValue $row.Group -PassThru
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
$b = $groups[0]; $c = $groups[1]
[pscustomobject]@{
    AvgFPSChangePct = [math]::Round(100*($c.AvgFPS/$b.AvgFPS-1),2)
    Low1FPSChangePct = [math]::Round(100*($c.Low1FPS/$b.Low1FPS-1),2)
    P99ChangePct = [math]::Round(100*($c.P99ms/$b.P99ms-1),2)
    Screening = if ($c.AvgFPS -ge $b.AvgFPS -and $c.Low1FPS -ge $b.Low1FPS -and $c.P99ms -le $b.P99ms -and $c.Stalls100ms -le $b.Stalls100ms) { 'No median regression detected; manual validation required' } else { 'Regression detected; investigate' }
}
