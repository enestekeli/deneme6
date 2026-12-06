# XMEM and LARP reference roadmap — 2026-12-06

Target: Ryzen 5 5600, RX 7700 XT 12 GiB, 16 GiB RAM, native Windows D3D12. Preserve default experimental gates and avoid importing game assets. All entries require comparison with existing local implementation; a planned port is not a completed port. No native performance gain is claimed.

Primary references:
- https://github.com/lobomfz/VIctory-xmem (observed HEAD 8c4e663)
- https://github.com/gamingwithhomie/larp (observed HEAD deb2a0d)

| ID | Source | Work | State |
|---|---|---|---|
| X01 | XMEM #507 | AES-NI texture digest and zero check; scalar fallback | staged: 930b8e3, 0fcd503, 58c3748, d528ab5 (AES-NI/scalar; no AVX-512 port) |
| X02 | XMEM #355 | incremental sweep and texture creation lock reduction | staged native adaptation: ce78e31, 9c0c67f, 6c234a3 |
| X03 | XMEM #512 | background landing with bounded backlog | staged: c2f2e58 |
| X04 | XMEM #513 | guard lock contention, bounded claims | native adaptation: 470c71d, 4b5af5d, a7c976a, 3962bbf; upstream lazy backend absent |
| X05 | XMEM #550 | alias texture ownership and descriptor refresh | staged native alternative: 67aa5b4, b008666, d78322a, a54e4e8, 08614fc, 9cb095a; quiescent migration e965737, pinned barriers 3cda64f/51d45e8; live replacement not implemented |
| X06 | XMEM #557 | neutral color fallback, not integer/depth views | staged native adaptation: 7718c25, fbb29b1; CI/native validation pending |
| X07 | XMEM #511 | stack barrier arrays | native: existing stack barriers; aa7b8ce stack target handles with overflow |
| X08 | XMEM #511 | batched list counters | staged: 0cb49c9, fb0a362; native wait tracking retained |
| X09 | XMEM #505 | descriptor TLS; local TLS cache already exists | native TLS already skips duplicate writes; e7d85cb/c1ae730 gate diagnostic counters |
| X10 | XMEM #509 | record touch and batched stats | native heap sync batching e7d85cb; upstream canonical records backend absent |
| X11 | XMEM #547 | IR allocation optimization | staged: 9096c4d, d58b7a5, 406b672; IR tests pending |
| X12 | XMEM #508 | Opus PCM reuse | staged: 3ea960c |
| X13 | XMEM #457 | DSP speaker filter shape | native opt-in speaker response fallback f91b4b2/0bb7c22; existing convolver retained |
| X14 | XMEM #554 | repeatable benchmark routes | evaluate for final testing only |
| L01 | LARP #218 | BC7 32-word dictionary reading | staged: f488ceb |
| L02 | LARP #185 | fast heap table cache, invalidation | staged native cache dce1d7c |
| L03 | LARP #185 | striped descriptor mirror locks | existing striped locks and bitsets; staged bounded metadata shadow 7c4fcdf/1f52dc6 |
| L04 | LARP #185 | copy queue batching, overlap ordering | native adjacent upload coalescing 4a89e70; separate source-queue fusion not ported |
| L05 | LARP #185 | command list reuse, recycle batching | native bounded recycle batching ff57c53; existing single reset path retained |
| L06 | LARP #185 | speculative release and bounded COM reaper | native speculative helper and bounded retirement extraction 6b2bd2e/2e0a340; not upstream byte-capped reaper |
| L07 | LARP #183 | lighting binding fixes | open: native translator path differs; no portable replacement selector |
| L08 | LARP #183 | water shader fixes | open: reference water interface uses replacement system absent here |
| L09 | LARP #183 | facial animation fixes | open: replacement shader requires verified native ABI/bindings |
| L10 | LARP #183 | wave64 FP16 lowering | existing native partial Wave64 FP16 sum in emit/lower.rs; runtime validation pending |
| L11 | LARP #183 | bounded pipeline cache writes | native staged shared container and bounded write requests 6bc1b2b/69a2996/3f34e3a/c91c9f6 |
| L12 | LARP #186 | generated frame pacing | staged direct AMD FG pacing 3122471/2245544/5915407; SDK proxy unchanged |
| L13 | LARP #3 | pipeline wait budget | existing shared per-frame worker wait; optional per-wait slice aef8dd1 |
| L14 | LARP | AMD compiler correctness | staged conservative forward join edge pass 6e3be34/01cbaa9/154ea7c/f6befba; loop-exit fold not ported |
| L15 | LARP | DirectStorage tuning | native staging accounting 69d8735; upstream destination index not ported |
| L16 | LARP #211 | audio lock leak | exact-build mixer unlock d6105a8/965d693/2441190; output-mode hook not ported |

