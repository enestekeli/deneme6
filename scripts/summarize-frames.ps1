# Summarize a native frame-time CSV written by release/VIctory.ps1.
# Select the same in-game scene and measurement interval for each run.
param(
    [Parameter(Mandatory)][string[]]$Path,
    [Parameter(Mandatory)][double]$StartSeconds,
    [ValidateRange(30,3600)][double]$DurationSeconds = 180
)
$ErrorActionPreference = 'Stop'
if ($StartSeconds -lt 0 -or [double]::IsNaN($StartSeconds) -or [double]::IsInfinity($StartSeconds)) { throw 'StartSeconds must be finite and nonnegative.' }
function Percentile([double[]]$Sorted, [double]$P) {
    $idx = [math]::Max(0, [int][math]::Ceiling($P * $Sorted.Count) - 1)
    $Sorted[$idx]
}
function Parse-Number([string]$Value) {
    [double]::Parse($Value, [Globalization.CultureInfo]::InvariantCulture)
}
$results = foreach ($file in $Path) {
    $rows = @(Import-Csv -LiteralPath $file)
    if (-not $rows.Count) { throw "Empty frame CSV: $file" }
    foreach ($column in @('elapsed_s','dt_ms','draws','presented')) {
        if ($column -notin $rows[0].PSObject.Properties.Name) { throw "Missing $column in $file" }
    }
    $end = $StartSeconds + $DurationSeconds
    $previous = -1.0
    foreach ($row in $rows) {
        $t = Parse-Number $row.elapsed_s
        if ([double]::IsNaN($t) -or [double]::IsInfinity($t) -or $t -lt 0 -or $t -lt $previous) { throw "Invalid or unordered elapsed time in $file" }
        $dt = Parse-Number $row.dt_ms
        if ($dt -le 0 -or [double]::IsNaN($dt) -or [double]::IsInfinity($dt)) { throw "Invalid frame time in $file" }
        if ($previous -ge 0 -and [math]::Abs(($t - $previous) * 1000 - $dt) -gt 2.1) { throw "Missing or inconsistent frame samples in $file" }
        if ($row.presented -notin @('0','1')) { throw "Invalid present status in $file" }
        # Reject any failed/occluded interval that intersects the measurement,
        # including the first interval ending after its right boundary.
        if ($row.presented -eq '0' -and $t -ge $StartSeconds -and ($t - $dt / 1000) -lt $end) { throw "Failed or occluded present overlaps measurement in $file" }
        $previous = $t
    }
    $last = Parse-Number $rows[-1].elapsed_s
    $first = Parse-Number $rows[0].elapsed_s
    if ($last -lt $end -or $first -gt $StartSeconds) { throw "Incomplete requested window in $file (first=$first, last=$last, start=$StartSeconds, end=$end)." }
    $selected = @($rows | Where-Object {
        $t = Parse-Number $_.elapsed_s
        $t -ge $StartSeconds -and $t -lt $end
    })
    if ($selected.Count -lt 100) { throw "Too few frames in $file ($($selected.Count))." }
    $times = [double[]]@($selected | ForEach-Object { Parse-Number $_.dt_ms } | Sort-Object)
    if (@($times | Where-Object { $_ -le 0 -or [double]::IsNaN($_) -or [double]::IsInfinity($_) }).Count) { throw "Invalid frame times in $file" }
    $draws = [double[]]@($selected | ForEach-Object { Parse-Number $_.draws } | Sort-Object)
    if (@($draws | Where-Object { $_ -lt 0 -or [double]::IsNaN($_) -or [double]::IsInfinity($_) }).Count) { throw "Invalid draw counts in $file" }
    $mean = ($times | Measure-Object -Average).Average
    $tailCount = [math]::Max(1, [int][math]::Ceiling($times.Count * 0.01))
    $tail = ($times | Select-Object -Last $tailCount | Measure-Object -Average).Average
    [pscustomobject]@{
        File = Split-Path -Leaf $file
        Frames = $times.Count
        AvgFPS = [math]::Round(1000 / $mean, 2)
        MedianFPS = [math]::Round(1000 / (Percentile $times 0.5), 2)
        Low1FPS = [math]::Round(1000 / $tail, 2)
        P95ms = [math]::Round((Percentile $times 0.95), 2)
        P99ms = [math]::Round((Percentile $times 0.99), 2)
        Maxms = [math]::Round($times[-1], 2)
        Stalls100ms = @($times | Where-Object { $_ -ge 100 }).Count
        MedianDraws = Percentile $draws 0.5
    }
}
$results
