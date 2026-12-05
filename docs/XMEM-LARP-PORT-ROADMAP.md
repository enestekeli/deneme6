# XMEM and LARP reference roadmap — 2026-12-06

Target: Ryzen 5 5600, RX 7700 XT 12 GiB, 16 GiB RAM, native Windows D3D12. Preserve default experimental gates and avoid importing game assets. All entries require comparison with existing local implementation; a planned port is not a completed port. No native performance gain is claimed.

Primary references:
- https://github.com/lobomfz/VIctory-xmem (observed HEAD 8c4e663)
- https://github.com/gamingwithhomie/larp (observed HEAD deb2a0d)

| ID | Source | Work | State |
|---|---|---|---|
| X01 | XMEM #507 | AES-NI texture digest and zero check; scalar fallback | queued |
| X02 | XMEM #355 | incremental sweep and texture creation lock reduction | queued |
| X03 | XMEM #512 | background landing with bounded backlog | queued |
| X04 | XMEM #513 | guard lock contention, bounded claims | queued |
| X05 | XMEM #550 | alias texture ownership and descriptor refresh | queued |
| X06 | XMEM #557 | neutral color fallback, not integer/depth views | queued |
| X07 | XMEM #511 | stack barrier arrays | queued |
| X08 | XMEM #511 | batched list counters | queued |
| X09 | XMEM #505 | descriptor TLS; local TLS cache already exists | compare remaining |
| X10 | XMEM #509 | record touch and batched stats | queued |
| X11 | XMEM #547 | IR allocation optimization | partial: 9096c4d |
| X12 | XMEM #508 | Opus PCM reuse | staged: 3ea960c |
| X13 | XMEM #457 | DSP speaker filter shape | queued |
| X14 | XMEM #554 | repeatable benchmark routes | evaluate for final testing only |
| L01 | LARP #218 | BC7 32-word dictionary reading | staged: f488ceb |
| L02 | LARP #185 | fast heap table cache, invalidation | queued |
| L03 | LARP #185 | striped descriptor mirror locks | queued |
| L04 | LARP #185 | copy queue batching, overlap ordering | queued |
| L05 | LARP #185 | command list reuse, recycle batching | queued |
| L06 | LARP #185 | speculative release and bounded COM reaper | queued |
| L07 | LARP #183 | lighting binding fixes | evaluate: unmerged Linux evidence |
| L08 | LARP #183 | water shader fixes | evaluate |
| L09 | LARP #183 | facial animation fixes | evaluate |
| L10 | LARP #183 | wave64 FP16 lowering | evaluate |
| L11 | LARP #183 | bounded pipeline cache writes | queued |
| L12 | LARP #186 | generated frame pacing | queued |
| L13 | LARP #3 | pipeline wait budget | compare existing implementation |
| L14 | LARP | AMD compiler correctness | compare existing implementation |
| L15 | LARP | DirectStorage tuning | compare existing implementation |
| L16 | LARP #211 | audio lock leak | evaluate exact build and ABI |

Order: CI recovery; CPU preparation; memory and retirement; rendering correctness (BC7 already staged as an isolated early fix); submission and barriers; shader and FG; stability; native benchmark. Existing SUBMIT_SPLIT, OFF_LINE, BVH, lock-free journal, allocator/unwind, and direct FG pacing remain open where noted in RDNA3-REFERENCE-PORT-DEC04.md.

CI recovery: f82e890 and 49c54b6 extract pure range arithmetic/test helpers from host.rs, preserving the policy limit. 3d96905 checks individual descriptor entries rather than global table size in parallel tests. No tests disabled. BC7 legacy A/B switch VICTORY_BCPACK_OLD_BC7=1; default corrected. The local DirectStorage implementation has no LARP dstorage/store.rs; persistent decoded-byte cache behavior must be checked before assuming cache compatibility. Do not delete shader caches. Opus scratch is connection-owned, limited by existing decoder frame/channel bounds.

Last checked failure: e4b717d run 47576230189. New CI and Windows runtime validation pending. Only source files changed; no imported game data, no local benchmarks. No Linux-only residency backend or NVIDIA-specific features ported blindly.
