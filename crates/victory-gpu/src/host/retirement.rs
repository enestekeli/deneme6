//! Fence-ordered retirement and per-thread batching.

use super::{retired, bury_lag, emergency_pressure, FINISHED, STARTED, RETIREMENTS, Retired};
use std::sync::atomic::Ordering;
use windows::Win32::Graphics::Direct3D12::ID3D12Resource;

/// Drops `object` once every submission running now has finished: at once
/// if none is.
pub(crate) fn retire<T: 'static>(object: T) {
    // (Those the title made and the host has not begun get the next numbers.)
    let queued = crate::queue::queued();
    let started = STARTED.load(Ordering::Acquire).saturating_add(queued);
    if bury_lag() == 0 && started <= FINISHED.load(Ordering::Acquire) {
        RETIREMENTS[0].fetch_add(1, Ordering::Relaxed);
        drop(object);
        return;
    }
    RETIREMENTS[1].fetch_add(1, Ordering::Relaxed);
    insert_retired(&mut retired(), started, std::iter::once(Retired::Any(Box::new(object))));
}

/// Keep shards ordered even when two producers sample submission counters
/// before taking the same lock. The common append path stays O(1).
fn insert_retired<T>(
    queue: &mut std::collections::VecDeque<(u64, T)>,
    target: u64,
    objects: impl IntoIterator<Item = T>,
) {
    if queue.back().is_none_or(|(last, _)| *last <= target) {
        queue.extend(objects.into_iter().map(|object| (target, object)));
    } else {
        let at = queue.partition_point(|(n, _)| *n <= target);
        // Rotate the appended items into place without allocating a
        // second deque for the old tail. Preserve equal-fence FIFO.
        let old_len = queue.len();
        queue.extend(objects.into_iter().map(|object| (target, object)));
        let added = queue.len() - old_len;
        queue.make_contiguous()[at..].rotate_right(added);
    }
}

#[derive(Default)]
struct RetireBatch(Vec<ID3D12Resource>);

impl Drop for RetireBatch {
    fn drop(&mut self) {
        // A worker can exit with fewer than RETIRE_TLS_BATCH resources.
        // Do not release those references before their submission retires.
        flush_retire_batch(&mut self.0);
    }
}

thread_local! {
    static RETIRE_TLS: std::cell::RefCell<RetireBatch> = const { std::cell::RefCell::new(RetireBatch(Vec::new())) };
}

const RETIRE_TLS_BATCH: usize = 64;

fn flush_retire_batch(buf: &mut Vec<ID3D12Resource>) {
    if buf.is_empty() { return; }
    let started = STARTED.load(Ordering::Acquire).saturating_add(crate::queue::queued());
    let n = buf.len() as u64;
    if bury_lag() == 0 && started <= FINISHED.load(Ordering::Acquire) {
        RETIREMENTS[0].fetch_add(n, Ordering::Relaxed);
        // Drop outside both the shard lock and the TLS borrow.
        buf.clear();
        return;
    }
    RETIREMENTS[1].fetch_add(n, Ordering::Relaxed);
    let mut r = retired();
    insert_retired(&mut r, started, buf.drain(..).map(Retired::Resource));
}

/// Flush per-thread retired resources with a single shard lock acquisition.
pub(crate) fn flush_retired_tls() {
    if let Ok(mut buf) = RETIRE_TLS.try_with(|tls| std::mem::take(&mut tls.borrow_mut().0)) {
        flush_retire_batch(&mut buf);
        // A completed batch owns no resources. Keep its allocation on this
        // thread rather than reallocating on every 64-resource flush.
        // A reentrant retirement may already have populated the TLS buffer;
        // never replace that buffer or retain memory under emergency pressure.
        if !buf.is_empty() || emergency_pressure() {
            return;
        }
        let _ = RETIRE_TLS.try_with(|tls| {
            let mut active = tls.borrow_mut();
            if active.0.is_empty() && active.0.capacity() < buf.capacity() {
                active.0 = buf;
            }
        });
    }
}

/// Batch descriptor resource references; during TLS destruction fall back
/// directly to the shared retirement queue.
pub(crate) fn retire_resource(object: ID3D12Resource) {
    let mut object = Some(object);
    let flush = RETIRE_TLS.try_with(|tls| {
        let mut buf = tls.borrow_mut();
        buf.0.push(object.take().expect("resource not handed off"));
        buf.0.len() >= RETIRE_TLS_BATCH
    });
    match flush {
        Ok(needed) => {
            if needed || emergency_pressure() { flush_retired_tls(); }
        }
        Err(_) => {
            let mut buf = vec![object.expect("TLS unavailable")];
            flush_retire_batch(&mut buf);
        }
    }
}

#[cfg(test)]
#[test]
fn retire_shard_preserves_order_when_producers_overtake() {
    let mut q = std::collections::VecDeque::new();
    insert_retired(&mut q, 8, ['a', 'b']);
    insert_retired(&mut q, 3, ['c']);
    insert_retired(&mut q, 8, ['d']);
    insert_retired(&mut q, 5, ['e', 'f']);
    assert_eq!(q.into_iter().collect::<Vec<_>>(), [(3, 'c'), (5, 'e'), (5, 'f'), (8, 'a'), (8, 'b'), (8, 'd')]);
}

