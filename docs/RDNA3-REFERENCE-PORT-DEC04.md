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