Order: CI recovery; CPU preparation; memory and retirement; rendering correctness (BC7 already staged as an isolated early fix); submission and barriers; shader and FG; stability; native benchmark. Existing SUBMIT_SPLIT, OFF_LINE, BVH, lock-free journal, allocator/unwind, and direct FG pacing remain open where noted in RDNA3-REFERENCE-PORT-DEC04.md.

CI recovery: f82e890 and 49c54b6 extract pure range arithmetic/test helpers from host.rs, preserving the policy limit. 3d96905 checks individual descriptor entries rather than global table size in parallel tests. No tests disabled. BC7 legacy A/B switch VICTORY_BCPACK_OLD_BC7=1; default corrected. The local DirectStorage implementation has no LARP dstorage/store.rs; persistent decoded-byte cache behavior must be checked before assuming cache compatibility. Do not delete shader caches. Opus scratch is connection-owned, limited by existing decoder frame/channel bounds.

Last checked failure: e4b717d run 47576230189. New CI and Windows runtime validation pending. Only source files changed; no imported game data, no local benchmarks. No Linux-only residency backend or NVIDIA-specific features ported blindly.

## XMEM P0 first implementation batch

- VICTORY_TEXTURE_AESNI=1: runtime AES feature check with scalar fallback; in-memory digest only. Persistent texstore keys explicitly use the original scalar algorithm. No AVX-512 requirement. Fused zero scan not ported: this fork's texture flow differs. Added boundary/changed-byte test.
- VICTORY_WATCH_CHUNKED_PROTECT=1: release direct protection claims after each 32-block run; alias coverage stays within each run. Shared hole lookup already present. Upstream lazy-page materialization path differs; active journal locking remains.
- VICTORY_LAND_ASIDE=1: existing late helper recycles fence-completed lists; synchronous fallback when shared memory is tight, helper not ready, or backlog exceeds 8 groups/128 detached lists. These are admission thresholds, not an absolute cap on all in-flight GPU allocations.
- VICTORY_SWEEP_SLICED=1: on existing background sweep worker, rotate four idle scans at 250 ms wake intervals; full pressure maintenance remains once per second, with full scans under pressure. Synchronous path unchanged. Existing local texture scan already bounded under pressure. Upstream texture creation outside table lock not ported.
- VICTORY_ALIAS_PRIVATE=1: already-known placed aliases use private full-mip non-pooled allocation and are excluded from CPU-reconstructible idle eviction. View-first alias replacement and descriptor refresh still open. Do not mark #550 complete.

All five switches opt-in. CI on 5e672f4 was cancelled by subsequent commits after Clippy passed; final batch CI and native testing pending. No game asset imports, shader cache changes or local gameplay tests.

## XMEM P0 follow-up

- d528ab5: fused zero detection with the selected AES-NI/scalar digest for partial mappings; preserve the old rule that blank partial reads do not replace the last uploaded hash. Ordinary digest and persistent texstore scalar key remain unchanged. Tests check every tail length through 129 bytes and a changed final byte for both algorithms.
- 9c0c67f / 6c234a3: move placed-resource construction outside the lookup shard write lock, serialize creation per shard, double-check the existing entry, publish only after initialization. Added concurrent identity test. The local bounded texture sweep and worker rotation are retained rather than importing the different upstream sweep planner.
- 4b5af5d: collect newly mapped hole candidates outside the exclusive GUARDS lock and revalidate in batches of 32. Shared initial lookup and chunked protection already present. Upstream lazy materialization outside GUARDS requires a backend not present here; no claim of a fully lock-free journal.
- cd44859 / 3aab574: the existing private-alias opt-in also bypasses CPU hash equality and ahead uploads for recognized bindless aliases, routing through readable() and the existing GPU alias-copy path. Full view-first resource replacement with canonical and placed descriptor rebuilding remains open: this fork has no upstream records.rs implementation, and changing a referenced allocation without coordinating recording/submission and descriptor lifetime is not safe. Do not mark #550 complete.
- Last confirmed green CI: 6c571ee, run 47578304413, all four checks passed. New follow-up requires CI and native validation. No shader cache or game files changed. No FPS claims.

