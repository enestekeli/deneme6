# AMD 4.6.1 reference port — December 9, 2026

Target: Windows/MSVC, RX 7700 XT (12 GiB), 16 GiB host RAM. Keep the existing Victory runtime; do not replace unrelated subsystems with LARP.

## Status and scope

| Phase | Status | Reference |
|---|---|---|
| AMD01 | Experimental native C SEH around live compute/graphics/stream PSO creation, opt-in with `VICTORY_COMPILER_GUARD=1`; synthetic test, Windows build and real-driver validation pending. Does not recover from device removal or guarantee the driver is still healthy after an exception. | iceboerg00/larp-amd fdfe2bd |
| AMD02 | Atomic checked-byte admission for optional alias replacement creation. Reservation is scoped with RAII; first-use and required allocations are unchanged. This is not a full allocator-wide placement budget and does not correct delayed DXGI accounting. | b53f699 |
| AMD03 | Architecture review: reference race is sparse geometry buffer mapping vs copy-queue writes. Victory's tiles module maps reserved textures on the drawing queue, while upq uploads to bounce buffers; do not insert a global wait without tracing actual shared resources. Cross-queue validation remains open. | be97eb5 |
| AMD04 | Existing LanePhi/Fetched/Lanes lowering produces non-uniform handles, with existing joined-waterfall regression added to focused CI. Reference split_join is not present; scalar_splits also preserves unrelated scalar ISA semantics, so globally disabling it is not equivalent. Exact failing shader reproduction and AMD-specific port remain open. | 9c7e942 |
| AMD05 | Retain the exact texture generation for texture copies/readbacks; bracket same-allocation different-subresource copies with a temporary destination subresource transition and restore to the tracked whole-resource state. Existing legacy state tracker is not a complete enhanced-barrier port. Native GPU tests pending. | 3db0348 |
| AMD06 | No matching no-live-quads lowering exists in Victory. Reference shader IDs must be mapped to local shader containers and verified before changing discard/helper semantics; no blind hash or cache import. Open. | a36fdaf |

## Validation

- Focused CI: native synthetic SEH, joined per-lane descriptor lowering, mip/array/plane mapping, residency tests (including concurrent reservation).
- Native Windows RX 7700 XT: compare device loss, debug-layer state errors, pipeline failures, world traversal and p95/p99 frame times. Keep guard off for the initial baseline; test on separately.
- No shader translation source changes. The optional source-fingerprint cache mode may change because Cargo.lock participates in the fingerprint; default version-based cache key is unchanged by these changes. Do not delete caches by default.
- No FPS improvement claimed and no full P0 closure claimed.
