# Ryzen 5 5600 / RX 7700 XT benchmark handoff

Target: Ryzen 5 5600 (6C/12T), RX 7700 XT (12 GiB), 16 GiB DDR4-3200, Windows 11, 1080p, NVMe. The existing release directory must contain victory.exe, its dependencies, and the user's own assets outside the source repository. Do not run concurrent warm, build, or game processes.

## Baseline (existing runtime, without rebuilding)

From the source checkout, in Windows PowerShell:

```powershell
$runtime = Read-Host 'Full path to extracted VIctory release folder'
$game = Read-Host 'Full path to your game folder'
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\release\VIctory.ps1 -NoGui -BenchmarkCase baseline -RuntimeRoot "$runtime" -GameDirectory "$game"
```

The launcher waits for successful shader translation and recorded-pipeline warm-up, then waits for game exit. The original INI is not saved. Each run writes a uniquely named settings, runtime log, and frame CSV in the runtime's logs folder. Keep the runtime, driver, save, resolution, cap, and measurement scene unchanged. Do not collect gameplay samples while shaders are still compiling.

Use a reproducible save and route; run three baseline trials and three trials of each candidate (interleave baseline and candidate). Start with 30 FPS cap and frame generation off; repeat the leading candidates with -BenchmarkUncapped (the existing launcher sets a 16.667 ms interval, not a truly unlimited rate). Do not compare different caps. Profile is a separate diagnostic run, not an FPS verdict.

## CPU experiment order

| Case | Changed setting compared with baseline |
|---|---|
| thin4 / thin8 | 4 or 8 translation workers, compared with 6 |
| land2 | 2 landing workers instead of 3 |
| workers2 | 2 runtime pipeline workers instead of 3 |
| helper | Above-normal helper priority |
| lane | Reserve one physical core for submit |
| submit2 | Two queued frames instead of one |
| join8 / join12 | Smaller submission join sizes instead of 16 |
| pipeline24 | Shorter graphics pipeline wait budget |
| heap | Disable heap recheck (verify animated surfaces and textures) |
| texture512 | Lower texture resolution ceiling (verify picture quality) |
| texture1024 | The Medium texture ceiling before it became 2048 (A/B for the new default) |
| medium-legacy-room | The Medium texture room/keep/targets/windows caps before the 12 GB policy took over (A/B for the new default) |
| sample-grad | Opt-in compute shader gradients; separate translation cache; warm both variants before measuring |
| guard-chunked | Limit exclusive remap journal lock holds to 256 blocks; check concurrent faults and image correctness |
| storage4 | Four DirectStorage workers, CPU contention A/B on Ryzen 5600 |
| storage6 | Six DirectStorage workers, CPU contention A/B on Ryzen 5600 |
| storage8 | Eight DirectStorage workers, CPU contention A/B on Ryzen 5600 |
| submit-profile | Same settings as baseline with the per-stage profiler (VICTORY_PHASE2_PROFILE=1): where the submitting thread's preparing goes, before it is split up. A diagnostic run, not an FPS verdict |
| ram-cache64 | Reduce the staging allocation ceiling from 96 to 64 MiB (may slow streaming) |
| vram-keep68 | Keep idle textures until 68% rather than 60% of local budget (may increase commit) |
| vram-room80 | Admit textures to 80% rather than 75% of local budget (watch shared GPU memory) |
| profile | Detailed CPU/lock/OS profiler |

Change only the case argument. Compare 180-second intervals using the CSV elapsed time of the identical scene; record scene start separately for each run.

```powershell
$csv = Get-ChildItem -LiteralPath (Join-Path $runtime 'logs') -Filter 'frames-bench-baseline-*.csv' | Sort-Object LastWriteTime -Descending | Select-Object -First 1
$start = [double](Read-Host 'Scene start in elapsed CSV seconds')
.\scripts\summarize-frames.ps1 -Path $csv.FullName -StartSeconds $start -DurationSeconds 180 | Format-List
```

Accept changes only after repeatable native FPS or tail-latency improvement, no new rendering regressions, no device removal/OOM, and a 30-minute streaming run without growing commit pressure. A profiler or capped run can hide throughput gains; evaluate uncapped-mode runs separately. Record GPU utilization, local/shared VRAM, system commit and the exact settings log.

## Engine candidate

