# VIctory launcher: detects the PC, picks settings for a steady 30 fps, runs the game.
# Settings live in victory.ini beside this file; every run writes logs\run-<time>.log and settings-<time>.txt.
param(
    [switch]$NoGui, [switch]$Warm,
    [ValidateSet('baseline','baseline-native','recovery-native','recovery-profile','recovery-map','recovery-file','recovery-align','recovery-readback-profile','recovery-range','recovery-wc-alias','recovery-wc-full','recovery-queue-evict','recovery-trips','recovery-depth1080','recovery-full-mips','recovery-serialized-profile','render-diagnostic','texture-sync-native','depth-native720','thin4','thin8','lane','pipeline24','heap','texture512','texture1024','medium-legacy-room','submit-profile','sample-grad','guard-chunked','storage4','storage6','storage8','relay-priority','copy-scoped','small-buffer-pool','journal-mirror','rt-clamp-alone','bvh-native','relay-copy','reserve-release','library-backoff','workers2','join12','join8','land2','helper','submit2','ram-cache64','vram-keep68','vram-room80','send-spare64','send-spare128','fsr-off','fg3','profile')][string]$BenchmarkCase,
    [switch]$BenchmarkUncapped,
    [ValidateRange(0,3600)][int]$BenchmarkDurationSeconds = 0,
    [string]$RuntimeRoot,
    [string]$GameDirectory
)
if ($BenchmarkCase -and (-not $NoGui -or $Warm)) { throw 'BenchmarkCase requires -NoGui and cannot be combined with -Warm.' }
if (($BenchmarkUncapped -or $BenchmarkDurationSeconds -or $RuntimeRoot -or $GameDirectory) -and -not $BenchmarkCase) { throw 'Benchmark options require BenchmarkCase.' }
$ErrorActionPreference = 'Stop'
# The .cmd starts PowerShell in a visible console with -NoExit, so that if anything fails before the
# window opens the error stays on screen. Once this script runs, hide that console.
Add-Type -Namespace VIctoryLauncher -Name Con -MemberDefinition '[DllImport("kernel32.dll")] public static extern System.IntPtr GetConsoleWindow(); [DllImport("user32.dll")] public static extern bool ShowWindow(System.IntPtr h, int c);'
if (-not $NoGui -and -not $Warm) { [void][VIctoryLauncher.Con]::ShowWindow([VIctoryLauncher.Con]::GetConsoleWindow(), 0) }
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
$Root = if ($RuntimeRoot) { (Resolve-Path -LiteralPath $RuntimeRoot -ErrorAction Stop).Path } else { $PSScriptRoot }
$Exe = Join-Path $Root 'victory.exe'
$Ini = Join-Path $Root 'victory.ini'
$Repo = 'eikkapine/victory-amd'
$GameExeName = 'game_scarlett_master.exe'
$TitleId = '7952987A'
$Version = if (Test-Path "$Root\version.txt") { (Get-Content "$Root\version.txt" -Raw).Trim() } else { '' }

function Show-Msg($text, $buttons = 'OK', $icon = 'Information') { [Windows.Forms.MessageBox]::Show($text, 'VIctory', $buttons, $icon) }

# ---------- hardware ----------
function Get-Hardware {
    $gpus = Get-CimInstance Win32_VideoController | Where-Object { $_.Name -match 'AMD|Radeon' -and $_.Name -notmatch 'Graphics$' }
    if (-not $gpus) { $gpus = Get-CimInstance Win32_VideoController }
    # Do not silently identify the target card if multiple discrete GPUs are
    # present. The runtime may choose a different adapter.
    $gpu = $gpus | Where-Object Name -match 'RX\s*7700\s*XT' | Select-Object -First 1
    if (-not $gpu) { $gpu = $gpus | Select-Object -First 1 }
    $name = $gpu.Name
    # Real VRAM size: Win32_VideoController caps at 4 GB, the driver key has the 64-bit value.
    # Only the driver key of the chosen GPU counts (another card may be bigger).
    $vram = 0
    Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}' -ErrorAction SilentlyContinue | ForEach-Object {
        $p = Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue
        $v = $p.'HardwareInformation.qwMemorySize'
        if ($p.DriverDesc -eq $name -and $v -and [uint64]$v -gt $vram) { $vram = [uint64]$v }
    }
    $warn = @()
    if (-not $vram -and $gpu.AdapterRAM) { $vram = [uint64]$gpu.AdapterRAM; $warn += 'VRAM read from WMI, may show max 4 GB' }
    if (-not $vram) { $warn += 'VRAM unknown, Auto uses Low' }
    $gen = switch -Regex ($name) {
        'RX\s*9\d{3}' { 'RDNA4' } 'RX\s*7\d{3}' { 'RDNA3' } 'RX\s*6\d{3}' { 'RDNA2' } default { 'Unknown' }
    }
    if ($gen -eq 'Unknown') { $warn += 'GPU not recognized (needs AMD RX 6000 or newer)' }
    $cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
    $os = Get-CimInstance Win32_OperatingSystem
    if (@($gpus).Count -ne 1) { $warn += 'Multiple or unknown GPU adapters; verify the runtime adapter in its log' }
    [pscustomobject]@{
        Gpu = $name; Gen = $gen
        Driver = $gpu.DriverVersion; OSBuild = $os.BuildNumber
        Cores = $cpu.NumberOfCores; GpuCount = @($gpus).Count
        VramGB = [math]::Round($vram / 1GB)
        RamGB = [math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB)
        Threads = [Environment]::ProcessorCount
        Cpu = $cpu.Name.Trim()
        Warning = $warn -join '; '
    }
}