## XMEM P0 alias lifetime follow-up

- 67aa5b4: for opt-in private aliases, keep referenced allocations in place; the existing idle sweep may release an old CPU-filled allocation after its ordinary idle grace and both Arc/COM reference checks, and recreate a private full-mip texture on next use. Independently GPU-written allocations are excluded. New GPU source registration notifies the existing placed-slot remap queue.
- b008666: recognized GPU aliases bypass title-memory mapping and fingerprint shortcuts and are requeued each frame under the existing bindless pass budget. Do not fall back to CPU uploads for a refused GPU-authored alias.
- d78322a: keep Arc ownership during alias-copy recording, copy a validated held mip suffix for reduced single-layer 2D allocations without changing a live descriptor's target. Include source subresource offset in cached footprint identity. After a recreated texture's copy is submitted, queue existing fence-ordered mip refresh. Tests cover accepted suffix and mismatched shape/base/array cases.
- a54e4e8 / 08614fc: deduplicate deferred placed refreshes, revalidate the start under the slot lock, maintain twin descriptor bookkeeping, permit GPU alias delayed flips without CPU mapping, and retry null alias descriptors even when their record key has not changed.
- 9cb095a: a refused GPU alias copy stays due, rather than publishing its delayed descriptor as if the copy had succeeded.
- This is a native conservative alternative to upstream #550, not a byte-for-byte port. Live reduced allocations remain reduced until they become unreferenced; full forced active allocation migration across all recorded lists and all heaps is not implemented. Unsupported footprint shapes still refuse. Existing descriptor refresh machinery is used, rather than importing the absent upstream records backend. All changes specific to the new policy are opt-in via VICTORY_ALIAS_PRIVATE=1 (the generic deferred refresh validation and retained Arc ownership also improve the existing path). No native validation or FPS claim.
- Last green CI 6c571ee; 5f7d5e5 CI was cancelled by newer changes. Follow-up CI pending. No shader cache or game asset changes.

## X04/X05/X06 follow-up