The thin-list mutex change is a separate source commit and requires a Windows MSVC release build. Use a separate copy of the runtime directory; replace its executable with the candidate build only in that copy. Reuse the same save and matching warmed caches, keeping baseline binaries intact. Record the executable SHA-256 for both trials. No measured performance gain is claimed until the A/B is complete.

Do not merge into main until Windows CI and real hardware validation are complete.

## RAM and VRAM candidates

Use the engine candidate with the same baseline settings first. The proactive reclaim path no longer waits for another reclaim, and the low-commit texture keep watermark never rises above an explicit low setting. Forced allocation-failure recovery still waits as before. Run the three memory cases individually, not combined; keep texture quality and the route identical. Measure local/shared GPU memory and commit alongside frame times; reject higher texture retention if it increases paging, missing textures or stalls. These settings are experiments, not new production defaults.

## Shader cache and CPU build candidates

Warm cache lookups now hash the unchanged byte stream without joining the shader container and fingerprint, and read the cache entry directly before converting. Shader content and key format stay unchanged. The launcher caps preparation at four workers on sub-24 GiB systems; benchmark preparation applies the same cap to shader translation and pipeline warm-up. A successful warm command can still report unsupported shaders or refused pipelines: inspect its output before using a run as a warm-cache comparison.

From a Windows MSVC checkout, with the runtime closed and a shared target directory configured (if used), build and preserve both candidates:

```powershell
.\scripts\build-cpu-profile.ps1 -Profile portable
.\scripts\build-cpu-profile.ps1 -Profile zen3
```

The script uses the normal Cargo target directory and copies each executable to a separate profile filename within it, recording its SHA-256. It does not install into a game directory or alter global Cargo settings. Use only the Zen 3 executable on a compatible CPU; test it against the portable build of the same source commit, with identical settings, matching warm caches and the same route. CPU-specific code generation is experimental, not a measured performance gain.

## Transfer and upscaling candidates

The send pool now avoids re-sorting within its budget and releases evicted COM buffers outside its mutex. The pressure trim respects the configured ceiling. Empty sends do not initialize the scatter pipeline. FSR keeps its seven resource references on the stack and reuses the resource descriptions for first-dispatch logging; the dispatch dimensions, motion inputs and resource states are unchanged.

Compare `send-spare64` and `send-spare128` individually against the 24 MiB baseline. Larger idle upload pools may reduce allocation churn but cost shared-memory headroom. Reject either if commit or stalls increase. `fsr-off` compares the game's own upscaler with host FSR 3 at the same output and console profile; verify the provider and actual render/output dimensions in runtime telemetry rather than assuming an internal render ratio. `fg3` is a separate capped-30 experiment, not a native throughput result. Report displayed FPS from the frame generation/present telemetry separately from the native frame-time CSV; do not infer a 2x gain from the setting alone.

## Final validation and automatic profile

A uniquely identified Ryzen 5 5600 / RX 7700 XT / 15–16 GiB Windows 11 host gets the explicitly named conservative profile (6 translation, 3 landing and 3 pipeline workers). Other hardware keeps generic Auto; manual quality and extra switches still win. Candidate values are not silently promoted. Benchmark sessions now write matching metadata JSON with hardware, driver, executable hash, cap, FG state and exit code. Memory heartbeat includes available physical RAM and commit headroom.

Create a CSV manifest with columns `Group,Path,StartSeconds`, three or more completed baseline and candidate trials each (paths to frame CSVs; relative paths resolve beside the manifest). Run `scripts/compare-benchmarks.ps1 -Manifest <path> -DurationSeconds 180`. The script rejects mixed hardware/caps/FG, incomplete runs and detected fatal markers, shows per-trial and group medians; different executable hashes are allowed across groups, not within one group. It reports a screening result only, not a release certificate. Separately run a 30-minute streaming session, inspect memory heartbeat and visual correctness, check driver stability, and retain the logs. Frame generation is evaluated separately; no automatic promotion or main merge.

## Second review: memory and pipeline reliability