# ---------- settings ----------
$Defaults = [ordered]@{
    GameDir = ''; Quality = 'Auto'; Resolution = 'Auto'; Console = 'Auto'; FrameRate = 'Locked 30'; RayTracing = 'Off'
    Window = 'Borderless'; Overlay = 'Off'; Mouse = 'On'; Performance = 'Off'; Upscaler = 'Auto'; UpscaleQuality = 'Performance'; FrameGen = 'Off'; Precompile = 'Smart'; Extra = ''
}
function Load-Settings {
    $s = [ordered]@{}; foreach ($k in $Defaults.Keys) { $s[$k] = $Defaults[$k] }
    if (Test-Path $Ini) { Get-Content $Ini | Where-Object { $_ -match '^(\w+)=(.*)$' } | ForEach-Object { $s[$Matches[1]] = $Matches[2] } }
    # Legacy On meant a full archive warm; migrate normal starts to Smart.
    if ($s.Precompile -eq 'On') { $s.Precompile = 'Smart' }
    if ($s.Precompile -notin @('Smart', 'Full', 'Off')) { $s.Precompile = 'Smart' }
    if (-not $s.GameDir) {
        foreach ($d in @((Split-Path $Root), $Root)) { if (Test-Path -LiteralPath (Join-Path $d $GameExeName)) { $s.GameDir = $d; break } }
    }
    $s
}
function Save-Settings($s) { $s.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" } | Set-Content $Ini -Encoding UTF8 }

# Proven base (RAZDA4A-XEN balanced profile): every tier starts here.
$Base = [ordered]@{
    VICTORY_FSR_PC = 1; VICTORY_AMBIENT = 0.75; VICTORY_AMBIENT_AIR = 1.5; VICTORY_AMBIENT_REFLECT = 1.0; VICTORY_SCALAR_SPLITS = 0
    VICTORY_FRAMEGEN_AHEAD = 1; VICTORY_FRAMEGEN_HUDLESS = 1; VICTORY_COMPUTE_WAIT_MS = 5000; VICTORY_COMPUTE_LATE_WAIT_MS = 400
    VICTORY_HELPER_PRIORITY = 1; VICTORY_SUBMIT_FRAMES = 2; VICTORY_CARD_STEPS = 2; VICTORY_PLACED_ORDER = 1; VICTORY_FETCH_CHECK = 1
    VICTORY_TEXTURE_NO_WAIT = 1; VICTORY_TEXTURE_LOOK_MS = 350; VICTORY_RELAY = 2; VICTORY_WIDE_BACK = 1; VICTORY_WIDE_SPIN = 100
    VICTORY_CARD_REHASH_RUNS = 1; VICTORY_JOIN_COPIES = 1; VICTORY_JOIN_BARRIERS = 1; VICTORY_UP_QUEUE = 1; VICTORY_INDIRECT_WINDOW = 0
    VICTORY_RELAY_COPY = 1; VICTORY_INDIRECT_BATCH = 1; VICTORY_MAP_THREADS = 1; VICTORY_CARD_AWAKE = 1; VICTORY_SHOW_AFTER = 1
    VICTORY_KEEP_SHOWN = 2; VICTORY_TEXTURE_AWAY_MS = 10000; VICTORY_THIN = 1; VICTORY_THIN_THREADS = 4; VICTORY_LAND_THREADS = 3
    VICTORY_LAND_SKIP = 1; VICTORY_JOIN_PARTS = 16; VICTORY_UPLOAD_AHEAD = 1; VICTORY_HOLES_ONCE = 30; VICTORY_FILE_CACHE = 1
    # GPU writes stay on the card (fast); the CPU's own stores go up dword by dword so they never
    # overwrite what shaders wrote beside them (corrupted meshes otherwise). A larger minimum size
    # also avoids that, but its copy-backs are much slower.
    VICTORY_WC_NO_BACK = 1; VICTORY_WC_KEEP_STORES = 1
    VICTORY_CLOSED_PLAN = 1; VICTORY_PORT_JOURNAL = 1; VICTORY_PORT_GUARD = 1; VICTORY_PORT_DESCRIPTORS = 1
    VICTORY_SWEEP_ASYNC = 1; VICTORY_LIBRARY = 1; VICTORY_LIBRARY_STORE_LATER = 1; VICTORY_LIBRARY_SAVE_S = 60; VICTORY_PIPELINE_BOOK = 1
    VICTORY_PIPELINE_WORKERS = 4; VICTORY_RESIDENCY = 1; VICTORY_SEGMENT_TIGHT = 92; VICTORY_STAGING_IDLE_MS = 1500
    VICTORY_WINDOW_IDLE_MS = 2500; VICTORY_SCRATCH_SPARE_MB = 16; VICTORY_READ_KEEP_MB = 16; VICTORY_WAIT_RESIDENT = 'textures'
    VICTORY_KEEP_FREED = 0; VICTORY_LIST_IDLE_MOST = 1024; VICTORY_LIST_IDLE_TRIM_S = 60; VICTORY_LATE_WAIT_LISTS = 160
    VICTORY_BURY_LAG = 4; VICTORY_SNAPSHOT_POOL = 32; VICTORY_MEMORY_MAP = 0; VICTORY_FILE_PHYSICAL = 'auto'
    VICTORY_STAGING_BAR = 0; VICTORY_SEND_BAR = 0
    VICTORY_VIEW_HEAP_BITS = 22          # hazza: larger descriptor heap so dense scenes never refuse draws
    VICTORY_KBM_PC = 1; VICTORY_PANEL = 1
    # Game buffers used in place on the card instead of copied back every frame (far less copy
    # time per frame), FSR 4 Performance, title-thread fill.
    VICTORY_PORT_CONSTANTS = 1; VICTORY_PORT_ALL = 1; VICTORY_CARD_BUFFERS_MIN_MB = 1; VICTORY_WINDOW_KB = 512
    # Constant views read in place, not copied into each list's scratch (less shared memory).
    VICTORY_PORT_CBV = 1
    VICTORY_FSR_4K = 'performance'; VICTORY_FILL_TITLE = 2
    # mimalloc gives freed memory back at once instead of holding it: steadier frames, lower peak RAM.
    MIMALLOC_PURGE_DELAY = 0; MIMALLOC_ARENA_EAGER_COMMIT = 0
    # Windows in CPU-mapped card memory: the default policy lets them grow until the GPU slows down; capped.
    VICTORY_WINDOWS_BAR_MB = 1024; VICTORY_CARD_WINDOWS_MB = 2560
}

# Tier: what this PC gets. Returns env overrides and a one-line summary.
function Get-Tier($hw, $s) {
    $e = [ordered]@{}
    $target = $hw.Cpu -match 'AMD Ryzen 5 5600(\s|$)' -and $hw.Cores -eq 6 -and $hw.Threads -eq 12 -and
        $hw.Gpu -match 'RX\s*7700\s*XT' -and $hw.GpuCount -eq 1 -and $hw.VramGB -eq 12 -and
        $hw.RamGB -ge 15 -and $hw.RamGB -le 16 -and [int]$hw.OSBuild -ge 22000
    $profile = if ($target) { 'ryzen5600-rx7700xt-16gb' } else { 'generic-auto' }
    # Keep the adapter used by the runtime consistent with the hardware tier.
    # Manual advanced switches can still override this in normal GUI runs.
    if ($hw.Gen -in @('RDNA2','RDNA3','RDNA4') -and $hw.Gpu) { $e.VICTORY_D3D12_ADAPTER = $hw.Gpu }
    # RDNA4 driver crash in one hair-shadow shader: left out there only. Other cards draw it
    # (left out everywhere before, so RX 6000/7000 lost that hair shadow for nothing).
    if ($hw.Gen -eq 'RDNA4') { $e.VICTORY_SKIP_PIPELINES = '240cb516c1af0bc3' }
    $q = $s.Quality
    if ($q -eq 'Auto') { $q = if ($hw.VramGB -ge 16) { 'High' } elseif ($hw.VramGB -ge 12) { 'Medium' } else { 'Low' } }
    switch ($q) {
        # Leave headroom under the VRAM budget: Windows can shrink the budget during play, and what
        # does not fit spills into system RAM, where the GPU reads it slowly over PCIe (textures load
        # late or stay black). Texture room/keep and window caps below the base's policy corrupted textures.
        # High: full-size textures (a cap of 1024 here dropped the top mips of every larger texture,
        # however much of the card was free). Medium (12 GB cards): the runtime's own 12 GB policy for
        # room, keep, targets and windows; its old caps (room 75 %, keep 60 %, targets 2560 MB) sat
        # below what the card already held, so textures were refused and evicted for whole sessions.
        # Benchmark cases texture1024 / medium-legacy-room run the old values for an A/B.
        'High'   { $e.VICTORY_TEXTURE_MAX = 0; $e.VICTORY_CARD_BUFFERS_MB = 512 }
        'Medium' { $e.VICTORY_TEXTURE_MAX = 2048; $e.VICTORY_CARD_BUFFERS_MB = 1024 }
        'Low'    { # fits 8 GB cards (RX 7600 / RX 6600)
                   $e.VICTORY_TEXTURE_MAX = 512; $e.VICTORY_TEXTURE_KEEP_PERCENT = 40; $e.VICTORY_TEXTURE_ROOM_PERCENT = 65
                   $e.VICTORY_TEXTURE_STAGE_MB = 64; $e.VICTORY_CARD_BUFFERS_MIN_KB = 128; $e.VICTORY_CARD_BUFFERS_MB = 768
                   $e.VICTORY_CARD_ROOM_FOR_TARGETS_MB = 2048; $e.VICTORY_SEGMENT_TIGHT = 85; $e.VICTORY_WINDOW_BUDGET_MB = 96
                   $e.VICTORY_CARD_WINDOWS_MB = 384; $e.VICTORY_CARD_WINDOWS_PERCENT = 65 }
    }
    # RAM: every PC gets the lean pools. The game's own memory is backed by a file on the SSD only on
    # PCs under 24 GB (less commit, at the cost of disk reads): on 32 GB it went out to disk and came
    # back while the world streamed in, frames of 200+ ms while moving.
    if ($hw.RamGB -lt 24) { $e.VICTORY_FILE_PHYSICAL = 1 } else { $e.VICTORY_FILE_PHYSICAL = 0 }
    $e.VICTORY_LIST_IDLE_MOST = 128; $e.VICTORY_LIST_IDLE_TRIM_S = 30
    $e.VICTORY_LATE_WAIT_LISTS = 128; $e.VICTORY_SNAPSHOT_POOL = 24; $e.VICTORY_STAGING_MAX_MB = 96
    $e.VICTORY_STAGING_IDLE_MS = 1000; $e.VICTORY_WINDOW_IDLE_MS = 2000; $e.VICTORY_SEND_SPARE_MB = 24
    $e.VICTORY_READ_KEEP_MB = 8; $e.VICTORY_SCRATCH_SPARE_MB = 64
    $e.VICTORY_CARD_WINDOW_IDLE_MS = 30000
    # CPU: worker threads by core count (6-core parts keep 2 pipeline workers, the game needs the rest).
    $t = $hw.Threads
    $e.VICTORY_PIPELINE_WORKERS = [math]::Max(2, [math]::Min(6, [int]($t / 4)))
    # List translation: more threads on big CPUs (4 cannot keep up there), fewer on smaller ones.
    if ($t -ge 16) { $e.VICTORY_THIN_THREADS = 8; $e.VICTORY_LAND_THREADS = 4 }
    elseif ($t -ge 12) { $e.VICTORY_THIN_THREADS = 6 }
    if ($t -lt 12) { $e.VICTORY_THIN_THREADS = 4; $e.VICTORY_LAND_THREADS = 2; $e.VICTORY_JOIN_PARTS = 12 }
    if ($t -le 12) { $e.VICTORY_HELPER_PRIORITY = 0; $e.VICTORY_SUBMIT_FRAMES = 1 }
    if ($target) {
        # Conservative baseline; keep experimental candidates opt-in until
        # same-machine A/B measurements justify a new production default.
        $e.VICTORY_THIN_THREADS = 6; $e.VICTORY_LAND_THREADS = 3
        $e.VICTORY_PIPELINE_WORKERS = 3; $e.VICTORY_JOIN_PARTS = 16
    }

    $res = $s.Resolution
    # Output size the title is told the TV has (4K render targets overflow VRAM on most cards).
    # Auto: 1440p on 16 GB+ cards, 1080p below.
    if ($res -eq 'Auto') { $res = if ($hw.VramGB -ge 16) { '1440p' } else { '1080p' } }
    $e.VICTORY_DISPLAY_MODE = switch ($res) { '4K' { '3840x2160' } '1440p' { '2560x1440' } '720p' { '1280x720' } default { '1920x1080' } }
    # Console profile: Series X (less flicker, fuller LODs) needs 32 GB RAM and a 16 GB card;
    # Series S makes the title itself use less memory (16 GB RAM PCs).
    $cp = $s.Console
    # Auto is Series S: Series X halves fps while driving (same build: 16.5 vs 30.0 median); pick it by hand.
    if ($cp -eq 'Auto') { $cp = 'Series S' }
    $console = if ($cp -eq 'Series X') { 'series-x' } else { 'series-s' }
    # FSR 4K swaps in a Series X frontend: with Series S the title exits at start.
    if ($console -eq 'series-s') { $e.VICTORY_FSR_4K = '0' }
    $res = "$res $cp"

    # Upscaler: FSR 4 (RDNA4 / RX 9000) or FSR 3.1 (any card) at the chosen quality; Off = the game's own.
    $up = ($s.Upscaler -replace ' \(.*$', '')
    if ($up -eq 'Auto') { $up = if ($hw.Gen -eq 'RDNA4') { 'FSR 4' } else { 'FSR 3' } }
    if ($up -eq 'FSR 4' -and $hw.Gen -ne 'RDNA4') { $up = 'FSR 3' }   # FSR 4 needs an RX 9000 card
    if ($up -eq 'Off') { $e.VICTORY_FSR_4K = '0'; $e.VICTORY_FSR_PC = 0 }
    else {
        if ($up -eq 'FSR 3') { $e.VICTORY_FSR_VERSION = 3 }
        if ($e.VICTORY_FSR_4K -ne '0') { $e.VICTORY_FSR_4K = $s.UpscaleQuality.ToLower() }
    }
    # Frame generation needs the PC upscaler. FG 4 (ML) only on RDNA4, experimental.
    $fg = ($s.FrameGen -replace ' \(.*$', '')
    if ($fg -eq 'Auto') { $fg = if ($hw.Gen -eq 'RDNA4') { 'FSR 4 FG' } else { 'FSR 3 FG' } }   # newest the card has (FG 3 runs on any DX12 card)
    if ($s.FrameRate -eq 'Locked 30 + Frame Gen' -and $fg -eq 'Off') { $fg = 'FSR 3 FG' }
    if ($fg -eq 'FSR 4 FG' -and $hw.Gen -ne 'RDNA4') { $fg = 'FSR 3 FG' }
    if ($up -eq 'Off') { $fg = 'Off' }
    $res = "$res, $up"
    if ($fg -ne 'Off') { $res = "$res + $fg" }
    switch ($s.FrameRate) {
        'Locked 30'              { $e.VICTORY_FRAME_INTERVAL_MS = 33.333; $e.VICTORY_FIDELITYFX_FRAMEGEN = 0; $e.VICTORY_VSYNC = 0; $e.VICTORY_ALLOW_TEARING = 1 }
        'Locked 30 + Frame Gen'  { $e.VICTORY_FRAME_INTERVAL_MS = 33.333; $e.VICTORY_FIDELITYFX_FRAMEGEN = 1; $e.VICTORY_VSYNC = 0; $e.VICTORY_ALLOW_TEARING = 1 }
        'Uncapped (unstable)'    { $e.VICTORY_FRAME_INTERVAL_MS = 16.667; $e.VICTORY_FIDELITYFX_FRAMEGEN = 0; $e.VICTORY_VSYNC = 0; $e.VICTORY_ALLOW_TEARING = 1 }
    }
    $e.VICTORY_FIDELITYFX_FRAMEGEN = switch ($fg) { 'FSR 3 FG' { 1 } 'FSR 4 FG' { 4 } default { 0 } }
    switch ($s.RayTracing) { 'Software' { $e.VICTORY_BVH_BUILDER = 1 } }
    $e.VICTORY_WINDOW_MODE = if ($s.Window -eq 'Borderless') { 'borderless' } else { 'windowed' }
    if ($s.Mouse -eq 'Off') { $e.VICTORY_KBM_PC = 0 }
    if ($s.Overlay -eq 'Off') { $e.VICTORY_PANEL = 0 }
    # Performance mode: less memory (RAM, VRAM, shared GPU memory) and steadier frames for some picture:
    # smaller textures, native output instead of FSR to 4K, tight pools.
    if ($s.Performance -eq 'On') {
        $e.VICTORY_TEXTURE_MAX = 512; $e.VICTORY_FSR_4K = '0'
        $e.VICTORY_SEND_SPARE_MB = 24; $e.VICTORY_SCRATCH_SPARE_MB = 64; $e.VICTORY_STAGING_MAX_MB = 96
        $e.VICTORY_READ_KEEP_MB = 8; $e.VICTORY_LIST_IDLE_MOST = 128
        # On Series X the PC upscaler only runs as FSR to 4K, so with it off there is no FSR and no frame gen.
        if ($console -eq 'series-x' -and $up -ne 'Off') {
            $e.VICTORY_FIDELITYFX_FRAMEGEN = 0
            $res = "$cp, native (performance mode turns FSR and frame gen off on Series X)"
        }
        $res = "$res, performance mode"
    }   # F3 still shows it
    # Advanced switches: KEY=value pairs separated by ';' (values may contain spaces).
    foreach ($kv in ($s.Extra -split ';')) { if ($kv.Trim() -match '^((?:VICTORY|MIMALLOC)_\w+)=(.*)$') { $e[$Matches[1]] = $Matches[2].Trim() } }
    [pscustomobject]@{ Env = $e; Console = $console; Profile = $profile; Summary = "$q quality, $res, $($s.FrameRate)" }
}

function Set-GameEnv($s, $tier) {
    Get-ChildItem env: | Where-Object Name -match '^(VICTORY|MIMALLOC)_' | ForEach-Object { Remove-Item "env:$($_.Name)" }
    $env:VICTORY_GAME_DIR = $s.GameDir
    $env:VICTORY_CACHE_DIR = "$Root\cache"; $env:VICTORY_DATA_DIR = "$Root\data"; $env:VICTORY_FIDELITYFX_DIR = "$Root\fidelityfx"
    $env:VICTORY_LOG = 'info'
    foreach ($m in @($Base, $tier.Env)) { foreach ($k in $m.Keys) { Set-Item "env:$k" ([string]$m[$k]) } }
}

# Checks shared by Play and Warm Shaders; says why when something is missing.
function Test-Ready($s) {
    $problem = if (-not (Test-Path -LiteralPath $Exe -PathType Leaf)) { "victory.exe is missing from $Root." }
        elseif (-not $s.GameDir -or -not (Test-Path -LiteralPath (Join-Path $s.GameDir $GameExeName) -PathType Leaf)) { "Pick the game folder first (the one with $GameExeName)." }
        elseif ($s.Precompile -ne 'Off' -and -not (Test-Path -LiteralPath (Join-Path $s.GameDir 'shaders.rpf') -PathType Leaf)) { 'shaders.rpf is missing; shader preparation cannot run.' }
    if ($problem) {
        if ($NoGui -or $Warm) { throw $problem }
        Show-Msg $problem 'OK' 'Error' | Out-Null; return $false
    }
    $running = @(Get-Process victory -ErrorAction SilentlyContinue)
    if ($running) {
        # A first launch can sit without a window for minutes while shaders compile, or hang; offer a way out.
        if ((Show-Msg "The game is already running (it may still be starting, or be stuck with no window).`n`nEnd it and start again?" 'YesNo' 'Question') -ne 'Yes') { return $false }
        $running | Stop-Process -Force -ErrorAction SilentlyContinue
        $running | Wait-Process -Timeout 10 -ErrorAction SilentlyContinue
        if (Get-Process victory -ErrorAction SilentlyContinue) { return $false }
    }
    $true
}

# A new release unpacked into a new folder starts with no saves: offer the newest saves found in a
# sibling folder (an older VIctory release next to this one). Copies, never moves.
function Copy-OldSaves {
    $rel = "data\$TitleId\saves"
    if (Test-Path -LiteralPath (Join-Path $Root $rel)) { return }
    $old = Get-ChildItem -LiteralPath (Split-Path $Root) -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName -ne $Root -and (Test-Path -LiteralPath (Join-Path $_.FullName $rel)) } |
        Sort-Object { (Get-Item -LiteralPath (Join-Path $_.FullName $rel)).LastWriteTime } -Descending | Select-Object -First 1
    if (-not $old) { return }
    if ((Show-Msg "No saves in this folder yet. Copy your saves from`n$($old.FullName)?" 'YesNo' 'Question') -ne 'Yes') { return }
    New-Item -ItemType Directory -Force (Join-Path $Root "data\$TitleId") | Out-Null
    Copy-Item -LiteralPath (Join-Path $old.FullName $rel) (Join-Path $Root "data\$TitleId") -Recurse
}