- X04 (#513): the outstanding upstream `um::lazy::each_pending/materialize` path does not exist in this native fork. Existing shared hole scan, bounded claims and bounded exclusive revalidation are retained. Kernel I/O/remapping ordering is unchanged; no claim of a fully lock-free journal.
- X05 (#550): fbb29b1 also treats retained neutral resources as placeholders, not proof of a real alias allocation, when retrying known aliases. Forced migration of a live allocation remains unimplemented: the native recording/submission and descriptor lifetime protocol must be designed before that can be done safely. The existing opt-in conservative replacement is retained.
- X06 (#557): 7718c25/fbb29b1 classify depth resources and allow only known float/normalized colour 2D SRVs to use neutral grey, including the previous null descriptor path. Separate 1-slice and 256-slice array resources preserve dimensions; all array slices are initialized. Existing cutout alpha is preserved. Integer, depth, UAV, buffer, cube, 3D and unknown formats retain their null path. Array coverage capped at 256. Added format classification and device-backed assertions. No shader cache invalidation or game asset changes. CI/native validation pending; no measured FPS or visual improvement claimed.

## Native kernel I/O and alias migration follow-up

- X04: a7c976a/3962bbf extend the existing VICTORY_WATCH_CHUNKED_PROTECT=1 policy to native kernel destination preparation. Reserve the entire range under GUARDS, open/disarm/clear absent state in at most 32 direct blocks per lock acquisition, then keep the reservation until KernelWrite drops. Alias work may extend beyond the direct chunk. The default path retains its original single-lock preparation. A native mapped-view test exercises a three-block destination using single-block chunks. The reference lazy-materialization backend is absent; this is a native alternative, not a new lazy paging subsystem or a fully lock-free journal.
- X05: e965737 attempts a private full-mip replacement at the next use of a quiescent CPU-filled view-first alias, even without an idle sweep; requires ordinary idle grace, no independently GPU-written contents, one Arc and one COM reference, and no twin. Allocation failure keeps the old copy; success retires it using REPLACED. 3cda64f/51d45e8/39d7503 pin exact source/destination allocations in the recorded alias barriers. Forced migration while a recorded/in-flight list or live descriptor still names the old resource is not implemented; it requires a separate publication and recording-lifetime protocol. No claim of complete #550 parity.
- New CI and native D3D12 validation pending. Shader caches and game assets unchanged.

## X05 allocation generation and multi-heap follow-up

- CI #180 (bbebe8f) passed all four Windows checks before this batch.
- b83173f: fan out fence-ready placed-view refreshes to each registered heap; deduplicate per heap and retain until that heap's own pass. Dead weak heap registrations are removed. Added independent heap queue regression test.
- dec2fb4/864749f/c2b06de/4590dbe: record destination and last source allocation serials in each list's Deferred state. With VICTORY_ALIAS_PRIVATE=1, a replacement allocation or source change requires a fresh alias copy even when the title object key already appeared. Added generation switch/reset test.
- 0ea17c8/a96699f/e4e9132: retain matched title source under TARGETS_AT lock, without resurrecting a zero-ref boxed object, through recording; existing pinned host allocations preserve GPU lifetime.
- These changes address several migration prerequisites but do not implement forced migration while lists or live descriptors refer to the old allocation. Canonical/dynamic descriptor publication across recording and in-flight lists still needs a coordinated protocol. Existing conservative quiescent migration remains. New CI and native GPU validation pending; no shader cache or game asset changes.

## X07–X11 native follow-up

- X05 remains deferred: active staging is experimental and off by default (VICTORY_ALIAS_ACTIVE_MIGRATION=1 also requires VICTORY_ALIAS_PRIVATE=1). Live canonical descriptor migration is not complete. Fast CI #200 passed before this batch.
- X07: stack barrier storage already exists; use the same native Few fallback for contiguous render target handles and borrow non-contiguous slices. No truncation of overflow. Existing Windows VALUE_WAITS remains necessary for waits_by_list and is not removed.
- X08: scoped thread-local draw/dispatch counts per translated chunk, aggregate thin stats per scheduled run, preserve dropped indirect count and wait ordering. Nested batching and overflow ordering regression tests added (18e2d27).
- X09: local shape TLS already avoids rewriting on cache hits; inline record counters now diagnostics-only. Existing warning atomics remain.
- X10: batch native heap sync tabled counts and fallback check duration by job; no canonical records.rs backend in this fork, so reference touch/reclaim logic is not imported.
- X11: preserve original per-instruction build allocation lifetime; reuse effects scratch during spill scan only, skip empty phi work, use dense SSA copy/liveness with sparse fallback including NONE. Added dense/sparse regression test. No change to intended shader output; native parity and benchmark unverified.
- Fast CI now includes list, descriptor, shader IR, alias and policy tests (152325b). Full CI remains manual. No shader cache or assets touched. No FPS gain claimed.

## LARP P0 native batch (#185)

- L02: VICTORY_FAST_HEAP_TABLES=1 caches successful native stride table lookup per State/list/bound heaps, invalidated on set_heaps, replay and State reset. The reference's separate view-shifts table is not present in this native layout.
- L03: the native Made already has 16384 hashed lock stripes, atomic slot keys and bitmap buffer membership. VICTORY_MIRROR_SHADOW=1 skips redundant WC writes of the full packed stride/kind and resolved address, for at most 65536 canonical slots per heap (about 1 MiB). The initial GPU mapping and shadow are both zeroed. Texture/null/twin ownership semantics unchanged; the reference null-kind shortcut is not imported.
- L04: VICTORY_COPY_BATCH=1 coalesces immediately adjacent source and destination ranges in the existing native send recording; overlaps and gaps retain their original order. Native upq already batches a submission into its own bounce buffer and coalesces eligible aligned ranges. No direct port of LARP pieces/small/heapfeed queue fusion or enhanced overlap barriers into this different queue topology.
- L05: VICTORY_LIST_REUSE_BATCH=1 resets completed eligible lists outside the idle pool lock and returns up to eight at once, checking the live count and byte caps under lock. Rejected lists drop outside the lock. Existing landed-retirement mapping is consumed even when the pool is full. No second clear is introduced; current reset path retained.
- L06: VICTORY_RELEASE_SPECULATIVE=1 allows only the native late helper's speculative drain to hand off on contention; synchronous title fence and present paths retain their existing behavior. Native asynchronous bury already exists; completed retirements now extracted in batches of 256 outside shard locks. This bounds the extraction size, not retained VRAM/bytes, and is not the LARP 64 MiB release-only reaper. Queue lifetime architecture otherwise unchanged.
- All new experimental switches default off. No measured FPS claims, no game assets or shader cache changes. Fast CI includes the adjacent-send and retirement-shard regressions. Previous X07–X11 run #211: Clippy, alias, list/descriptor and policy passed; IR run cancelled by later commits, so full package green has not yet been established. Native Windows runtime validation pending.

## L07–L11 reference review and native cache follow-up

- CI #220 completed successfully (Clippy, all fast GPU and IR tests, policy and final check). Full workspace and diagnostics were intentionally skipped under the fast tier.
- LARP #183 visual changes require shader replacement selection, heap-specific replacement variants and interface declarations, none of which exist in this native fork. Do not import replacement shader source blindly: native layout has packed strides/kinds and title addresses, and uses translated shaders rather than that replacement path. L07–L09 remain open; no visual fix or native parity claimed. Reference water hashes 6871d6e4b3ac9a10 and 926c46bab3b86bd6; facial hash 0aa7934094794dbf are leads to compare with native translation logs, not verified matches on this runtime.
- L10: the reference partial-wave64 FP16 balanced sum already exists in native emit/lower.rs::half_sum, including active ballot and first active partner lane. No redundant lowering port; native correctness unverified.
- L11: share immutable shader containers across linked shader variants (Arc<[u8]>), preserve binary book format, cap append and unmapped library fallback disk writes to 1 MiB. Existing mapped library serialization unchanged. This caps individual write requests, not the complete serialized library or pending book memory; the upstream pending-shader queue redesign was not ported. Added append cap regression.
- VICTORY_SHADER_REFRESH_HASHES accepts exact 16-hex log hashes separated by spaces, commas or semicolons; refreshes matching entries from earlier translator builds on use only. Current-build entries remain hits. This does not alter shader code or cache format; existing global refresh option is unchanged. New focused CI covers pipeline/book/cache tests.
- User deferred local benchmarking while PC is busy. No local file, cache, or runtime changes. New CI pending.

## L12–L15 native follow-up

- CI #227 passed all fast checks before the batch. L12: LARP #186's DLSS queue/pacer does not exist in this AMD direct route. VICTORY_FG_PACE_MADE=1 anchors the real-frame wait to a successful generated Present after synchronous GPU completion. Only non-vsync direct presentation, finite 1–250 ms input frame intervals, target half interval and at most 8 ms requested sleep. This is conservative pacing, not asynchronous GPU fence pacing, and does not affect SDK proxy FG. No measured pacing/FPS improvement.
- L13: LARP #3's shared per-frame worker-only wait budget already exists, including separate compute/screen buckets and stale-frame accounting. VICTORY_PIPELINE_WAIT_SLICE_MS opt-in (1–500 ms) limits one ordinary graphics wait to leave budget for other recording threads. Never slices compute/screen waits. May drop more ordinary draws if enabled; baseline unchanged.
- L14: LARP #247/cool_fox empty-edge optimization adapted as VICTORY_JOIN_EDGES=1, only forward empty single-predecessor blocks without phis or duplicate target edges. Rewrites successor phis; retains existing back-edge/latch handling. Separate translation key only when enabled; old cache remains. Loop-limit exit folding not ported because it changes runaway-loop behavior and native lowering differs. No register reduction or visual claim before native measurement.
- L15: native raw virtual file reads already go directly to destination. Staging now reserves compressed file source, combined zlib/BCPack intermediate and potential scattered page destination buffer. Conservative over-reservation may reduce concurrency for contiguous physical pages; existing single oversized job exception, priority and completion order unchanged. LARP #27 destination range index and #339 file staging tests target different scheduler paths and are not fully ported.
- Added focused pacing, graphics wait, join edge and staging tests to CI. No local benchmark or cache purge. Fast CI pending.

## X13 / L16 audio follow-up

- X13: retain the native experimental mono convolution and its spectrum cache. VICTORY_DSP_SPEAKER_FILTER=1 enables a fallback only when no convolver was created: 98% early energy over the first three 2048-float partitions, exclude trailing footer, reject nonfinite, empty, unaligned or oversized responses, amplify by 5 and clamp. Unsupported room responses remain silent. The opt-in is off by default; no real guest audio was validated. Synthetic response and gain tests added.
- L16: LARP #211 exact original executable hash, branch RVA and two short validation signatures. Patch the mapped image before guest startup, only after both signatures and bounds match, restoring page protection and flushing instruction cache. VICTORY_AUDIO_MIX_UNLOCK=0 disables. Unknown builds are untouched; the no-output mode entry hook is not ported. This addresses a known mixer lock leak, not playback endpoint recovery, and may leave the game silent if its output fails. No guest executable or audio assets stored in repo. Test verifies identity, bounds, signatures and relative branch generation; runtime behavior unverified.
- Fast CI covers DSP and audio mixer regressions. Local PC remains untouched.

## L04/L06/L10/L11 bounded native follow-up

- L04: hoist the opt-in check out of each copy run, reject coalesced ranges whose end overflows; focused overflow regression. Separate upstream source-queue fusion and overlap stage tracking remain open.
- L06: reuse the bounded retirement extraction allocation across shards and batches while preserving fence eligibility and dropping outside the locks. The upstream byte-capped reaper is not implemented.
- L10: the native partial Wave64 FP16 algorithm already matches the reference lowering; add a focused regression of the ballot mask/subtree constants. This is not a GPU numerical correctness test.
- L11: pending book shader records now keep Arc container references and small headers instead of copying full shader bytes into the pending byte vector. Preserve the on-disk format, 1 MiB write requests, exact short-write retry cursors, and shader-before-recipe ordering. Add sharing and partial-write regressions. Total pending bytes are not capped; mapped pipeline library serialization remains unchanged.
- No local GPU benchmark, shader cache purge or FPS claim. CI pending.

## P0 joint local/shared memory pressure follow-up (Dec 6 local run)

- The supplied local log reached 10422/10562 MiB local and 6572/7485 MiB shared in separate heartbeats; shared loose shadow census peaked at 4727 MiB in the final minutes. High commit headroom did not prevent physical pressure. No exact executable commit was recorded.
- Residency: recognize concurrent >=95% local and >=80% shared usage; release fully empty pool blocks and shorten idle eviction only under this condition, maintaining existing in-flight ownership checks. No new speculative duplicate replacement above 90% projected local or 75% shared occupancy with residency enabled.
- Texture: avoid restoring stored full mips while pressure reduction is active, gate pressure mip promotion on projected whole new allocation, count reduction transitions rather than repeated requests. Eviction remains bounded and only for unreferenced CPU-filled textures.
- X05: gate new staged and quiescent alias allocations under pressure; release an unpublished candidate only after its submitted copy and all external Arc/COM/receipt references are gone. Active migration and private alias remain opt-in, live canonical descriptor publication not solved.
- Shadow: serialize exact-key allocation misses by stripe, recheck under shared map lock before driver allocation; deduplicate loose census. Under joint pressure reclaim eligible idle shared windows after 500 ms (plus existing 4-frame grace), and at most eight older local windows per sweep below 99% local occupancy. Pinned windows are not forcibly reclaimed; no change to mandatory buffer fallback.
- Fast CI runs memory-policy and alias regression filters. No local run or measured gain after the patch. No shader cache reset or asset changes. P0 runtime validation and full live-descriptor migration remain open.

## December 6: native L07 binding guard and L08/L09 evidence collection

- L07: auxiliary ambient/light-probe bindings now verify a real root table in the bound view heap, validate the native view kind, use checked slot arithmetic, and distinguish canonical from dynamic snapshot bounds. Reject incompatible texture dimensions, samples and array sizes before auxiliary passes. This hardens existing native lighting, not a replacement-shader port or proven visual correction.
- L08: the existing exact-program wave32 water tile-list rewrite (emit/water_tile_slots.rs) is already present, and is not the reference's two compute shader interfaces. L09: LARP PR #183's formula replacement addresses stale typed UAV reads specifically on RADV/VKD3D-Proton; its heap ABI is not verified for this native renderer. Do not import it without native evidence.
- Optional VICTORY_VISUAL_SHADER_AUDIT=<directory> exports the original container, translated DXIL and native resource/threads report for only the two water hashes and facial formula hash when translated. No extra compilation or full archive dump, no default behavior/cache change. Absence of a report does not establish absence of the shader; it may not have been reached. No user game assets committed.
- Focused bounds regression added. Actual visual correctness, L08 and L09 replacement compatibility, full SUBMIT_SPLIT/OFF_LINE and X05 live migration remain open. No local GPU test performed.

### X05 staged alias lifetime follow-up

- Fixed the three lighting alignment Clippy warnings from CI #252 without changing the checks.
- Invalidate a staged migration if a primary alias update is not mirrored to its candidate, including a failed copy. A historical successful receipt is not sufficient to publish that candidate. Invalid candidates remain accounted until recorded/in-flight ownership and receipt references have cleared; publication now also checks candidate COM and receipt ownership. Idle sweeps reclaim unpublished candidates independently of descriptor-pinned old copies. Active migration stays opt-in; this is not a general live bindless descriptor migration or proof of GPU correctness. Repeated successful mirrored updates remain intentional for changing source contents.

### Descriptor generation mailbox follow-up

Deferred texture flips, ahead retries and pending keys now belong to a private heap-generation mailbox, not a global list keyed by the address of HostHeap. Callbacks carry Weak references, so late completions cannot target a recreated heap or retain the old descriptor heap. Fence thresholds and record-key rechecks remain unchanged. Neutral SRVs no longer count as a resident texture in texture_slot_made_from. Added focused CPU regression for independent heap generations, out-of-order fence thresholds and late callbacks after drop. This is a prerequisite for X05 live migration, not a general migration of descriptor-pinned allocation generations; runtime GPU validation remains open.

### December 7: targeted visual binding evidence

- LARP #183 inspected again: the two water interfaces declare six static samplers; the facial formula replacement assumes its own table ABI and addresses a RADV/VKD3D typed-UAV stale-read issue. Neither is verified for native D3D12. No replacement or shader output change.
- Native ambient/probe snapshots are cleared at bind start and tagged with the translated stage identity; auxiliary passes refuse another stage's snapshot instead of reading potentially unrelated heap slots.
- VICTORY_VISUAL_SHADER_AUDIT now includes native user-data mapping, raw sampler words, root CBV/SRV/UAV indices and store flags in the existing three reports. The first recorded native dispatch of each target hash logs group dimensions, translated thread dimensions and flags. This is recording evidence, not proof of execution or visual correctness. Added exact-hash regression. No shader-cache rebuild required. L08/L09 remain pending until real native shader/dispatch evidence is available.

### X05 candidate retention and unwind accounting follow-up

Ordinary sweep previously discarded every reclaimable candidate, including a completed valid copy waiting for the old generation to become quiescent. Preserve that candidate and its visible generation for at most 10 seconds from creation, only outside bounded pressure sweeps and critical commit/residency pressure. Invalid, never-submitted and expired candidates receive no grace; the existing fence/Arc/COM reclamation checks remain mandatory. Reservation ownership now uses RAII so a failed or unwinding creation releases its four-candidate admission count. This is still quiescent publication, not live bindless descriptor migration. Focused grace and publication predicate tests added to fast CI. No shader cache or runtime benchmark change.

### X05 dynamic slot lifetime follow-up

Dynamic slot allocation receipts include the title heap generation and address; release validates both under SHADER_HEAPS read lock. A batch crossing two generations at a reused address remains separate. Per-list slab, root SRV/UAV and fresh-table cache keys include the heap generation. Dynamic range release uses saturating end arithmetic. This prevents stale dynamic slot reuse/release across heap lifetimes, preserving existing fence and command-list release timing. It does not version every bindless slot or implement general live descriptor migration. Added grouping regression to fast CI; native runtime validation remains open.
