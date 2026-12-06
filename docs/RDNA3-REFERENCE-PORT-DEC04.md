# RDNA3 reference ports — December 4, 2026

Target: Windows D3D12, Ryzen 5 5600 (6C/12T), RX 7700 XT (12 GiB), 16 GiB RAM.
Branch base: 5671fc5406e965b1a6971faf67e37a022fb2f1f5. No measured gain claimed.

## Experimental switches

| Case | Scope | Reference |
|---|---|---|
| small-buffer-pool | bounded 2 x 64 MiB per kind; fence-retired pieces; committed fallback | Foxhound #547 |
| journal-mirror | bounded 1 MiB lock-free clean-page check, exclusive journal only | Foxhound #527 partial |
| bvh-native | enable existing software BVH builder, no ambient RT cap | baseline comparison |
| rt-clamp-alone | separate in-place indirect clamps for named trace dispatches | xmem #445 partial |
| fg3 | existing FSR3 FG path, not a substitute for native FPS | xmem #324 allocator compatibility |
| relay-copy | prerequisite test only; not SUBMIT_SPLIT | Foxhound c0b6977 |

## SUBMIT_SPLIT status

The card upload snapshot and record stages are separated in source, but deliberately run consecutively under the existing locks. The upstream handoff is not yet enabled. Our fork differs from Foxhound: fetchguard::may_copy falls back to the drawing queue on overlapping in-flight writers. A published-but-unsent flight would invalidate the assumption that line.target is already on the drawing queue. A naive port can deadlock if a sender waits for a landing whose fallback fetch depends on that sender.

CPU-only prototype (not wired into runtime): `submit_handoff.rs` implements FIFO handoff, job and byte budgets including the active job, rejected payload ownership, and failure/panic receipt cancellation. Tests cover FIFO, backpressure, and error/panic shutdown. A CPU receipt is not a GPU completion fence. Proposed first runtime experiment: at most two accepted jobs, 64 MiB of owned CPU payload in total, and drain before any synchronous fallback. Do not wait for receipts while holding locks needed by the sender. No FPS benefit is claimed for the prototype.

The spare upload pool now refuses to retain returned buffers when commit pressure is critical; normal limits are unchanged.

Required before enabling:
- Done in the synchronous path: track DRAW_SENT_FENCE under QUEUE_ORDER, use it for drawing-queue fetches, and keep fetch/late-flight signals ordered with their command groups. The asynchronous publication path still needs implementation and dedicated ordering tests.
- Keep CPU upload bytes owned per handoff, including fallback allocation failures. Do not read later CPU shadow bytes in the sender.
- Resolve drawing-queue fetch fallback while preserving cross-queue hazard protection. No concurrent overlapping reads/writes.
- Serialize all drawing-queue calls, including internal sync, present, fetch fallback, upload queue waits, stamps and signalling.
- Ensure per-flight compare results are attached before signal, queue saturation is bounded, and sender failure wakes waiters.
- Validate Windows release and diagnostics build, ordering tests, and same-route A/B with 16 GiB RAM.

## Verification

Source review only at time of writing. Run existing Windows CI, then same save/route with warm cache and FG off, baseline and individual cases. Use native median and p95/p99, physical RAM, shared GPU memory, readback/copy errors, and screenshots. Test FG separately. Do not merge experimental settings or delete caches before results.


## December 5 follow-up (native Windows port)

These changes are staged on this branch, not validated on the target GPU.
No shader cache reset or game-directory change is required by these switches.