# Best-effort evidence, not an automatic diagnosis. Do not change WER,
# pagefile, TDR, or administrator settings on the user's computer.
function Write-BenchmarkCrashEvidence($meta, $stamp) {
    $from = ([DateTimeOffset]::Parse($meta.StartedUtc)).LocalDateTime.AddSeconds(-5)
    $to = ([DateTimeOffset]::Parse($meta.EndedUtc)).LocalDateTime.AddSeconds(5)
    $events = @()
    $queries = @()
    foreach ($spec in @(
        @{ LogName = 'Application'; Id = @(1000,1001,1002); StartTime = $from; EndTime = $to },
        @{ LogName = 'System'; Id = @(2004,4101); StartTime = $from; EndTime = $to }
    )) {
        try {
            $found = @(Get-WinEvent -FilterHashtable $spec -ErrorAction Stop)
            foreach ($event in $found) {
                if ($spec.LogName -eq 'Application' -and $event.Message -notmatch '(?i)victory|RAZDA4A_XEN') { continue }
                $events += [ordered]@{ Time = $event.TimeCreated; Log = $event.LogName; Id = $event.Id; Provider = $event.ProviderName; Message = $event.Message }
            }
            $queries += [ordered]@{ Log = $spec.LogName; Status = 'ok'; Matches = $found.Count }
        } catch {
            $queries += [ordered]@{ Log = $spec.LogName; Status = 'unavailable-or-no-events'; Detail = $_.Exception.Message }
        }
    }
    $pagefiles = @()
    $pagefileError = $null
    try {
        $pagefiles = @(Get-CimInstance Win32_PageFileUsage -ErrorAction Stop | Select-Object Name,AllocatedBaseSize,CurrentUsage,PeakUsage)
    } catch { $pagefileError = $_.Exception.Message }
    [ordered]@{
        ExitCode = $meta.ExitCode; ExitHex = $meta.ExitHex; ProcessId = $meta.ProcessId
        StartedUtc = $meta.StartedUtc; EndedUtc = $meta.EndedUtc
        EventQueries = $queries; Events = $events
        Pagefiles = $pagefiles; PagefileQueryError = $pagefileError
        Note = 'Events are time-correlated, not proof of cause; WER records may appear after collection.'
    } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $Root "logs\crash-$stamp.json") -Encoding UTF8
}