The thin worker pressure gate counts workers admitted before pressure rose. Its bounded timeout remains an explicit progress escape (logged), not a hard concurrency guarantee. Proactive and allocation-failure reclaim cooldowns are independent. Pressure texture sweeps limit collected candidates to the inspection budget instead of skipping uninspected candidates. The shader cache is best effort: failed writes no longer discard successful in-memory translations; failed refreshes leave the previous entry intact. Warm-up uses a new completion journal containing successful pipelines only, and rejects successful worker exits with missing or out-of-order reports. Old completion records are not trusted, but existing shader and driver caches are retained. Actual game behavior and memory pressure still need hardware validation.

## Second review: transfer, installation and measurement

Transfer interval merging compacts the input allocations in place; discarded thin streams are released outside the shared pool mutex. Single short-pair copy jobs run directly. The launcher explicitly selects the detected supported adapter, checks the requested FidelityFX files, and stops on preparation-process failure; stdout and stderr are retained. Save imports stage their files before replacing active directories and attempt rollback on failure. The CPU-profile build places the pinned Agility SDK beside the explicit target executable before linking, and beside the exported candidates. To install a candidate, preserve its D3D12 directory beside victory.exe and provide the existing release dependencies separately.

The frame CSV now includes `presented` (1 only for intervals between consecutive successful presents). Metadata schema 2 records effective settings and the title executable hash. The strict comparison refuses older CSVs, incomplete samples, occluded/failed intervals, mismatched title binaries, mismatched actual GPU logs and profiling/FG cases. Draw-count differences are flagged for manual review; not every rendering regression changes draw count. Check preparation logs for refused pipelines even when the command exits successfully. For a first install, run a non-benchmark session to populate the pipeline book before measuring. Run `scripts/test-benchmark-tools.ps1` locally without a game to check PowerShell parsing and synthetic frame CSV behavior. No automatic Windows settings changes or hardware performance claims are made.

## First hardware test follow-up (phases 22–29)

The first native run reached gameplay but did not meet the performance or rendering target. Shared GPU usage approached its budget, proactive sweeps repeatedly returned little commit, and per-chunk recording admission repeatedly exceeded its cap. Changes: proactive sweeps back off when neither shared percentage nor commit improves; forced recovery and the critical commit floor retain their existing cooldown. Recording admission now occurs once per nonempty scheduled run, with a short bounded wait; it is still not a hard memory cap. The idle shared-window budget includes pinned and recent copies without releasing any referenced resource. The heap slot union uses sorted bitmap output and a linear merge. Depth-dependent dropped draws are counted separately; the first incompatible target warning includes host view sizes. No unknown pipeline ABI is guessed, and no incompatible depth target is bound. Unsupported pipeline methods, tiling and reflection remain open correctness issues.

Keep the first executable, cache, settings and logs. Build the new portable candidate into a separate runtime directory. Use the new launcher for both binaries with `-NoGui -BenchmarkCase baseline-native -RuntimeRoot <runtime> -GameDirectory <game>`; this matches the first test's own upscaler, 1080p Medium Series S, 30 cap and FG off. Warm each runtime independently before measurements; use the same save, route and driver. For the next diagnostic candidate, `recovery-native` changes three explicit knobs (four thin workers, two pipeline workers, 256 MiB idle window budget); it is a combined experimental profile, not an established faster default. `texture-sync-native` changes only texture refresh synchronization, and `render-diagnostic` collects drop reasons and CPU/lock timings (exclude its FPS from comparisons). Keep the existing RDNA4 crash shield. Do not discard the old cache or force a depth binding. Capture matching F3 screenshots and log unsupported calls, depth-dependent skips, total drops, shared memory, commit, heap time and frame pacing. Separate the intentional RT-off builder drops from genuinely missing rendering. A/B and visual validation are pending real hardware.

The whole-session `scripts/summarize-runtime.ps1 -Path <run-log>` report is also included in benchmark comparisons. Missing counters on older binaries are null, not zero; sparse warning counts are lower bounds. The builder suppression counter includes intentionally disabled RT and all-or-none guard refusals, not just missing pipelines. A valid reflection output no longer emits a misleading warning. Indexed draw drop logging is enabled in release diagnostic mode as for the other draw paths. None of these reporting changes implements the missing pipeline ABI or restores unsupported graphics features.

Texture streaming follow-up: recheck frame delays now scale down when observed frame times exceed 33 ms, preserving the existing schedule at 30 FPS and above. This reduces the opportunity for stale textures during very slow playback without disabling the recheck budget. The texture service queue partitions away entries outside the maximum reachable newest/oldest ends, then sorts only the served candidates; both classes retain the existing alternating fairness order, with a deterministic index tie-break. Tests cover the partitioned order versus the full sort and low-FPS recheck timing. No new texture format support is claimed.