| Experiment | Switch | Scope |
|---|---|---|
| Tight texture alignment | VICTORY_POOL_TIGHT=1 | Native D3D12 feature tier check, ordinary allocation fallback |
| Keep shown texture | VICTORY_KEEP_SHOWN_PRESSURE=1 | Keep compatible prior views under VRAM pressure; existing VICTORY_KEEP_SHOWN eligibility still applies |
| FSR exposure | VICTORY_FSR_AUTO_EXPOSURE=0; VICTORY_FSR_PRE_EXPOSURE=0.25 | Temporal upscaler only; compare separately with FG disabled |
| Small send buffers | VICTORY_SEND_SMALL=1 | 64 KiB minimum and 10 s idle eviction of retired buffers |
| Cross-queue joining | VICTORY_CROSS_QUEUE_JOIN=1 | Requires joining enabled (VICTORY_JOIN_PARTS, VICTORY_JOIN_LISTS) and existing ahead-of-writes prerequisites; preserves present boundary |
| Narrow copy barriers | VICTORY_NARROW_COPY_BARRIERS=1 | Only known copy-to-copy dependencies; full barrier fallback and existing resource transitions |
| Audio DSP | VICTORY_DSP_CONVOLVE=1 | Mono convolution, shared FFT, immutable IR cache capped at 16 MiB / 64 entries |
| Ordered sender | VICTORY_SUBMIT_SPLIT=1 | Relay exact + owned uploads; one outstanding final command group, waits for CPU receipt before publishing flight |
| Native frame generation | VICTORY_FIDELITYFX_FRAMEGEN=4 | Existing native ML provider pair if available; otherwise analytical 3.x, clean proxy refusal fallback |

Sources: XMEM PRs #459, #503, #442, #458, #376; rdna2-3 commits 5b2585a and 11575d5; Foxhound ee524485. Source licenses remain GPL-3.0-or-later. These are adapted ports, not direct merges.

Still outstanding: the upstream narrow pre/post-copy barriers depend on command-stage tracking not present here. The full SUBMIT_SPLIT producer/sender overlap across submissions remains unimplemented; only the final command-group dispatch overlaps CPU metadata preparation, with no unsent flight publication. The XMEM direct frame-generation presentation path (no proxy) and Linux-specific RADV/VKD3D/Proton changes are not ported. The native provider fallback does not imply ML support on RX 7700 XT.

Verification deferred until code staging completes: build and test release/diagnostics on Windows, then baseline and one-switch-at-a-time same-route benchmarks at 1080p, FG off for native FPS, separate FG and visual comparison, record RAM/VRAM and DRED/device-loss logs. All commits in this follow-up are uncompiled at the time of writing.


## December 5: submission, present, barriers and watch follow-up

All switches remain opt-in. Native Windows code is staged, not built or tested.

- SUBMIT_SPLIT (54df61c, 2333a96): detached title lists publish the complete flight and keep all resource ownership; the bounded sender queues the final group and signals the actual fence. The next producer may prepare until the first queue upload, then drains the prior CPU receipt. Requires relay stage 2, owned sends, RELAY_COPY=1 and an actual native copy queue. Presenter/synchronous paths drain before queueing. The earlier statement that no flight is published before CPU acknowledgment applies only to presenter-owned/non-detached paths now.
- ASK_FIRST (428a8d4, 7f8df60, 9d2f8f): bounded persistent worker begins the write-watch query before card-step planning; the producer completes missing coverage using indexed ranges and reissues the whole query if the relay landing sequence changes or a landing is active. Synchronous sweep mode is excluded.
- OFF_LINE (89b7cf1, 522caa7, dbfb574, 153847a): owned descriptor batches move to the final-group sender after the heap sync, before make_waiting and queue submission. Previous pending slot writes are drained before the next producer can change descriptors.
- PRESENT_ASIDE (d1bd158): one native Present job, source planes retained, actual HRESULT, FG completion and frame meter handled on its worker. Requires the sender and late-free present slot; capture/probe and synchronous paths stay synchronous. Drawing-queue submission/fetch waits at the handoff boundary.
- NARROW_COPY_BARRIERS (a7c4350): opt-in pre/copy-to-copy/post global buffer access scopes with OPTIONS12 check, legacy resource transitions retained. Outer execution scope remains ALL and shader-owned/ambiguous sources keep the full barrier; native per-stage dirty tracking is not yet ported.
- LOCK_FREE_WATCH (0e520c7, 1dc2a8d): copied-page conservative minimum plus writer epoch permits the clean fast path to skip shadow locks and, when the journal mirror covers every page, the journal lock. Unfilled/partial pages, epoch changes, pending writes, collisions and missing entries fall back. Mirror remains incompatible with shared PORT_JOURNAL/A-B mode; the write and fault paths are not wholly lock-free.

Reference provenance: Foxhound ee524485, 617f3e5, a46a66e, 1902202; XMEM 5b2585a. Adapted to this fork's existing Windows relay, descriptor batch and shadow APIs.