function Start-Game($s, $hw) {
    if ($BenchmarkCase -and @(Get-Process -Name victory,RAZDA4A_XEN -ErrorAction SilentlyContinue).Count -gt 0) {
        throw 'Close the existing runtime before starting a benchmark.'
    }
    if (-not (Test-Ready $s)) { if ($BenchmarkCase) { throw 'Benchmark prerequisites not met.' }; return }
    if (-not $NoGui) { Copy-OldSaves }
    $tier = Get-Tier $hw $s
    Set-GameEnv $s $tier
    Assert-RuntimeDependencies
    if ($s.Precompile -ne 'Off') {
        if ($f) { $f.Hide() }
        try {
            Invoke-Preparation $hw ([bool]$BenchmarkCase -or $s.Precompile -eq 'Smart')
        } catch {
            if ($NoGui -or $Warm) { throw }
            Show-Msg $_.Exception.Message 'OK' 'Error' | Out-Null
            return
        } finally { if ($f) { $f.Show() } }
    }
    if (Get-Process victory -ErrorAction SilentlyContinue) { throw 'Another runtime is active; launch stopped.' }
    New-Item -ItemType Directory -Force "$Root\logs" | Out-Null
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
    if ($BenchmarkCase) { $stamp = "bench-$BenchmarkCase-$stamp" }
    $env:VICTORY_LOG_FILE = "$Root\logs\run-$stamp.log"
    $env:VICTORY_FRAME_TIMES_FILE = "$Root\logs\frames-$stamp.csv"
    @("$($hw.Cpu) | $($hw.Threads) threads | $($hw.RamGB) GB RAM | $($hw.Gpu) $($hw.Gen) $($hw.VramGB) GB", $tier.Summary, "console=$($tier.Console)", "profile=$($tier.Profile)", "driver=$($hw.Driver)", "os_build=$($hw.OSBuild)") +
        (Get-ChildItem env: | Where-Object Name -match '^(VICTORY|MIMALLOC)_' | Sort-Object Name | ForEach-Object { "$($_.Name)=$($_.Value)" }) |
        Set-Content "$Root\logs\settings-$stamp.txt"
    $runArgs = @('run', '--console', $tier.Console, "`"$(Join-Path $s.GameDir $GameExeName)`"", '--execute')
    if ($BenchmarkCase) {
        Write-Host "Benchmark $BenchmarkCase : $($tier.Summary)"
        Write-Host "Frame times: $env:VICTORY_FRAME_TIMES_FILE"
        $metaPath = Join-Path $Root "logs\meta-$stamp.json"
        $effective = [ordered]@{}
        Get-ChildItem env: | Where-Object { $_.Name -match '^(VICTORY|MIMALLOC)_' -and $_.Name -notin @('VICTORY_GAME_DIR','VICTORY_CACHE_DIR','VICTORY_DATA_DIR','VICTORY_FIDELITYFX_DIR','VICTORY_LOG_FILE','VICTORY_FRAME_TIMES_FILE') } | Sort-Object Name | ForEach-Object { $effective[$_.Name] = $_.Value }
        $meta = [ordered]@{
            Schema = 2; Case = $BenchmarkCase; Profile = $tier.Profile
            EffectiveSettings = ($effective | ConvertTo-Json -Compress)
            GameSHA256 = (Get-FileHash -LiteralPath (Join-Path $s.GameDir $GameExeName) -Algorithm SHA256).Hash
            Cpu = $hw.Cpu; Threads = $hw.Threads; RamGB = $hw.RamGB
            Gpu = $hw.Gpu; VramGB = $hw.VramGB; Driver = $hw.Driver; OSBuild = $hw.OSBuild
            Console = $tier.Console; DisplayMode = $env:VICTORY_DISPLAY_MODE
            IntervalMs = $env:VICTORY_FRAME_INTERVAL_MS; FrameGen = $env:VICTORY_FIDELITYFX_FRAMEGEN
            ExeSHA256 = (Get-FileHash -LiteralPath $Exe -Algorithm SHA256).Hash
            StartedUtc = [DateTime]::UtcNow.ToString('o'); EndedUtc = $null; ExitCode = $null
            ProcessId = $null; ExitHex = $null
            Termination = $null; RequestedDurationSeconds = $BenchmarkDurationSeconds
        }
        $meta | ConvertTo-Json | Set-Content -LiteralPath $metaPath -Encoding UTF8
        $stdout = Join-Path $Root "logs\run-$stamp.out.log"
        $stderr = Join-Path $Root "logs\run-$stamp.err.log"
        $p = Start-Process -FilePath $Exe -WorkingDirectory $Root -ArgumentList $runArgs -PassThru -RedirectStandardOutput $stdout -RedirectStandardError $stderr
        $meta.ProcessId = $p.Id
        $meta | ConvertTo-Json | Set-Content -LiteralPath $metaPath -Encoding UTF8
        $timed = $false
        if ($BenchmarkDurationSeconds -gt 0) {
            if (-not $p.WaitForExit($BenchmarkDurationSeconds * 1000)) {
                # Only the process this launcher started. A separately
                # terminated process never counts as a controlled timer stop.
                try {
                    $p.Kill()
                    $timed = $true
                } catch {
                    if (-not $p.HasExited) { throw }
                }
            }
        }
        $p.WaitForExit()
        $meta.Termination = if ($timed) { 'benchmark-timer' } else { 'process-exit' }
        $meta.EndedUtc = [DateTime]::UtcNow.ToString('o')
        $meta.ExitCode = $p.ExitCode
        $meta.ProcessId = $p.Id
        $meta.ExitHex = '0x{0:X8}' -f ([BitConverter]::ToUInt32([BitConverter]::GetBytes([int]$p.ExitCode), 0))
        $meta | ConvertTo-Json | Set-Content -LiteralPath $metaPath -Encoding UTF8
        if ($p.ExitCode -ne 0 -and -not $timed) {
            try { Write-BenchmarkCrashEvidence $meta $stamp }
            catch { Write-Warning "Crash evidence collection failed: $($_.Exception.Message)" }
            throw "Runtime exited with code $($p.ExitCode) ($($meta.ExitHex)). See $stderr and crash-$stamp.json if available."
        }
        if (-not (Test-Path -LiteralPath $env:VICTORY_FRAME_TIMES_FILE -PathType Leaf)) { throw 'Benchmark produced no frame CSV.' }
    } else { Start-Process -FilePath $Exe -WorkingDirectory $Root -ArgumentList $runArgs }
}

# Required host SDK files are checked before a launch; the build profile
# installs Agility beside its executable. In-box D3D12 builds may omit it.
function Assert-RuntimeDependencies {
    if ($env:VICTORY_FSR_PC -eq '1' -or ($env:VICTORY_FSR_4K -and $env:VICTORY_FSR_4K -ne '0')) {
        $dll = Join-Path $env:VICTORY_FIDELITYFX_DIR 'amd_fidelityfx_upscaler_dx12.dll'
        if (-not (Test-Path -LiteralPath $dll -PathType Leaf)) { throw "Missing host upscaler DLL: $dll. Install the release dependencies or select Upscaler Off." }
    }
    if ($env:VICTORY_FIDELITYFX_FRAMEGEN -in @('1','4')) {
        $dll = Join-Path $env:VICTORY_FIDELITYFX_DIR 'amd_fidelityfx_framegeneration_dx12.dll'
        if (-not (Test-Path -LiteralPath $dll -PathType Leaf)) { throw "Missing frame generation DLL: $dll." }
    }
}

# Use the executable directly instead of a self-deleting batch whose last
# command masks the actual exit code. Keep stdout/stderr for troubleshooting.
function Invoke-Preparation($hw, [bool]$usedOnly) {
    $jobs = [math]::Max(2, [int]($hw.Threads * 2 / 3))
    if ($hw.RamGB -lt 24 -or $BenchmarkCase) { $jobs = [math]::Min(4, $jobs) }
    $logs = Join-Path $Root 'logs'
    New-Item -ItemType Directory -Force $logs | Out-Null
    $stamp = [Guid]::NewGuid().ToString('N')
    $shaderArgs = @('shaders', ('"{0}"' -f (Join-Path $env:VICTORY_GAME_DIR 'shaders.rpf')), ('"{0}"' -f (Join-Path $env:VICTORY_GAME_DIR $GameExeName)), '--jobs', "$jobs")
    $warmArgs = @('warm', '--jobs', "$jobs")
    if ($usedOnly) { $warmArgs += '--used' }
    foreach ($step in @(@{Name='shaders'; Args=$shaderArgs}, @{Name='warm'; Args=$warmArgs})) {
        $out = Join-Path $logs "prep-$stamp-$($step.Name).out.log"
        $err = Join-Path $logs "prep-$stamp-$($step.Name).err.log"
        Write-Host "Preparing $($step.Name); log: $out"
        $p = Start-Process -FilePath $Exe -WorkingDirectory $Root -ArgumentList $step.Args -NoNewWindow -Wait -PassThru -RedirectStandardOutput $out -RedirectStandardError $err
        if ($p.ExitCode -ne 0) { throw "$($step.Name) failed (exit $($p.ExitCode)); see $out and $err." }
    }
}

function Start-Warm($s, $hw) {
    if (-not (Test-Ready $s)) { return }
    Set-GameEnv $s (Get-Tier $hw $s)
    if ($f) { $f.Hide() }
    try {
        Invoke-Preparation $hw $false
        Show-Msg 'Shader preparation finished. Check the logs for refused shaders or pipelines.' | Out-Null
    } catch { Show-Msg $_.Exception.Message 'OK' 'Error' | Out-Null }
    finally { if ($f) { $f.Show() } }
}

function Reset-Shaders {
    if (Get-Process victory -ErrorAction SilentlyContinue) { Show-Msg 'Close the game first, then use Fix Shaders.' 'OK' 'Warning' | Out-Null; return }
    if (-not (Test-Path -LiteralPath "$Root\cache")) { Show-Msg 'There is no shader cache to reset. Run Warm Shaders to build one.' | Out-Null; return }
    $old = "$Root\cache-old-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
    Move-Item -LiteralPath "$Root\cache" $old
    # Keep only the newest moved-aside cache (names sort by time).
    Get-ChildItem -LiteralPath $Root -Directory -Filter 'cache-old-*' | Sort-Object Name -Descending | Select-Object -Skip 1 | Remove-Item -Recurse -Force
    Show-Msg "Shader cache moved to $(Split-Path $old -Leaf). Run Warm Shaders next." | Out-Null
}

function Import-Save {
    if (Get-Process victory -ErrorAction SilentlyContinue) { Show-Msg 'Close the runtime before importing a save.' 'OK' 'Warning' | Out-Null; return }
    $d = New-Object Windows.Forms.OpenFileDialog -Property @{ Filter = 'Save (zip)|*.zip'; Title = 'Pick a save zip (SARCxxxx~...zip)' }
    if ($d.ShowDialog() -ne 'OK') { return }
    $slot = Join-Path $Root "data\$TitleId\saves\0009000000000001\00000000-0000-0000-0000-0000$($TitleId.ToLower())"
    $id = [Guid]::NewGuid().ToString('N')
    $tmp = Join-Path $env:TEMP "victory-save-$id"
    $stage = Join-Path $Root "data\save-stage-$id"
    $backup = Join-Path $Root "data\save-backup-$id"
    $storageTo = Join-Path $Root "data\$TitleId\storage"
    $moved = @(); $installed = @()
    try {
        Expand-Archive -LiteralPath $d.FileName -DestinationPath $tmp
        $dirs = @(Get-ChildItem -LiteralPath $tmp -Directory -Recurse | Where-Object Name -match '^(SARC\d+|Player)~')
        if (-not $dirs.Count) { throw 'No save slots found in the zip.' }
        if (@($dirs | Group-Object Name | Where-Object Count -gt 1).Count) { throw 'Duplicate save folder names in the zip.' }
        $stagedSlot = Join-Path $stage 'slot'
        New-Item -ItemType Directory -Force $stagedSlot | Out-Null
        foreach ($x in $dirs) { Copy-Item -LiteralPath $x.FullName (Join-Path $stagedSlot $x.Name) -Recurse }
        $storage = Get-ChildItem -LiteralPath $tmp -Directory -Recurse | Where-Object Name -eq 'storage' | Select-Object -First 1
        $entries = @(@{To=$slot; From=$stagedSlot; Backup=(Join-Path $backup 'slot')})
        if ($storage) {
            $stagedStorage = Join-Path $stage 'storage'
            Copy-Item -LiteralPath $storage.FullName $stagedStorage -Recurse
            $entries += @{To=$storageTo; From=$stagedStorage; Backup=(Join-Path $backup 'storage')}
        }
        if (Get-Process victory -ErrorAction SilentlyContinue) { throw 'Runtime started during import; close it first.' }
        foreach ($entry in $entries) {
            if (Test-Path -LiteralPath $entry.To) {
                New-Item -ItemType Directory -Force $backup | Out-Null
                Move-Item -LiteralPath $entry.To -Destination $entry.Backup
                $moved += $entry
            }
            New-Item -ItemType Directory -Force (Split-Path -Parent $entry.To) | Out-Null
            Move-Item -LiteralPath $entry.From -Destination $entry.To
            $installed += $entry
        }
        $kept = if ($moved.Count) { " Previous save: $backup" } else { '' }
        Show-Msg "Imported $($dirs.Count) save folder(s).$kept" | Out-Null
    } catch {
        $reason = $_.Exception.Message
        try {
            foreach ($entry in $installed) { Remove-Item -LiteralPath $entry.To -Recurse -Force }
            foreach ($entry in $moved) { Move-Item -LiteralPath $entry.Backup -Destination $entry.To }
            Show-Msg "Import failed; original save restored or unchanged: $reason" 'OK' 'Error' | Out-Null
        } catch {
            Show-Msg "Import failed: $reason. Rollback also failed: $($_.Exception.Message). Preserve backup $backup." 'OK' 'Error' | Out-Null
        }
    } finally {
        foreach ($path in @($tmp,$stage)) {
            if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }
}

# Tags like v2026.11.28 or v1.2.3(-beta) -> [version]; anything else -> $null.
function ConvertTo-Version($tag) { if ("$tag" -match '^v?(\d+(\.\d+){1,3})') { [version]$Matches[1] } }

function Check-Update {
    try { $r = Invoke-RestMethod "https://api.github.com/repos/$Repo/releases/latest" -Headers @{ 'User-Agent' = 'victory-launcher' } -TimeoutSec 10 }
    catch {
        $code = try { [int]$_.Exception.Response.StatusCode } catch { 0 }
        if ($code -eq 404) { Show-Msg 'No releases published yet.' | Out-Null } else { Show-Msg "Could not check for updates: $($_.Exception.Message)" 'OK' 'Warning' | Out-Null }
        return
    }
    $tag = $r.tag_name
    if (-not $tag) { Show-Msg 'No releases published yet.' | Out-Null; return }
    $latest = ConvertTo-Version $tag; $mine = ConvertTo-Version $Version
    if (-not $Version) {
        if ((Show-Msg "Latest release is $tag. Your version is unknown (no version.txt). Open the download page?" 'YesNo' 'Question') -eq 'Yes') { Start-Process $r.html_url }
    } elseif ($latest -and $mine) {
        if ($latest -gt $mine) {
            if ((Show-Msg "New version $tag (you have $Version). Open the download page?" 'YesNo' 'Question') -eq 'Yes') { Start-Process $r.html_url }
        } else { Show-Msg "You have the latest version ($Version)." | Out-Null }
    } elseif ($tag -eq $Version) { Show-Msg "You have the latest version ($Version)." | Out-Null }
    else { Show-Msg "Latest release is $tag, you have $Version (these versions cannot be compared)." | Out-Null }
}

# ---------- window ----------
# The .cmd starts PowerShell hidden, so any startup error is shown in a message box.
try {
$hw = Get-Hardware
$s = Load-Settings
if ($BenchmarkCase) {
    # In-memory only; do not overwrite the user's INI or use inherited extra switches.
    if ($GameDirectory) { $s.GameDir = (Resolve-Path -LiteralPath $GameDirectory -ErrorAction Stop).Path }
    $s.Quality = 'Medium'; $s.Resolution = '1080p'; $s.Console = 'Series S'
    $s.FrameRate = if ($BenchmarkUncapped) { 'Uncapped (unstable)' } else { 'Locked 30' }
    $s.Upscaler = 'FSR 3'; $s.UpscaleQuality = 'Performance'; $s.FrameGen = 'Off'
    if ($BenchmarkCase -in @('fsr-off','baseline-native','recovery-native','recovery-profile','recovery-map','recovery-file','recovery-align','recovery-readback-profile','recovery-range','recovery-wc-alias','recovery-wc-full','recovery-queue-evict','recovery-trips','recovery-depth1080','recovery-full-mips','recovery-serialized-profile','render-diagnostic','texture-sync-native','depth-native720')) { $s.Upscaler = 'Off' }
    if ($BenchmarkCase -eq 'depth-native720') { $s.Resolution = '720p' }
    if ($BenchmarkCase -eq 'fg3') {
        if ($BenchmarkUncapped) { throw 'FG3 benchmark requires the 30 FPS cap.' }
        $s.FrameGen = 'FSR 3 FG'
    }
    $s.RayTracing = 'Off'; $s.Performance = 'Off'; $s.Overlay = 'On'
    $s.Window = 'Borderless'; $s.Precompile = 'Smart'; $s.Extra = ''
    $s.Extra = switch ($BenchmarkCase) {
        'recovery-native' { 'VICTORY_THIN_THREADS=4;VICTORY_PIPELINE_WORKERS=2;VICTORY_WINDOW_BUDGET_MB=256' }
        'recovery-profile' { 'VICTORY_THIN_THREADS=4;VICTORY_PIPELINE_WORKERS=2;VICTORY_WINDOW_BUDGET_MB=256;VICTORY_PHASE2_PROFILE=1;VICTORY_DROP_LOG=1' }
        'recovery-map' { 'VICTORY_THIN_THREADS=4;VICTORY_PIPELINE_WORKERS=2;VICTORY_WINDOW_BUDGET_MB=256;VICTORY_MAP_ONCE=1' }
        'recovery-file' { 'VICTORY_THIN_THREADS=4;VICTORY_PIPELINE_WORKERS=2;VICTORY_WINDOW_BUDGET_MB=256;VICTORY_CARD_CPU_FILE=1' }
        'recovery-align' { 'VICTORY_THIN_THREADS=4;VICTORY_PIPELINE_WORKERS=2;VICTORY_WINDOW_BUDGET_MB=256;VICTORY_VMEM_ALIGN4=1' }
        'recovery-readback-profile' { 'VICTORY_THIN_THREADS=4;VICTORY_PIPELINE_WORKERS=2;VICTORY_WINDOW_BUDGET_MB=256;VICTORY_WC_STATS=1;VICTORY_PHASE2_PROFILE=1' }
        'recovery-range' { 'VICTORY_THIN_THREADS=4;VICTORY_PIPELINE_WORKERS=2;VICTORY_WINDOW_BUDGET_MB=256;VICTORY_RANGE_MEMO=1' }
        'recovery-wc-alias' { 'VICTORY_THIN_THREADS=4;VICTORY_PIPELINE_WORKERS=2;VICTORY_WINDOW_BUDGET_MB=256;VICTORY_WC_ALIAS_GUARD=1' }
        'recovery-wc-full' { 'VICTORY_THIN_THREADS=4;VICTORY_PIPELINE_WORKERS=2;VICTORY_WINDOW_BUDGET_MB=256;VICTORY_WC_NO_BACK=0' }
        'recovery-queue-evict' { 'VICTORY_THIN_THREADS=4;VICTORY_PIPELINE_WORKERS=2;VICTORY_WINDOW_BUDGET_MB=256;VICTORY_TEXTURE_QUEUE_EVICT=1' }
        'recovery-trips' { 'VICTORY_THIN_THREADS=4;VICTORY_PIPELINE_WORKERS=2;VICTORY_WINDOW_BUDGET_MB=256;VICTORY_CONSTANT_TRIPS=1' }
        'recovery-depth1080' { 'VICTORY_THIN_THREADS=4;VICTORY_PIPELINE_WORKERS=2;VICTORY_WINDOW_BUDGET_MB=256;VICTORY_OUTPUT=1920x1080;VICTORY_RENDER_SCALE=1.0;VICTORY_FFX_SCALE=1.0;VICTORY_DROP_LOG=1' }
        'recovery-full-mips' { 'VICTORY_THIN_THREADS=4;VICTORY_PIPELINE_WORKERS=2;VICTORY_WINDOW_BUDGET_MB=256;VICTORY_PRESSURE_LEVELS=0' }
        'recovery-serialized-profile' { 'VICTORY_THIN_THREADS=4;VICTORY_PIPELINE_WORKERS=2;VICTORY_WINDOW_BUDGET_MB=256;VICTORY_LOOSE_COMPUTE_INSPECT=1;VICTORY_DROP_LOG=1' }
        'render-diagnostic' { 'VICTORY_DROP_LOG=1;VICTORY_PHASE2_PROFILE=1' }
        'texture-sync-native' { 'VICTORY_TEXTURE_NO_WAIT=0' }
        'depth-native720' { 'VICTORY_OUTPUT=1280x720;VICTORY_THIN_THREADS=4;VICTORY_PIPELINE_WORKERS=2;VICTORY_WINDOW_BUDGET_MB=256' }
        'thin4'      { 'VICTORY_THIN_THREADS=4' }
        'thin8'      { 'VICTORY_THIN_THREADS=8' }
        'lane'       { 'VICTORY_LANE_CORE=1' }
        'pipeline24' { 'VICTORY_PIPELINE_WAIT_MS=24' }
        'heap'       { 'VICTORY_HEAP_RECHECK=0' }
        'texture512' { 'VICTORY_TEXTURE_MAX=512' }
        'texture1024' { 'VICTORY_TEXTURE_MAX=1024' }
        'medium-legacy-room' { 'VICTORY_TEXTURE_MAX=1024;VICTORY_TEXTURE_ROOM_PERCENT=75;VICTORY_TEXTURE_KEEP_PERCENT=60;VICTORY_CARD_WINDOWS_MB=768;VICTORY_CARD_WINDOWS_PERCENT=70;VICTORY_CARD_ROOM_FOR_TARGETS_MB=2560' }
        'submit-profile' { 'VICTORY_PHASE2_PROFILE=1' }
        'sample-grad' { 'VICTORY_SAMPLE_GRAD=1' }
        'guard-chunked' { 'VICTORY_GUARD_CHUNKED=1' }
        'storage4' { 'VICTORY_DSTORAGE_WORKERS=4' }
        'storage6' { 'VICTORY_DSTORAGE_WORKERS=6' }
        'storage8' { 'VICTORY_DSTORAGE_WORKERS=8' }
        'relay-priority' { 'VICTORY_RELAY_PRIORITY=1' }
        'copy-scoped' { 'VICTORY_COPY_SCOPED=1' }
        'small-buffer-pool' { 'VICTORY_SMALL_BUFFER_POOL=1' }
        'journal-mirror' { 'VICTORY_PORT_JOURNAL=0;VICTORY_JOURNAL_MIRROR=1' }
        'rt-clamp-alone' { 'VICTORY_BVH_BUILDER=1;VICTORY_AMBIENT_RT=0;VICTORY_RT_CLAMP_ALONE=1' }
        'bvh-native' { 'VICTORY_BVH_BUILDER=1;VICTORY_AMBIENT_RT=0' }
        'relay-copy' { 'VICTORY_RELAY=2;VICTORY_RELAY_COPY=1;VICTORY_SEND_OWN=1' }
        'reserve-release' { 'VICTORY_RESERVE_RELEASE=1' }
        'library-backoff' { 'VICTORY_LIBRARY_SAVE_BUSY_S=180;VICTORY_LIBRARY_SAVE_PRESSURE_S=600' }
        'workers2'   { 'VICTORY_PIPELINE_WORKERS=2' }
        'join12'     { 'VICTORY_JOIN_PARTS=12' }
        'join8'      { 'VICTORY_JOIN_PARTS=8' }
        'land2'      { 'VICTORY_LAND_THREADS=2' }
        'helper'     { 'VICTORY_HELPER_PRIORITY=1' }
        'submit2'    { 'VICTORY_SUBMIT_FRAMES=2' }
        'ram-cache64' { 'VICTORY_STAGING_MAX_MB=64' }
        'vram-keep68' { 'VICTORY_TEXTURE_KEEP_PERCENT=68' }
        'vram-room80' { 'VICTORY_TEXTURE_ROOM_PERCENT=80' }
        'send-spare64' { 'VICTORY_SEND_SPARE_MB=64' }
        'send-spare128' { 'VICTORY_SEND_SPARE_MB=128' }
        'profile'    { 'VICTORY_PHASE2_PROFILE=1' }
        default      { '' }
    }
}
if ($NoGui) { Start-Game $s $hw; exit }
if ($Warm) {
    if (-not (Test-Ready $s)) { exit 1 }
    Set-GameEnv $s (Get-Tier $hw $s)
    Invoke-Preparation $hw $false
    exit 0
}

$Red = [Drawing.Color]::FromArgb(237, 28, 36); $Dark = [Drawing.Color]::FromArgb(20, 20, 22)
$Panel = [Drawing.Color]::FromArgb(38, 38, 42); $Text = [Drawing.Color]::FromArgb(230, 230, 232); $Muted = [Drawing.Color]::FromArgb(150, 150, 156)
$f = New-Object Windows.Forms.Form -Property @{ Text = "VIctory $Version".Trim(); Size = '520,620'; StartPosition = 'CenterScreen'; FormBorderStyle = 'FixedSingle'; MaximizeBox = $false; BackColor = $Dark; ForeColor = $Text; Font = New-Object Drawing.Font('Segoe UI', 10) }
$title = New-Object Windows.Forms.Label -Property @{ Text = 'VIctory'; Font = New-Object Drawing.Font('Segoe UI Semibold', 22); ForeColor = $Red; Location = '20,12'; AutoSize = $true }
$vramText = if ($hw.VramGB) { "$($hw.VramGB) GB" } else { 'VRAM ?' }
$hwText = "$($hw.Gpu) ($($hw.Gen), $vramText)`n$($hw.Cpu), $($hw.RamGB) GB RAM"
if ($hw.Warning) { $hwText += "`nWarning: $($hw.Warning)" }
$hwl = New-Object Windows.Forms.Label -Property @{ Text = $hwText; ForeColor = $Muted; Location = '22,58'; Size = $(if ($hw.Warning) { '470,52' } else { '470,40' }) }
$f.Controls.AddRange(@($title, $hwl))

$y = 110
$boxes = @{}
function Add-Row($label, $key, $items) {
    $l = New-Object Windows.Forms.Label -Property @{ Text = $label; Location = "22,$($script:y + 3)"; Size = '150,24' }
    $c = New-Object Windows.Forms.ComboBox -Property @{ DropDownStyle = 'DropDownList'; Location = "180,$script:y"; Size = '300,26'; BackColor = $Panel; ForeColor = $Text; FlatStyle = 'Flat' }
    $c.Items.AddRange($items); $c.SelectedItem = $s[$key]; if ($c.SelectedIndex -lt 0) { $c.SelectedIndex = 0 }
    $f.Controls.AddRange(@($l, $c)); $script:boxes[$key] = $c; $script:y += 36
}
Add-Row 'Quality' 'Quality' @('Auto', 'High', 'Medium', 'Low')
Add-Row 'Resolution' 'Resolution' @('Auto', '1080p', '1440p', '4K')
Add-Row 'Console profile' 'Console' @('Auto', 'Series X', 'Series S')
Add-Row 'Frame rate' 'FrameRate' @('Locked 30', 'Uncapped (unstable)')
Add-Row 'Upscaler' 'Upscaler' @('Auto', 'FSR 4 (RX 9000)', 'FSR 3', 'Off')
Add-Row 'Upscale quality' 'UpscaleQuality' @('Performance', 'Balanced', 'Quality')
Add-Row 'Frame generation' 'FrameGen' @('Off', 'Auto (newest for this card)', 'FSR 3 FG', 'FSR 4 FG (RX 9000)')
Add-Row 'Ray tracing' 'RayTracing' @('Off', 'Software')
Add-Row 'Window' 'Window' @('Borderless', 'Windowed')
Add-Row 'F3 overlay at start' 'Overlay' @('Off', 'On')
Add-Row 'Mouse and keyboard' 'Mouse' @('On', 'Off')
Add-Row 'Performance mode' 'Performance' @('Off', 'On')
Add-Row 'Compile shaders first' 'Precompile' @('Smart', 'Full', 'Off')

$gl = New-Object Windows.Forms.Label -Property @{ Text = 'Game folder'; Location = "22,$($y + 3)"; Size = '150,24' }
$gt = New-Object Windows.Forms.TextBox -Property @{ Text = $s.GameDir; Location = "180,$y"; Size = '230,26'; BackColor = $Panel; ForeColor = $Text; BorderStyle = 'FixedSingle' }
$gb = New-Object Windows.Forms.Button -Property @{ Text = '...'; Location = "415,$($y - 1)"; Size = '65,28'; FlatStyle = 'Flat'; BackColor = $Panel }
$gb.Add_Click({ $d = New-Object Windows.Forms.FolderBrowserDialog; if ($d.ShowDialog() -eq 'OK') { $gt.Text = $d.SelectedPath } })
$f.Controls.AddRange(@($gl, $gt, $gb)); $y += 36
$xl = New-Object Windows.Forms.Label -Property @{ Text = 'Advanced switches'; Location = "22,$($y + 3)"; Size = '150,24' }
$xt = New-Object Windows.Forms.TextBox -Property @{ Text = $s.Extra; Location = "180,$y"; Size = '300,26'; BackColor = $Panel; ForeColor = $Text; BorderStyle = 'FixedSingle' }
$f.Controls.AddRange(@($xl, $xt)); $y += 44

$tierl = New-Object Windows.Forms.Label -Property @{ Location = "22,$y"; Size = '460,22'; ForeColor = $Muted }
$f.Controls.Add($tierl); $y += 30
# Read-Form only updates $s; victory.ini is written on Play, Warm Shaders and close.
function Read-Form { foreach ($k in $boxes.Keys) { $s[$k] = [string]$boxes[$k].SelectedItem }; $s.GameDir = $gt.Text.Trim(); $s.Extra = $xt.Text.Trim() }
function Show-Tier { Read-Form; $tierl.Text = 'This PC: ' + (Get-Tier $hw $s).Summary }
foreach ($c in $boxes.Values) { $c.Add_SelectedIndexChanged({ Show-Tier }) }

$play = New-Object Windows.Forms.Button -Property @{ Text = 'PLAY'; Location = "22,$y"; Size = '458,48'; FlatStyle = 'Flat'; BackColor = $Red; ForeColor = 'White'; Font = New-Object Drawing.Font('Segoe UI Semibold', 14) }
$play.FlatAppearance.BorderSize = 0
$play.Add_Click({ Read-Form; Save-Settings $s; Start-Game $s $hw })
$f.Controls.Add($play); $y += 58
$btns = @(
    @('Warm Shaders', { Read-Form; Save-Settings $s; Start-Warm $s $hw }), @('Fix Shaders', { Reset-Shaders }), @('Import Save', { Import-Save }),
    @('Logs', { New-Item -ItemType Directory -Force "$Root\logs" | Out-Null; Start-Process "$Root\logs" }), @('Updates', { Check-Update })
)
$x = 22
foreach ($b in $btns) {
    $bt = New-Object Windows.Forms.Button -Property @{ Text = $b[0]; Location = "$x,$y"; Size = '88,32'; FlatStyle = 'Flat'; BackColor = $Panel; ForeColor = $Text; Font = New-Object Drawing.Font('Segoe UI', 8.5) }
    $bt.FlatAppearance.BorderColor = [Drawing.Color]::FromArgb(70, 22, 26)
    $bt.Add_Click($b[1]); $f.Controls.Add($bt); $x += 92
}
$f.Add_FormClosing({ try { Read-Form; Save-Settings $s } catch { } })
Show-Tier
# Tall enough for every row and the buttons (the list of options grew past the old fixed height).
$f.ClientSize = New-Object Drawing.Size($f.ClientSize.Width, ($y + 32 + 16))
# Small or scaled screens: never taller than the screen (it scrolls instead), and on screen.
$work = [Windows.Forms.Screen]::PrimaryScreen.WorkingArea
if ($f.Height -gt $work.Height) { $f.AutoScroll = $true; $f.Height = $work.Height; $f.Width += 20 }
$f.StartPosition = 'Manual'
$f.Location = New-Object Drawing.Point(($work.X + [math]::Max(0, ($work.Width - $f.Width) / 2)), ($work.Y + [math]::Max(0, ($work.Height - $f.Height) / 2)))
[void]$f.ShowDialog()
[Environment]::Exit(0)   # also ends the -NoExit console the .cmd opened
} catch {
    if ($NoGui -or $Warm) {
        [Console]::Error.WriteLine($_.Exception.Message)
        exit 1
    }
    [void][Windows.Forms.MessageBox]::Show("The launcher hit an error:`n`n$($_.Exception.Message)`n`n$($_.InvocationInfo.PositionMessage)", 'VIctory', 'OK', 'Error')
    [Environment]::Exit(1)
}
