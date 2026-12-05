//! Checked arithmetic for upload admission and readback/compare ranges.

pub(super) fn cap_idle_upload_budget(base: u64, physical: u64, local_pct: u32) -> u64 {
    // Only fence-retired, otherwise reusable list uploads are affected.
    // Never cap live upload allocations or evict visible textures here.
    if physical <= 128 << 20 {
        0
    } else if physical <= 512 << 20 || local_pct >= 95 {
        base.min(16 << 20)
    } else if physical <= 1024 << 20 || local_pct >= 90 {
        base.min(32 << 20)
    } else {
        base
    }
}

#[test]
fn idle_upload_cap_only_tightens_the_existing_budget() {
    let mib = 1u64 << 20;
    assert_eq!(cap_idle_upload_budget(64*mib, 2048*mib, 80), 64*mib);
    assert_eq!(cap_idle_upload_budget(64*mib, 1024*mib, 80), 32*mib);
    assert_eq!(cap_idle_upload_budget(64*mib, 512*mib, 80), 16*mib);
    assert_eq!(cap_idle_upload_budget(64*mib, 128*mib, 80), 0);
    assert_eq!(cap_idle_upload_budget(64*mib, 2048*mib, 95), 16*mib);
    assert_eq!(cap_idle_upload_budget(0, u64::MAX, 0), 0);
}

/// Extent of the bytes actually read, excluding final-row padding.
pub(super) fn readback_span(row: usize, rows: usize) -> Option<(usize, usize)> {
    if row == 0 || rows == 0 { return None; }
    let pitch = row.checked_next_multiple_of(256)?;
    let bytes = pitch.checked_mul(rows - 1)?.checked_add(row)?;
    Some((pitch, bytes))
}

#[test]
fn readback_span_checks_padding_and_overflow() {
    assert_eq!(readback_span(32, 1), Some((256, 32)));
    assert_eq!(readback_span(32, 3), Some((256, 544)));
    assert_eq!(readback_span(256, 3), Some((256, 768)));
    assert_eq!(readback_span(0, 3), None);
    assert_eq!(readback_span(32, 0), None);
    assert_eq!(readback_span(usize::MAX, 2), None);
    assert_eq!(readback_span(256, usize::MAX), None);
}

/// The compare result offset is a u32 word index, not a byte index.
pub(super) fn compare_fits(at: u32, pieces: u32, bytes: u64) -> bool {
    at.checked_add(pieces).is_some_and(|end| u64::from(end) * 4 <= bytes)
}

#[test]
fn compare_result_capacity_never_wraps_word_offsets() {
    assert!(compare_fits(10, 6, 64));
    assert!(!compare_fits(10, 7, 64));
    assert!(!compare_fits(u32::MAX, 1, u64::MAX));
}