Remaining relative to the complete upstream split: card_take/card_record recording and heap synchronization still execute on the producer; only the final dispatch is pipelined. Full per-list dirty-stage tracking and completely lock-free journal mutation/guard handling are not implemented. Present worker and pending-flight publication require native debug-layer validation, including copy-queue fallback, failure, resize and FG paths. No FPS improvement is asserted.


## December 5: retirement, OFF_LINE heap wait and allocator follow-up

- 2fca380: per-thread resource batches flush into the fence-ordered retirement shards on worker exit; overtaking producers no longer leave eligible entries behind a newer fence at the head. Existing retirement lag remains unchanged.
- fe55777: OFF_LINE transfers the already-requested heap-sync receipt to the sender; it waits before descriptor slots and make_waiting. The next producer drains that receipt before descriptor preparation. Card upload/compare recording is still producer-side.
- 2581e50 / a44eebd / 6183295: `VICTORY_RANGE_SENTINEL_FIX=1` opts into the XMEM a8df01c sentinel correction, gated by the original instruction bytes. In-memory only. The upstream recursive-lock trampoline is not ported; its exact-build and unwind behavior needs separate work.
- 22a60f6 / 4a4c5b3: `VICTORY_KEEP_HOST_BUFFERS=1` adapts XMEM 0e8e798 to this fork's reset-count allocator policy, preserving bounded idle lists only at low host pressure and below 85% local / 75% shared GPU budget. Existing emergency and pool caps remain. These thresholds are conservative choices for 16 GiB host RAM, not benchmark-derived.

No shader archives, compiler cache formats or pipeline caches changed. Native builds and runtime tests are deferred at the user's request. The remaining upstream card recording split, full dirty-stage tracking, lock-free journal mutation, allocator locking/unwind, BVH/lighting and direct FG work are not complete.


## December 5: unwind, native AMD scheduling, direct FG follow-up

- Unwind: descriptor sync, sweep and retirement workers fail closed rather than silently acknowledging partially completed work. XMEM 8fbfc43 missing capture code and 3be78bb overflowing relocation RVA corrections are ported. Guest range-allocator locking trampoline/unwind metadata remain separate.
- AMD scheduling: `VICTORY_AMD_DRAW_HIGH=1` selects HIGH for the AMD drawing queue; `VICTORY_AMD_COPY_NORMAL=1` selects NORMAL for the AMD relay copy queue. A refused HIGH copy queue retries NORMAL before drawing-queue fallback. No system-wide HAGS, TDR, RADV or VKD3D changes. These are native adaptations, not a demonstrated speedup. XMEM unified-memory migration scheduler has no corresponding src/um/residency.rs in this fork.
- Direct FG: `VICTORY_FIDELITYFX_FRAMEGEN_DIRECT=1` plus the existing FG provider enablement requests the ordinary native DXGI swap chain instead of the proxy. Standalone generator config with NO_SWAPCHAIN_CONTEXT_NOTIFY, owned typed RGBA8 scene and UAV output, Prepare/Dispatch ABI, reset history, original UI-plane composition, actual generated Present counts separate from native FPS. Compatible single-sample RGBA8 UNORM/TYPELESS title planes only; unsupported format, diagnostic capture or SDK refusal use real frames. The first/reset frame is not counted as generated. The existing provider-pair discovery and ML camera requirements remain.
- Direct path is deliberately synchronous for this first Windows integration. It presents generated then real, rather than the upstream adaptive mid-next-frame scheduler. The deferred real-frame queue, pacing feedback, independent direct-only provider discovery and native validation are still outstanding. The default proxy path remains available when direct is off. Do not compare direct displayed FPS with native rendered FPS.
- Foxhound commit search returned HTTP 422 in this session. No bypass or alternative mirror attempted. No shader/cache change, no build or benchmark executed.


## December 5: BVH, lighting, compare sender, barrier and allocator follow-up