## Second hardware test follow-up (phases 30–37)

The second run (242 s) reached gameplay earlier, but visual corruption and poor open-world FPS remain. The log reports a 1280x720 depth target against a 1920x1080 color target, 120 depth-related skips, unsupported texture readback tiling, persistent descriptor fallback writes, very low free commit and frequent elevated-pressure admissions. Do not infer an equal-scene FPS gain from the shorter warm run.

- Phase 30: incomplete RTV bindings no longer shift later color outputs or cache an unsuccessful binding; failed DSV descriptor allocation is recognized and depth-dependent draws remain guarded. The actual 720/1080 target mismatch is not solved. `depth-native720` is an isolated output-resolution experiment, not a same-resolution FPS comparison. The existing verified output patch is requested only in this case; it may not resolve the internal render scale.
- Phase 31: both unknown pipeline slots remain explicitly unsupported. The existing logs show repeated pointer/size-like fields, but not their semantics. Local ABI investigation must correlate the actual call sites, parameter construction, shader metadata and pipeline state; no arbitrary pointer reinterpretation, successful null object or game data in git.
- Phase 32: reject readbacks with an unaddressable layout before scheduling GPU work and report the actual swizzle and layout. Reject incompatible host mip/array shapes before copying. XOR addressing still needs verified console swizzle equations and fixtures; early rejection saves work but cannot restore missing CPU texture contents.
- Phase 33: transient host texture allocation failures remain queued for later room instead of being marked complete. The new retry counter identifies how often this path is taken.
- Phase 34: generation replacement or removal clears obsolete full-card holds. Invalid output bindings are tracked separately; resource lifetime and descriptor ownership guards remain.
- Phase 35: runs-only buffer sends no longer require the scatter compute pipeline. Existing byte ranges and fence ordering are preserved.
- Phases 36–37: only emergency recording admission incurs a bounded wait. Elevated pressure retains pool/residency policy and records cap exceedance without stalling progress. Wake a single waiter on a worker's release. Commit floor, allocation failure recovery, queue ordering and submission limits remain intact. This is an experimental latency correction, not a verified RAM or FPS improvement.

Retest with the existing `recovery-native` profile first; separately use `depth-native720` to investigate the mismatch, and `render-diagnostic` for drop causes. Visual verification and the actual missing ABI and swizzle implementation remain open. Do not enable frame generation as a substitute for native performance or correctness.

Follow-up: failed host texture creation is retryable even with lazy creation disabled or another thread racing to create the same copy. Retry scheduling is generation-checked and does not get immediately reset by a room notification. Completed and rechecked entries release stale holds. Readbacks of exact duplicate ranges keep only the last occurrence while preserving the submission order of distinct overlapping ranges. New regression tests cover queue generation/hold lifetime and readback order; runtime summary includes the new drop and retry counters. Invalid allocations are still guarded by existing ticket invalidation.

## Third hardware run: crash containment and evidence (phases 38–45, candidate)

Run 2026-11-30 16:21:31 local, recovery-native: 157 seconds, exit -805306369 (0xCFFFFFFF), no explicit fatal marker in the supplied runtime log. Last log precedes the recorded exit. Heartbeats show physical RAM down to 101 MiB, local usage 8207 MiB against a 4894 MiB budget, shared usage 4631 MiB and free commit 1522 MiB on the last heartbeat. Reclaim samples reached 455 MiB commit. These establish pressure, not the termination cause. Warm preparation completed; the existing 25709 shader entries and 195 unsupported translations are separate from runtime pipeline coverage.

