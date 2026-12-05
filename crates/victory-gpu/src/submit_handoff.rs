//! Bounded, ordered CPU handoff primitive for the future D3D12 sender.
//! Shared by CPU-only tests and the optional ordered final-group sender.
//! A receipt means the worker finished its CPU send operation, NOT that
//! the GPU has completed the commands. A rejected job is never executed.
//! The caller must drain earlier receipts before executing any fallback.
use std::sync::{Arc, Mutex, mpsc};
use std::thread::{self, JoinHandle};

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Failure {
    Send(String),
    Panicked,
    Stopped,
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Rejected<T> {
    Full(T),
    TooLarge(T),
    Closed(T),
}

#[derive(Default)]
struct Budget {
    jobs: usize,
    bytes: u64,
    failed: bool,
}

struct Reservation {
    budget: Arc<Mutex<Budget>>,
    bytes: u64,
}

impl Drop for Reservation {
    fn drop(&mut self) {
        let mut budget = self.budget.lock().unwrap_or_else(|e| e.into_inner());
        budget.jobs -= 1;
        budget.bytes -= self.bytes;
    }
}

struct Job<T> {
    payload: T,
    reservation: Reservation,
    done: mpsc::Sender<Result<(), Failure>>,
}

pub(crate) struct Receipt(mpsc::Receiver<Result<(), Failure>>);

impl Receipt {
    pub(crate) fn wait(self) -> Result<(), Failure> {
        self.0.recv().unwrap_or(Err(Failure::Stopped))
    }
}

/// One producer, one worker. Both limits include the job being executed.
/// Bytes refer to the owned CPU handoff payload, not GPU-resident memory.
pub(crate) struct Handoff<T> {
    tx: mpsc::SyncSender<Job<T>>,
    budget: Arc<Mutex<Budget>>,
    max_jobs: usize,
    max_bytes: u64,
    _worker: JoinHandle<()>,
}

impl<T: Send + 'static> Handoff<T> {
    pub(crate) fn new(
        max_jobs: usize,
        max_bytes: u64,
        mut run: impl FnMut(T) -> Result<(), String> + Send + 'static,
    ) -> std::io::Result<Self> {
        if max_jobs == 0 || max_bytes == 0 {
            return Err(std::io::Error::new(std::io::ErrorKind::InvalidInput, "empty handoff budget"));
        }
        let budget = Arc::new(Mutex::new(Budget::default()));
        let worker_budget = Arc::clone(&budget);
        let (tx, rx) = mpsc::sync_channel::<Job<T>>(max_jobs);
        let worker = thread::Builder::new().name("victory-submit-handoff".into()).spawn(move || {
            while let Ok(Job { payload, reservation, done }) = rx.recv() {
                let result = match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| run(payload))) {
                    Ok(Ok(())) => Ok(()),
                    Ok(Err(error)) => Err(Failure::Send(error)),
                    Err(_) => Err(Failure::Panicked),
                };
                let failed = result.is_err();
                if failed {
                    worker_budget.lock().unwrap_or_else(|e| e.into_inner()).failed = true;
                }
                // Release the CPU budget before reporting completion.
                drop(reservation);
                let _ = done.send(result);
                if failed {
                    // Dropping rx cancels all queued jobs, releases their
                    // reservations, and disconnects their receipts.
                    break;
                }
            }
        })?;
        Ok(Self { tx, budget, max_jobs, max_bytes, _worker: worker })
    }

    pub(crate) fn try_push(&mut self, payload: T, bytes: u64) -> Result<Receipt, Rejected<T>> {
        let reservation = {
            let mut budget = self.budget.lock().unwrap_or_else(|e| e.into_inner());
            if budget.failed {
                return Err(Rejected::Closed(payload));
            }
            if bytes > self.max_bytes {
                return Err(Rejected::TooLarge(payload));
            }
            if budget.jobs >= self.max_jobs || bytes > self.max_bytes - budget.bytes {
                return Err(Rejected::Full(payload));
            }
            budget.jobs += 1;
            budget.bytes += bytes;
            Reservation { budget: Arc::clone(&self.budget), bytes }
        };
        let (done, receipt) = mpsc::channel();
        match self.tx.try_send(Job { payload, reservation, done }) {
            Ok(()) => Ok(Receipt(receipt)),
            Err(mpsc::TrySendError::Full(job)) => Err(Rejected::Full(job.payload)),
            Err(mpsc::TrySendError::Disconnected(job)) => Err(Rejected::Closed(job.payload)),
        }
    }

    /// Drain accepted jobs and join. The eventual GPU integration must not
    /// call this while holding a lock or fence dependency the worker needs.
    #[cfg(test)]
    fn shutdown(self) -> thread::Result<()> {
        drop(self.tx);
        self._worker.join()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    const TIMEOUT: Duration = Duration::from_secs(5);

    #[test]
    fn handoff_preserves_fifo_and_caps_active_bytes_and_jobs() {
        let (started, seen) = mpsc::channel();
        let (release, gate) = mpsc::channel();
        let mut worker = Handoff::new(2, 64, move |n| {
            started.send(n).unwrap();
            if n == 1 { gate.recv_timeout(TIMEOUT).unwrap(); }
            Ok(())
        }).unwrap();
        let first = worker.try_push(1, 40).unwrap();
        assert_eq!(seen.recv_timeout(TIMEOUT).unwrap(), 1);
        assert!(matches!(worker.try_push(2, 25), Err(Rejected::Full(2))));
        let second = worker.try_push(2, 24).unwrap();
        assert!(matches!(worker.try_push(3, 0), Err(Rejected::Full(3))));
        assert!(matches!(worker.try_push(4, 65), Err(Rejected::TooLarge(4))));
        release.send(()).unwrap();
        assert_eq!(first.0.recv_timeout(TIMEOUT).unwrap(), Ok(()));
        assert_eq!(seen.recv_timeout(TIMEOUT).unwrap(), 2);
        assert_eq!(second.wait(), Ok(()));
        let third = worker.try_push(3, 64).unwrap();
        assert_eq!(seen.recv_timeout(TIMEOUT).unwrap(), 3);
        assert_eq!(third.wait(), Ok(()));
        worker.shutdown().unwrap();
    }

    #[test]
    fn worker_error_releases_queued_receipts_and_rejects_future_work() {
        let (started, seen) = mpsc::channel();
        let (release, gate) = mpsc::channel();
        let mut worker = Handoff::new(2, 64, move |n| {
            started.send(n).unwrap();
            gate.recv_timeout(TIMEOUT).unwrap();
            Err("queue failure".into())
        }).unwrap();
        let first = worker.try_push(1, 32).unwrap();
        assert_eq!(seen.recv_timeout(TIMEOUT).unwrap(), 1);
        let second = worker.try_push(2, 32).unwrap();
        release.send(()).unwrap();
        assert_eq!(first.0.recv_timeout(TIMEOUT).unwrap(), Err(Failure::Send("queue failure".into())));
        assert_eq!(second.0.recv_timeout(TIMEOUT), Err(mpsc::RecvTimeoutError::Disconnected));
        assert!(matches!(worker.try_push(3, 1), Err(Rejected::Closed(3))));
        worker.shutdown().unwrap();
        assert!(seen.try_recv().is_err());
    }

    #[test]
    fn worker_panic_closes_handoff() {
        let mut worker = Handoff::new(1, 64, |_: u32| panic!("sender panic")).unwrap();
        let first = worker.try_push(1, 1).unwrap();
        assert_eq!(first.0.recv_timeout(TIMEOUT).unwrap(), Err(Failure::Panicked));
        assert!(matches!(worker.try_push(2, 1), Err(Rejected::Closed(2))));
        worker.shutdown().unwrap();
    }
}
