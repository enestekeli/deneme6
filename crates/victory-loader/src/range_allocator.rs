//! Opt-in range allocator sentinel fix, adapted from VIctory-xmem
//! a8df01cd62c872ea3e5abe2f88027a4ebb5d28e9 (GPL-3.0-or-later).
//! This is a version-specific in-memory correction, not a disk patch.
//! The separate slot-ensure locking trampoline is intentionally not here:
//! its unwind and recursive-lock assumptions need native verification.

use crate::resolution::Site;

const IS_FREE_NODE: Site = Site {
    at: 0xad_52db,
    what: "range allocator is_free_node sentinel check",
    bytes: &[0x66, 0x39, 0x0d, 0x4e, 0x9d, 0x5b, 0x08, 0x74, 0x0a],
};
const FIXED: [u8; 9] = [0x66, 0x39, 0x0d, 0x4e, 0x9d, 0x5b, 0x08, 0x76, 0x0a];

/// Reject the invalid 16-bit range node instead of following its link.
/// Only the exact original instruction bytes permit the replacement.
///
/// # Safety
/// The image stays mapped and its code has not begun executing.
#[cfg(windows)]
pub unsafe fn apply_asked(base: usize, size: usize) {
    if !std::env::var_os("VICTORY_RANGE_SENTINEL_FIX").is_some_and(|v| v == "1") {
        return;
    }
    // SAFETY: caller's promise; resolution::write verifies the complete
    // expected bytes, checks bounds and flushes the instruction cache.
    let result = unsafe { crate::resolution::write(base, size, &IS_FREE_NODE, &FIXED) };
    tracing::info!(?result, "range allocator sentinel correction");
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sentinel_patch_changes_only_the_conditional_branch() {
        assert_eq!(IS_FREE_NODE.bytes.len(), FIXED.len());
        assert_eq!(&IS_FREE_NODE.bytes[..7], &FIXED[..7]);
        assert_eq!(IS_FREE_NODE.bytes[7], 0x74);
        assert_eq!(FIXED[7], 0x76);
        assert_eq!(IS_FREE_NODE.bytes[8], FIXED[8]);
    }
}