- Phase 38: capture benchmark stdout, stderr, PID, hex exit code, time-correlated Windows Application/System events and pagefile usage on nonzero exit. The original crash's event records are not available remotely; inspect them on the host. No automatic pagefile, TDR or WER changes.
- Phase 39: bound admission waits to 4 ms (elevated) or 16 ms (emergency), for new back lists only; existing recordings can finish. Still a soft cap with a bounded escape, not a hard allocation guarantee.
- Phase 40: under critical commit, or host pressure plus an exhausted local budget, release fully rested empty pool blocks; never release live/resting pieces. This does not prove all shared shadow copies are reclaimable.
- Phase 41: detect physical exhaustion and local budget contraction independently of commit-only backoff. Block speculative bindless texture growth at the live local budget when residency is enabled, even if the speculative cache floor or explicit cache limit would allow it. Required render targets retain their original path.
- Phases 42–43: open. The 0x1c8 and 0x218 methods still return E_NOTIMPL; no supported descriptor contract or correct console XOR addressing fixtures have been established. Do not substitute fake pipelines or linear readback for unknown swizzle. The third run did not log the unsupported-swizzle warning; its absence is not proof of implementation.
- Phases 44–45: runtime summary adds over-budget heartbeat count, reclaim commit minimum and timestamps; regression cases cover new pressure classification, soft admission policy, empty pools and budget guard. New admission counts refer only to new back lists; do not directly compare them with the earlier all-run escape counts.

Validation: build the same branch commit on Windows, retain existing cache and prior binary, inspect CI and run scripts/test-benchmark-tools.ps1. Repeat recovery-native with the same save, 1080p and FG off. Preserve meta, CSV, runtime log, stdout/stderr, crash JSON (if produced), screenshots and the host event records for the original failure. Note the pagefile configuration and baseline headroom; if it changes, record a separate case rather than claiming an engine-only improvement. Treat all changes as candidate fixes until real runtime stability and image correctness are verified. Do not merge main based only on CI.

## CPU-side render candidate (phases 46–70)

The third hardware run showed high host-side render preparation/copy/heap cost and low estimated GPU queue busy fraction, followed by severe system-memory pressure. The five ranges below are candidate improvements to hot paths, not completed architectural replacements or a demonstrated native FPS gain. The 38–45 candidate passed GitHub CI (run 46429280779), but was not rerun on the user's GPU before these changes.

- 46–50 (translation): move allocation outside the recycled command-stream mutex; restrict idle stream retention during pressure, trim recycled words during emergency reclaim. Never discard active chunks or descriptor records retained by a recording. Worker scheduling and dependency order remain unchanged.
- 51–55 (memory): use the existing indexed work pool directly for immutable parallel copy groups, avoiding per-job boxed closures and mutexes. Keep the exact source/destination ranges, copy splits and completion barrier. This is not a new direct Xbox-to-PC mapping scheme; remaining shadow/readback bytes require hardware and correctness measurements.
- 56–60 (descriptors): avoid a duplicate liveness probe for cached slots already scheduled for the current heap pass; separately validate orphaned cached slots. Keep record generation checks, table ownership and periodic 16-part validation. Disjoint sorted slot unions reuse input storage.
- 61–65 (streaming): collect due texture entries and census in one pass under the queue lock, preserve priority and generation checks, compact pending descriptor flips without rebuilding the pending vector. No skipped uploads, reduced texture quality, or unsupported console format implementation.
- 66–70 (submission): compact overlapping/touching pending readback ranges in place; avoid sorting an already normalized union when no new valid ranges arrive. Preserve submission ordering and fence/relay semantics. This does not remove CPU/GPU synchronization dependencies.

Use `recovery-native` for normal measurement, on both the previous executable and the candidate. `recovery-profile` adds phase2 and drop logging to the *same* recovery settings; use it separately to measure CPU preparation, heap, transfer, lock and wait time, not for native FPS comparisons. For completed scene-aligned trials use `scripts/compare-benchmarks.ps1 -Manifest <manifest> -DurationSeconds 180 -SameSettings`; baseline and candidate must have identical case and effective settings, with three valid trials in each group. Failed and diagnostic runs remain excluded; retain all failed-run evidence separately. The first priority is crash-free rendering with comparable screenshots, not merely a higher frame count. Keep the previous executable and shader cache. Missing 0x1c8/0x218 ABI and XOR swizzle correctness, actual draw completeness, host-memory stability and end-to-end speed are still open until verified.


## Phase 101–140 port candidate (2026-11-30)

Preserve the locally validated 7dda003 baseline. Its benchmark ended on
operator-controlled termination (not a demonstrated crash); the last
report was 12.3 fps, 28.8 ms preparation, 5062 draws and 282 dropped
draws/dispatches. This is not a controlled same-scene comparison.
The same report showed 36565 waiting texture slots, 23625 waiting for
memory, 21226 first uploads missing largest mips, zero restored, and
1061183 cumulative room refusals. It also logged a 1280x720 depth target
against 1920x1080 color and a 256x256, 4-byte, swizzle-27 readback.