- CI on 11752f8: Windows default/diagnostic compilation failed at the new direct FG tracing macro (E0277; the identifier display collided with tracing's helper). 22073f4 and c5f32d7 correct the macro binding and redundant unsafe. A fresh PR CI run is required.
- BVH (df476a6, 57a8325, 501d835): port the ascending write-note cursor and append-only by-address refresh prefix from XMEM 8e77827 and 085634f. Preserve refresh order and invalidate the prefix on title writes/list reset. XMEM's separate memory/card.rs arena implementation is absent in this fork, so its UAV arena batch is not a direct port. No shader translator or cache-key changes.
- Lighting (613c4f5, cd53c27): opt-in `VICTORY_AMBIENT_ALPHA=1` caps the R11G11B10 particle/transparent light volume using the existing air pass; the existing ambient estimate must be enabled and its resource format/dimension checks must pass. Source: XMEM e5a0032. The default remains unchanged; this does not fix every shadow or reflection.
- SUBMIT_SPLIT (a2c1fdf): immutable card-compare recording jobs now reserve their prelude and result offsets on the producer and record on the ordered sender before executing the group. Resource references and reservations follow the flight. Upload/hash prelude recording and submission remain synchronous: they can still use staging on allocation failure, upq or drawing-queue fetch fallback. Full upstream upload-recording split is not claimed.
- Barriers (4fb6bb5): only whole ordinary resource transitions can be coalesced across calls; flush before UAV, aliasing or split barriers. The existing narrow copy scopes stay experimental. A complete per-list shader/copy dirty-stage tracker is still outstanding; this fork has no upstream waits.rs, and raw D3D12 list access prevents assuming complete stage coverage.
- Watch (0e4c40c): stable even mirror epoch plus published standing-asking flag permits idle explicit writes to skip the journal lock. A panic during journal update disables the mirror permanently for that process. Active note mutation and fault/guard paths retain their locks; no claim of wholly lock-free journal.
- Allocator (c777fc8, bcdbb32): evaluate critical memory pressure while holding the spare-pool lock so concurrent trim/return do not use a stale budget; limit retired prelude and list-upload admission using current pressure and release rejected preludes outside the lock. Guest range-allocator recursive-lock trampoline and its x64 unwind metadata have not been ported.
- All changes still require CI and native RX 7700 XT validation. No pipeline/shader cache reset, no game files changed. Do not enable every experimental switch together before a native baseline.

## December 5: readback workspace and submission instrumentation

- 1fe57fb / bd2993e / fdb7b41: reuse one initialized CPU tiling workspace per sequential texture-readback batch, refreshing the full title snapshot before each tile. Release workspace at batch end. Preserve mapping and ticket guards, landing order, GPU resource lifetime and failure behavior (CPU allocation refusal now warns and skips the affected readback). Supply explicit D3D12 CPU read range and empty CPU write range on unmap. Added workspace resize/reuse/overflow regression test.
- a90b415: cache process-level opt-in switches for the ordered sender, deferred heap path and Present worker. Log first accepted final-group, deferred descriptor/heap, compare-recording and Present jobs, first early-query reuse path and first sender budget fallback. These are first-occurrence markers, not per-frame utilization counters or GPU completion proof.
- Based on the native and submission benchmark observations, prioritize physical/VRAM pressure, heap preparation and readback before further speculative concurrency. No claimed FPS gain. No cache format, shader translator, game directory or default experimental switch changes. Windows CI and native validation of these new commits remain pending.

## December 6: memory, watch, BVH and direct FG batch

- ca809b5 / ab3443c: Direct FG enumerates standalone generators without requiring a swapchain provider; proxy mode still requires a matching pair. ML context or texture creation refusal before recording may retry analytical FG3. No asynchronous pacing or generated FPS claim.
- 2b80784 / 101bfd1: adapt XMEM #563 (8c4e663) target-reserve settling to the local configurable reserve and retained 256 MiB growth cushion, using draw activity and target size stability. Opt-in via existing VICTORY_RESERVE_RELEASE=1. Restore the reserve after sustained low draw activity or target growth; preserve it across short interruptions. Draw threshold is a heuristic, not a measured classification for every title.
- 0efaf41: opt-in VICTORY_UPLOAD_PRESSURE_CAP=1 reduces only idle list-upload storage to 32/16/0 MiB under cached physical or local budget pressure. Existing commit floor still applies. Recheck trim budget under lock; do not alter live resources or visible textures. Pitched CPU readbacks now use checked read extents, contiguous copies when pitches match and explicit empty CPU write ranges.
- a2a98d6: ASK_FIRST checks the standing journal coverage index in place rather than cloning both vectors. No kernel query or Asking lock while holding journal read guard. Log worker acceptance/fallback. Active journal writes and fault paths are still locked.
- 83a9d6b: cache immutable BVH-stage classification per shader container; preserve the existing all-or-none BVH gate. No arena batching or lighting correctness claim.
- Added pure regression checks for provider selection, target reserve growth/exit, idle upload cap and pitched readback extent. Last green CI before this batch: 7a5959a, run 47544144349. New batch requires CI and native validation. No game files, shader-cache format or default experimental switches changed.
- Full upload/hash recording handoff, per-list dirty-stage tracking, active lock-free journal, guest allocator recursive lock/unwind, BVH arena batching, lighting correctness, serialized graphics/compute creation and direct FG pacing remain open. Do not replace missing pipeline implementations with false success. Foxhound access returned 404, ScarlettPort access returned 451, AMD reference listing failed; no alternative access attempted.

## December 6: descriptor and submission CPU preparation follow-up

- 6779de9: partition descriptor-slot writes once rather than scanning all operations on every worker. Retain original order within each slot partition and include partition capacity in handoff accounting. Synchronous and deferred paths share the implementation. Empty batches avoid descriptor work; test covers repeated slot ordering.
- a8f76ab: index declared, dirty and whole card-copy membership while preserving the original traversal and owning references. Deduplicate upload transitions by resource identity. Check compare result word-offset arithmetic before assigning result ranges; added overflow/boundary test.
- dd45261: index copy-level resource membership while retaining first-occurrence order and every original D3D12 state transition and UAV barrier. This is CPU-side preparation optimization, not full dirty-stage barrier tracking.
- 9096c4d: adapt the no-lane-parking fast exit of XMEM #547 to avoid allocating spill recovery tables when no candidate instruction exists. Does not modify shader cache format or instruction rewriting for shaders with lane parking.
- Previous CI (485cf4d, run 47575679014) passed default, diagnostics, Clippy and final gate. This follow-up requires CI; no native benchmark run. Full upload prelude handoff, per-stage barrier tracking, allocator unwind, active lock-free journal, serialized pipeline creation, BVH batching and direct FG pacing still open.

## December 6: P1 one-shot LUT and submission follow-up

- P0 fast CI #249 passed. Adapt LARP c048b3a #335 to the native pipeline worker. Known decoration, BRDF, area-light and hair LUT pixel hashes and head blend compute are classified separately from special texture-bake behavior. Known graphics bakes use the screen priority queue, with a bounded exclusive screen wait rather than a depleted shared budget; critical compute uses its full configured timeout. Preserve the existing zero timeout opt-out. Log first pending timeout. Unknown graphics passes missed once receive a separate shared retry budget (VICTORY_PIPELINE_RETRY_WAIT_MS, 500 ms default, 0 disables, 2000 ms cap). Unlike upstream indefinite waiting, timeout remains possible to avoid watchdog hangs; an already lost once-only draw cannot be replayed by this change. No shader cache change.
- Avoid allocation of shifted list-part indices when card_steps did not insert an extra list. No change to ordering or ownership. Full card upload recording handoff and producer heap synchronization are still open; drawing queue fallback remains a blocker. No claim of complete SUBMIT_SPLIT/OFF_LINE or L07-L09 implementation.
- Added focused classification and wait-budget regression; Windows CI and native visual benchmark pending.

- Deferred descriptor texture flip/retry ownership is now heap-local (Weak callback mailbox), removing global pointer-based dispatch and preventing stale heap generation reuse across asynchronous upload and OFF_LINE submission. This is a descriptor lifetime prerequisite, not a complete producer/sender split. No GPU test or shader cache changes.

### December 7: ordered sender / OFF_LINE follow-up

- OFF_LINE card-step batches capture a title heap generation once per unique heap during producer planning (before accepting the plan), and validate address plus generation on sender lookup under SHADER_HEAPS. Missing heap during planning falls back to the normal path; a destroyed/recreated heap does not receive the old batch. This guards the planning-to-sender interval, not a general guest descriptor lifetime redesign.
- Compare recording reuses identical consecutive root SRV/UAV bindings. Card range preparation merges owned ranges in place without cloning/scratch allocation. Focused range-union test added; slot partition test updated for generation metadata. No change to dispatch ordering, fence ownership, or dirty range semantics.
- Full upload/hash handoff remains blocked by the QUEUE_ORDER and fetch fallback dependency; this patch does not move queue execution, remove barriers or claim full SUBMIT_SPLIT/OFF_LINE parity. No runtime benchmark or shader cache change.

### December 7: buffer barrier / write-watch follow-up

- JOIN_BARRIERS tracks held resource identities in a reusable hash set instead of repeatedly scanning the entire held array. Flush on conflicts or at a 256-entry cross-call limit; never split an incoming array, remove a transition, or reorder UAV, aliasing or split barriers. Regression tests cover conflict, independence, and capacity. Full native dirty-stage tracking remains open.
- PORT_JOURNAL idle checks can now use the existing stable even epoch and standing-asking flag. Only exclusive journal transactions change that flag; shared note writes still use the existing sharded locks and never enable the page mirror. Enabled for PORT_JOURNAL outside A/B mode; VICTORY_JOURNAL_IDLE_ATOMIC=0 restores the shared-lock idle check. Active/uncertain states and panic-disabled epochs use the existing locked path. The fast CI exercises the idle predicate, not concurrent runtime stress. No claim of lock-free active journal mutation or fault handling.
- No shader cache or runtime profile changes. Native GPU/debug-layer and memory stress benchmarks remain outstanding.

### December 7: BVH pipeline prefix, ambient dispatch and scratch admission

- BVH all-or-none validation reuses the previously successful append-only pipeline prefix. Pending::made is immutable OnceLock state. A new stage still must pass before the builder can run, and failed groups and rest windows retain their existing behavior. No arena batching, shader output, or builder activation change.
- Ambient stand-in skips disabled/invalid roles before creating its seven PSOs and buffers; validates nonzero dispatch dimensions against D3D12 group limits and requires depth for Resolve. The bounded diagnostic log uses an atomic counter instead of a mutex. No change to valid dispatch order, shaders, or lighting algorithm.
- Scratch returns respect critical commit pressure (zero admission even with an explicit cache budget); existing live allocations are unchanged. Checked byte accounting refuses overflow. Added focused dimension and accounting tests. The exact-build guest allocator recursive-lock trampoline and its unwind registration remain unported; no unsafe binary patch introduced. Native runtime verification still outstanding.

### December 7: LARP guard refresh and native scheduling/FG follow-up

- Reviewed LARP 56e8ad0 (#1587) and 419f724 (#1576); XMEM HEAD remains 8c4e663. Native guard state already uses bitmaps and indexed ahead coverage. Adapt the clean-range check to bitmap-word coverage rather than enumerating every set bit. Preserve BESIDE checks and existing guard locks. LARP's guest slotfree detour is not present here; do not import its forced early reuse policy.
- Native queue scheduling queries HIGH support by queue type before attempting it; explicit unsupported uses NORMAL, unknown query retains existing create-and-retry fallback. Existing AMD priority flags remain opt-in. No OS scheduler changes or measured GPU gain.
- Direct FG checks signed SDK rectangle bounds and invalidates history on SDK failure. Ordinary-frame fallback and synchronous GPU lifetime remain unchanged; no new async/present pacing or ML support claim. Regression tests for bitmap bounds and invalid dimensions; no shader cache change. L08/L09 replacement ABI still unverified.

### Compare lock lifetime and upload hash preparation

- Reserve compare prelude, resource references, result offsets and flight ownership under CARD_WORK as before; release CARD_WORK before recording the synchronous compare. Ordered sender keeps the same owned recording and execution order. Other completed flights can return their preludes without waiting for this recording's D3D12 calls. No early result reuse or queue-order change.
- Reuse the hash-run scratch vector across all dirty copies, evaluate joining once per prelude, and skip per-copy root binding if no hash dispatch exists. Preserve the existing join flag and piece union, with focused regression for ordered/nonjoined, joined, whole and empty cases.
- Upload/hash recording and queue execution remain producer-side because of upq and fetch fallback ordering. No claim of full SUBMIT_SPLIT or OFF_LINE parity; no shader cache changes or native benchmark.