The next branch incorporates the exact three Windows validation fixes
from 7dda003 (dependency, joined test dirty ranges and watch test isolation).
It retains the previously added range memo, bounded serial mapping batches
and serialized compute format inspection. Native/default modes retain
existing shader and readback decisions unless noted.

| Workstream | Implemented candidate | Still open |
| --- | --- | --- |
| 101–105 | Bounded range memo and serial remap locking, opt-in | Actual timing, cross-thread mapping work |
| 106–110 | Byte-level WC floor and conservative small-shadow alias retention, opt-in | Full memory-class/partial-piece readback and alias lifetime proof |
| 111–115 | Pin immediate descriptor publication, common queue accounting and optional bounded idle eviction | Fence-safe eviction of slots holding resident copies; mip restoration |
| 116–120 | Proven constant-trip loop analysis, opt-in and separate shader cache identity | Folded/local wave architecture and real RDNA3 shader validation |
| 121–125 | Aligned R32 water SW_64KB_R_X for both consoles, native 1080 depth diagnosis | General XOR, depth/RT dimension reconciliation, stencil/lighting correctness |
| 126–130 | Guarded FSPX inspection while retaining fallback | Real 0x1c8/0x218 implementation and missing shader instructions |
| 131–135 | Queue starvation/CPU/GPU metrics, optional timer shutdown metadata, A/B screen | Gameplay streaming and pressure validation |
| 136–140 | Isolated one-variable native profiles and synthetic telemetry tests | Full Windows build, test gates and actual RDNA3 A/B trials |

Reference ports: VIctory-NVIDIA #3818 (range memo), #3850 (mapping),
#3838 (readback), #3840 (descriptor generation), #3844 (constant trips),
a231183 (water XOR, XCL golden vectors). The narrow water equations were
checked independently in Python: both Series S/X map 65536 distinct aligned
texels and match upstream FNV-1a digests c0e94c4e1b16af25 and 49527ce701b6e325.
This does not validate the Rust/Windows implementation.

### Isolated profiles

Run the existing recovery-native case first on the new build with all
experimental switches off. For each later case, compare only the indicated
variable against the same binary and same route. All retain external
upscaler and frame generation off. Do not infer that internal resolution
or rendering is identical from the window dimensions.

- recovery-range: VICTORY_RANGE_MEMO=1
- recovery-map: VICTORY_MAP_ONCE=1
- recovery-wc-alias: VICTORY_WC_ALIAS_GUARD=1
- recovery-queue-evict: VICTORY_TEXTURE_QUEUE_EVICT=1
- recovery-trips: VICTORY_CONSTANT_TRIPS=1 (separate translation key)
- recovery-file / recovery-align: existing experiments
- recovery-wc-full: diagnostic with WC skipping disabled; monitor RAM and stalls
- recovery-depth1080: diagnostic with requested 1080p and unit render/FFX scales;
  the Series S scale path is experimental. Never count it as an engine-only FPS gain.
- recovery-full-mips: diagnostic with pressure mip reduction disabled; may
  expose waiting black textures instead of blurry textures. No quality reduction
  is introduced by this candidate.
- recovery-serialized-profile: guarded FSPX inspection; no fake pipeline success.

Use the launcher optional -BenchmarkDurationSeconds only when automatic
termination after the chosen process lifetime is desired (allow enough time
for loading plus gameplay). It records the actual process exit code and
benchmark-timer termination only when the launcher itself stops its child.
External stops and unexpected exits remain separate; don't retroactively
reclassify old metadata. compare-benchmarks.ps1 -SameSettings screens identical
settings; -AllowedSettingChanges VICTORY_RANGE_MEMO (for example) allows one
named setting difference only. Diagnostic profiles are excluded from native
FPS comparisons. Capture screenshots, route start time, memory headroom,
CSV and logs in each run. No test skipping, no cache wipe and no merge to main.

The new branch is not compiled or hardware-tested here. It is a candidate,
not a completed phase-140 acceptance. Use Windows cargo check, both Clippy
gates, normal and all-features tests, PowerShell tools, and release build
before real gameplay.
