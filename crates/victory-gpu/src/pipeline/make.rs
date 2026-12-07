//! Host pipelines are made by workers, not by the title thread that first
//! records a draw with them. Translating a shader and the host driver's
//! compile take from milliseconds to seconds each (structurisation of the
//! biggest compute programs ~0.4 s, some driver compiles 3.4 s), and
//! the title's first world frame wants over 1,200 new pipelines: made
//! on its recording threads, that frame took more than 30 s and the
//! title's GPU watchdog ended the run (decision 0007, "Pipelines made off
//! the title's threads").
//!
//! A first use queues the pipeline and waits for it within a budget per
//! frame, so the cheap ones (menus, one-off passes such as a colour-grading
//! bake) are there at once as before; past the budget a draw or dispatch
//! whose pipeline is not ready is dropped, as an untranslated one is.
//!
//! The default budget is half a second per title frame. A pass the title
//! runs only once and whose pipeline takes longer is lost. Passes over the
//! screen (no vertex input, no depth) have workers and a longer budget of
//! their own ([`screen_budget`]): the title fills its lighting tables with
//! such draws once, at the world's first frame, and behind a world's worth of
//! pipelines they were dropped; that run had no lamps and no diffuse light to
//! its end (first run after a fresh shader translation).

use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, AtomicU8, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::time::{Duration, Instant};

use super::Shader;
use super::host::{GraphicsState, HostPipeline};

/// What a host pipeline is made from, and the host pipeline once made.
pub(crate) struct Pending {
    shaders: Vec<Arc<Shader>>,
    pub(crate) graphics: Option<Box<GraphicsState>>,
    queue_state: AtomicU8,
    /// Taken by a worker from [`Queue::slow`].
    was_slow: AtomicBool,
    /// Claimed from a speculative queue; released on completion or compiler crash.
    was_early: AtomicBool,
    made: OnceLock<Option<HostPipeline>>,
    completion: (Mutex<()>, Condvar),
    /// What identifies it across runs (shader containers and state), and
    /// whether a draw or dispatch has requested it yet.
    key: String,
    /// First 16 bytes of the BLAKE3 key (avoids hex-decoding in `known::note`).
    key_bytes: [u8; 16],
    used: AtomicBool,
    /// A pass over the screen ([`GraphicsState::screen_pass`]).
    screen: bool,
    /// A compute pipeline (never graphics): once-only compute passes such as
    /// the character head blend-shape map (`61e54e90adccaf6a`) permanently lose
    /// their output for the session if dropped on first bind.
    compute: bool,
    /// A known one-shot graphics or compute bake; do not use the shared frame budget.
    lasting: bool,
    /// A previous budgeted request returned while compilation was pending.
    dropped_once: AtomicBool,
}

// SAFETY: D3D12 objects are free-threaded; the graphics state (whose input
// elements point into its own names) is only read after creation.
unsafe impl Send for Pending {}
// SAFETY: as above.
unsafe impl Sync for Pending {}

struct HashFmt<'a>(&'a mut blake3::Hasher);

impl std::fmt::Write for HashFmt<'_> {
    fn write_str(&mut self, s: &str) -> std::fmt::Result {
        self.0.update(s.as_bytes());
        Ok(())
    }
}

// LARP #335: decoration blend and environment BRDF / area-light / hair LUTs.
// Keep this separate from draw::BAKE_PIXEL_SHADERS: those four shaders also
// require special texture-pass semantics, which are not implied here.
fn lasting_shader(stage: &str, hash: &str) -> bool {
    match stage {
        "pixel" => matches!(hash,
            "c0a7fe77b1862e10" | "0d1575a396dfe513" | "b7cfd8dda91ebb6b" | "280967ad158cee0b"
            | "fcee612943c008e0" | "d126bcae5d5d8d26" | "a467d848ace5810d" | "8992ac65c3b6b5eb"
            | "f9b6e2728e0628b0" | "1b86ffadd1d70850" | "8919e24c5ce2816a" | "2a0d503ba0532798"),
        "compute" => hash == "61e54e90adccaf6a",
        _ => false,
    }
}

impl Pending {
    pub(crate) fn new(shaders: Vec<Arc<Shader>>, graphics: Option<Box<GraphicsState>>) -> Pending {
        let mut hasher = blake3::Hasher::new();
        for s in &shaders {
            hasher.update(s.stage.as_bytes());
            hasher.update(s.hash.as_bytes());
        }
        if let Some(g) = &graphics {
            g.write_description(&mut HashFmt(&mut hasher));
        }
        let digest = hasher.finalize();
        let mut key_bytes = [0u8; 16];
        key_bytes.copy_from_slice(&digest.as_bytes()[..16]);
        Pending {
            screen: graphics.as_ref().is_some_and(|g| g.screen_pass()),
            compute: graphics.is_none() && !shaders.is_empty(),
            lasting: shaders.iter().any(|s| lasting_shader(s.stage, &s.hash)),
            dropped_once: AtomicBool::new(false),
            shaders,
            graphics,
            queue_state: AtomicU8::new(NOT_QUEUED),
            was_slow: AtomicBool::new(false),
            was_early: AtomicBool::new(false),
            made: OnceLock::new(),
            completion: (Mutex::new(()), Condvar::new()),
            key: digest.to_hex()[..32].to_owned(),
            key_bytes,
            used: AtomicBool::new(false),
        }
    }

    pub(super) fn key_bytes(&self) -> [u8; 16] {
        self.key_bytes
    }

    /// Marks this pipeline as permanently unavailable without waking any worker.
    pub(super) fn mark_failed(&self) {
        self.queue_state.store(MAKING, Ordering::Relaxed);
        if self.made.set(None).is_ok() { self.notify_completion(); }
    }

    fn notify_completion(&self) {
        let (lock, done) = &self.completion;
        let _held = lock.lock().unwrap_or_else(|e| e.into_inner());
        done.notify_all();
    }

    fn make(&self) {
        // Not through `OnceLock::get_or_init`: a worker the driver's compiler
        // crashed under stays inside the call for good (see [`guard_start`]),
        // and anyone else asking would wait for it forever.
        if self.made.get().is_none() {
            let made = if is_bad_key(&self.key) {
                SKIPPED_BAD.fetch_add(1, Ordering::Relaxed);
                tracing::warn!(key = self.key, shaders = ?self.shaders, "not made: the driver's compiler crashed on it before");
                None
            } else {
                let _building = crate::timeline::span("pipeline: build a host pipeline");
                let began = Instant::now();
                let made = HostPipeline::new(&self.shaders, self.graphics.as_deref());
                super::library::note_time(&self.key, began.elapsed().as_millis() as u64);
                made
            };
            if self.made.set(made).is_ok() { self.notify_completion(); }
        }
    }
}

/// Pipelines not made for being on the list of those the driver's compiler
/// crashes on.
static SKIPPED_BAD: AtomicU64 = AtomicU64::new(0);

/// The keys of the pipelines the driver's compiler crashed or hung on
/// (`warm-bad.txt` beside the pipeline library). Recorded entries use
/// `<key> fp=<fingerprint> ...` so older binaries still see the key in
/// column one while driver or translator changes retry them automatically;
/// bare `<key> ...` lines remain compatible and `#` begins a comment.
/// Loaded on first use; `VICTORY_WARM_BAD=0` leaves the file unread.
static BAD_KEYS: Mutex<Option<std::collections::HashSet<String>>> = Mutex::new(None);

fn bad_keys<R>(f: impl FnOnce(&mut std::collections::HashSet<String>) -> R) -> R {
    let mut keys = BAD_KEYS.lock().unwrap_or_else(|e| e.into_inner());
    let keys = keys.get_or_insert_with(|| {
        if super::known::bad_list_disabled() {
            return Default::default();
        }
        let listed = super::library::folder()
            .and_then(|d| std::fs::read_to_string(d.join(super::known::WARM_BAD_FILE)).ok())
            .unwrap_or_default();
        if listed.is_empty() {
            return Default::default();
        }
        super::known::parse_bad_keys(&listed, &super::known::fingerprint())
    });
    f(keys)
}

fn is_bad_key(key: &str) -> bool {
    bad_keys(|keys| keys.contains(key))
}

/// Whether the driver's compiler crashes are caught
/// (`VICTORY_COMPILER_GUARD=0`: not).
fn guard_on() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| std::env::var_os("VICTORY_COMPILER_GUARD").is_none_or(|v| v != "0"))
}

/// Worker threads that can be told apart by the guard, over the run.
const MAX_SLOTS: usize = 128;
/// Per worker slot: its compile crashed (set in the handler), where.
static CRASHED: [AtomicBool; MAX_SLOTS] = [const { AtomicBool::new(false) }; MAX_SLOTS];
static FAULT_ADDR: [AtomicU64; MAX_SLOTS] = [const { AtomicU64::new(0) }; MAX_SLOTS];
static FAULT_RIP: [AtomicU64; MAX_SLOTS] = [const { AtomicU64::new(0) }; MAX_SLOTS];
static NEXT_SLOT: AtomicUsize = AtomicUsize::new(0);
/// The event the handler signals (a Win32 handle).
static CRASH_EVENT: AtomicUsize = AtomicUsize::new(0);
/// What each slot's worker is making, and whether it takes passes over the
/// screen alone. Never locked by the handler.
static ACTIVE_JOBS: Mutex<Vec<Option<(Arc<Pending>, bool)>>> = Mutex::new(Vec::new());

thread_local! {
    /// This worker's slot (`usize::MAX`: none).
    static WORKER_SLOT: std::cell::Cell<usize> = const { std::cell::Cell::new(usize::MAX) };
    /// Whether this thread is inside the compile of a pipeline.
    static COMPILING: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

/// A worker's compile of `p`: noted for the guard while it lasts.
struct Compile {
    slot: usize,
}

impl Compile {
    fn begin(slot: usize, p: &Arc<Pending>, screens_only: bool) -> Compile {
        if slot < MAX_SLOTS && guard_on() {
            let mut jobs = ACTIVE_JOBS.lock().unwrap_or_else(|e| e.into_inner());
            if jobs.len() < MAX_SLOTS {
                jobs.resize(MAX_SLOTS, None);
            }
            jobs[slot] = Some((p.clone(), screens_only));
            COMPILING.set(true);
        }
        Compile { slot }
    }
}

impl Drop for Compile {
    fn drop(&mut self) {
        if COMPILING.replace(false) && self.slot < MAX_SLOTS {
            let mut jobs = ACTIVE_JOBS.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(job) = jobs.get_mut(self.slot) {
                *job = None;
            }
        }
    }
}

/// Installs the handler for the driver's compiler crashing (AMD's does on an
/// RX 9070 XT, and not on the same pipelines in every run: an access of the
/// first pages in `amdxc64.dll`) and the thread that deals with what it
/// left. The handler does the least there is: it notes where, signals, and
/// leaves the worker asleep for good. No allocation, no lock, no file: the
/// crash may have been under any of them. The watcher puts the pipeline on
/// the list of those left out (`warm-bad.txt`), says it is not made, gives
/// the worker's place in the counts back and starts another worker.
fn guard_start() {
    use windows_sys::Win32::System::Diagnostics::Debug::AddVectoredExceptionHandler;
    use windows_sys::Win32::System::Threading::CreateEventW;
    static ONCE: std::sync::Once = std::sync::Once::new();
    if !guard_on() {
        return;
    }
    ONCE.call_once(|| {
        // SAFETY: an unnamed auto-reset event, no security attributes.
        let event = unsafe { CreateEventW(std::ptr::null(), 0, 0, std::ptr::null()) };
        if event.is_null() {
            tracing::warn!("no event for the driver's compiler crashes: they are not caught");
            return;
        }
        CRASH_EVENT.store(event as usize, Ordering::Release);
        let spawned = std::thread::Builder::new().name("victory-pipeline-watch".into()).spawn(watch);
        if let Err(e) = spawned {
            tracing::warn!(error = %e, "no thread for the driver's compiler crashes: they are not caught");
            return;
        }
        // SAFETY: a handler that lives as long as the process.
        unsafe {
            AddVectoredExceptionHandler(1, Some(compiler_crashed));
        }
        tracing::info!("the driver's compiler crashing on a worker is caught (VICTORY_COMPILER_GUARD=0: not)");
    });
}

/// The handler: a worker inside a compile read or wrote one of the first
/// pages. See [`guard_start`].
unsafe extern "system" fn compiler_crashed(
    info: *mut windows_sys::Win32::System::Diagnostics::Debug::EXCEPTION_POINTERS,
) -> i32 {
    use windows_sys::Win32::System::Threading::{SetEvent, Sleep};
    const ACCESS_VIOLATION: i32 = 0xc000_0005_u32 as i32;
    const CONTINUE_SEARCH: i32 = 0;
    // SAFETY: the system passes a live record.
    let record = unsafe { &*(*info).ExceptionRecord };
    if record.ExceptionCode != ACCESS_VIOLATION || record.NumberParameters < 2 || record.ExceptionInformation[1] >= 0x10000 {
        return CONTINUE_SEARCH;
    }
    if !COMPILING.try_with(|c| c.get()).unwrap_or(false) {
        return CONTINUE_SEARCH;
    }
    let slot = WORKER_SLOT.try_with(|s| s.get()).unwrap_or(usize::MAX);
    if slot >= MAX_SLOTS {
        return CONTINUE_SEARCH;
    }
    let _ = COMPILING.try_with(|c| c.set(false));
    FAULT_ADDR[slot].store(record.ExceptionInformation[1] as u64, Ordering::Relaxed);
    #[cfg(target_arch = "x86_64")]
    // SAFETY: the system passes a live context.
    FAULT_RIP[slot].store(unsafe { (*(*info).ContextRecord).Rip }, Ordering::Relaxed);
    CRASHED[slot].store(true, Ordering::Release);
    let event = CRASH_EVENT.load(Ordering::Acquire);
    if event != 0 {
        // SAFETY: the event lives as long as the process.
        unsafe { SetEvent(event as windows_sys::Win32::Foundation::HANDLE) };
    }
    loop {
        // SAFETY: a plain sleep.
        unsafe { Sleep(u32::MAX - 1) };
    }
}

/// The thread that deals with the workers the compiler crashed under.
fn watch() {
    use windows_sys::Win32::System::Threading::{INFINITE, WaitForSingleObject};
    loop {
        let event = CRASH_EVENT.load(Ordering::Acquire);
        // SAFETY: the event lives as long as the process.
        unsafe { WaitForSingleObject(event as windows_sys::Win32::Foundation::HANDLE, INFINITE) };
        for slot in 0..MAX_SLOTS {
            if CRASHED[slot].swap(false, Ordering::AcqRel) {
                lost(slot);
            }
        }
    }
}

/// The worker at `slot` is gone with the pipeline it was making.
fn lost(slot: usize) {
    let job = {
        let mut jobs = ACTIVE_JOBS.lock().unwrap_or_else(|e| e.into_inner());
        jobs.get_mut(slot).and_then(Option::take)
    };
    let Some((p, screens_only)) = job else {
        return;
    };
    tracing::error!(
        key = p.key,
        shaders = ?p.shaders,
        rip = format_args!("{:#x}", FAULT_RIP[slot].load(Ordering::Relaxed)),
        address = format_args!("{:#x}", FAULT_ADDR[slot].load(Ordering::Relaxed)),
        "the driver's compiler crashed making a pipeline: it is left out, the worker is replaced"
    );
    let known = bad_keys(|keys| !keys.insert(p.key.clone()));
    if !known && let Some(dir) = super::library::folder() {
        use std::io::Write;
        let file = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(dir.join(super::known::WARM_BAD_FILE));
        if let Ok(mut f) = file {
            let fingerprint = super::known::fingerprint();
            let reason = format!("ended the compiler in a run: {:?}", p.shaders);
            let _ = writeln!(f, "{}", super::known::format_bad_entry(&p.key, &fingerprint, &reason));
        }
    }
    if p.made.set(None).is_ok() { p.notify_completion(); }
    release_claim(&p);
    if WAITING.fetch_sub(1, Ordering::Relaxed) == 1 {
        drained();
    }
    if !spawn_worker(screens_only) {
        tracing::warn!("no worker to take the place of the one the compiler crashed under");
    }
}

/// Why a pipeline has no host pipeline (diagnostics): its shaders that do
/// not translate, else "refused" or "being made"; `None` if it has one.
pub(crate) fn missing(p: &Pending) -> Option<String> {
    match p.made.get() {
        Some(Some(_)) => None,
        None => Some("being made".into()),
        Some(None) => {
            let failed: Vec<String> = p
                .shaders
                .iter()
                .filter(|s| matches!(s.translated.get(), Some(None)))
                .map(|s| format!("{} {}", s.stage, s.hash))
                .collect();
            Some(if failed.is_empty() {
                format!("refused {:?}", p.shaders)
            } else {
                failed.join(" + ")
            })
        }
    }
}

/// The hashes of the shaders `p` is made of.
pub(crate) fn hashes(p: &Pending) -> String {
    let hashes: Vec<&str> = p.shaders.iter().map(|s| s.hash.as_str()).collect();
    hashes.join("+")
}


/// Waiting allowed per title frame, over all threads.
fn wait_budget() -> Duration {
    static BUDGET: OnceLock<Duration> = OnceLock::new();
    *BUDGET.get_or_init(|| {
        let millis = std::env::var("VICTORY_PIPELINE_WAIT_MS")
            .ok()
            .and_then(|value| value.trim().parse::<u64>().ok())
            .unwrap_or(500);
        tracing::info!(millis, "host pipeline wait budget per frame");
        Duration::from_millis(millis)
    })
}

/// As [`wait_budget`], for passes over the screen (`VICTORY_SCREEN_WAIT_MS`,
/// 10 s; 0: like the others). Below the title's 30 s watchdog.
fn screen_budget() -> Duration {
    static BUDGET: OnceLock<Duration> = OnceLock::new();
    *BUDGET.get_or_init(|| {
        let millis = std::env::var("VICTORY_SCREEN_WAIT_MS").ok().and_then(|v| v.trim().parse().ok()).unwrap_or(10_000);
        Duration::from_millis(millis)
    })
}

/// As [`screen_budget`], for compute pipelines (`VICTORY_COMPUTE_WAIT_MS`,
/// 10 s; 0: like regular graphics). Prevents once-only compute passes such as
/// the character head blend-shape map (`61e54e90adccaf6a`) from being dropped
/// when graphics pipelines exhaust the shared frame budget on the first world
/// frame.
fn compute_budget() -> Duration {
    static BUDGET: OnceLock<Duration> = OnceLock::new();
    *BUDGET.get_or_init(|| {
        let millis = std::env::var("VICTORY_COMPUTE_WAIT_MS").ok().and_then(|v| v.trim().parse().ok()).unwrap_or(10_000);
        Duration::from_millis(millis)
    })
}

/// Whether passes over the screen go before the others.
fn screens_first() -> bool {
    !screen_budget().is_zero() || !compute_budget().is_zero()
}

/// Pipelines queued and not made yet.
static WAITING: AtomicU64 = AtomicU64::new(0);

/// Pipelines queued and not made yet (for the frame line).
pub(crate) fn waiting() -> u64 {
    WAITING.load(Ordering::Relaxed)
}

/// Resolution state of a pending host pipeline, so callers can populate a
/// lock-free positive or negative cache once resolved.
pub(crate) enum ReadyState<'a> {
    Ready(&'a HostPipeline),
    Failed,
    Pending,
}

/// The host pipeline state if it is made (or is made within the frame's budget);
/// queues it on first use.
pub(crate) fn ready_state(p: &Arc<Pending>) -> ReadyState<'_> {
    // A still-pending pipeline was requested by the title too. Prewarm it
    // on the next launch, even if this run never got to use it.
    if !p.used.load(Ordering::Relaxed) && !p.used.swap(true, Ordering::Relaxed) {
        super::library::note_used(&p.key);
    }
    if p.made.get().is_none() {
        start(p, REQUESTED);
        wait(p, crate::frame::current());
        if p.made.get().is_none() && !p.dropped_once.swap(true, Ordering::Relaxed) && p.lasting {
            tracing::warn!(key = p.key, shaders = ?p.shaders, "one-shot pipeline still pending after bounded wait");
        }
    }
    match p.made.get() {
        Some(Some(hp)) => ReadyState::Ready(hp),
        Some(None) => ReadyState::Failed,
        None => ReadyState::Pending,
    }
}

/// The host pipeline if it is made (or is made within the frame's budget);
/// queues it on first use.
#[cfg(test)]
pub(crate) fn ready(p: &Arc<Pending>) -> Option<&HostPipeline> {
    match ready_state(p) {
        ReadyState::Ready(hp) => Some(hp),
        ReadyState::Failed | ReadyState::Pending => None,
    }
}

/// Makes `p` on this thread if it is not made yet (waiting for a worker
/// that is making it); whether it has a host pipeline.
pub(crate) fn now(p: &Arc<Pending>) -> bool {
    p.make();
    p.made.get().is_some_and(|made| made.is_some())
}

/// At the title's creation of a pipeline: starts it at once if an earlier
/// run drew with it (during loading, so the world's first frames find it).
pub(crate) fn early(p: &Arc<Pending>) {
    if !p.shaders.is_empty() && super::library::wanted_early(&p.key) {
        super::library::EARLY.fetch_add(1, Ordering::Relaxed);
        start(p, EARLY);
    }
}

/// Whether the frame's budget is one for all threads together: a thread
/// that waits takes what is left of it and gives back what it did not
/// use. Counted only when a wait had ended, the budget was one per thread:
/// each of the title's five recording threads began its first wait of a
/// frame with nothing counted yet and waited the whole half second, 2.5 s
/// of waiting in every frame in which pipelines were being made (runs
/// 34-49: "2504 ms waiting for pipelines" in each such frame).
/// On by default; `VICTORY_PIPELINE_WAIT_SHARED=0` counts as before.
fn shared_budget() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| std::env::var_os("VICTORY_PIPELINE_WAIT_SHARED").is_none_or(|v| v != "0"))
}

/// Per-frame compute wait cap once world startup has completed
/// (`VICTORY_COMPUTE_LATE_WAIT_MS`, default 400 ms; 0 = use full `compute_budget`).
/// Startup frames (`frame < 180`) and the head blend-shape shader
/// (`61e54e90adccaf6a`) always keep the full `VICTORY_COMPUTE_WAIT_MS` budget.
fn compute_late_budget() -> Duration {
    static BUDGET: OnceLock<Duration> = OnceLock::new();
    *BUDGET.get_or_init(|| {
        let millis = std::env::var("VICTORY_COMPUTE_LATE_WAIT_MS")
            .ok()
            .and_then(|v| v.trim().parse().ok())
            .unwrap_or(400);
        Duration::from_millis(millis)
    })
}

/// The frame whose budget a waiter of frame `frame` takes from, when the
/// budget belongs to frame `held` (`u64::MAX`: none yet). A waiter of an
/// older frame than the budget's must not reset that newer frame's budget
/// (VIctory-xmem PR #98), nor go without a wait: returning dropped its draw
/// or dispatch, and a once-only pass (the head blend shapes of
/// [`wait`]'s critical compute) stays undone. It takes from the newer
/// frame's budget instead, as the review of #98 proposed.
fn charged_frame(held: u64, frame: u64) -> u64 {
    if held != u64::MAX && frame < held { held } else { frame }
}

/// Optional cap on a single ordinary graphics wait, leaving the remaining
/// frame budget available to other recording threads. Compute and screen
/// passes are deliberately excluded, including when their own budget is 0.
fn graphics_wait_slice() -> Option<Duration> {
    static LIMIT: OnceLock<Option<Duration>> = OnceLock::new();
    *LIMIT.get_or_init(|| std::env::var("VICTORY_PIPELINE_WAIT_SLICE_MS").ok()
        .and_then(|v| v.trim().parse::<u64>().ok())
        .filter(|&n| n != 0)
        .map(|n| Duration::from_millis(n.min(500))))
}

fn wait_left(budget: Duration, spent: Duration, slice: Option<Duration>) -> Duration {
    let left = budget.saturating_sub(spent);
    slice.map_or(left, |limit| left.min(limit))
}

/// Independent, bounded retry budget for unknown passes already missed once.
/// Zero restores the old shared graphics wait policy.
fn retry_budget() -> Duration {
    static BUDGET: OnceLock<Duration> = OnceLock::new();
    *BUDGET.get_or_init(|| Duration::from_millis(
        std::env::var("VICTORY_PIPELINE_RETRY_WAIT_MS").ok()
            .and_then(|v| v.trim().parse::<u64>().ok()).unwrap_or(500).min(2_000)
    ))
}

fn critical_wait_left(budget: Duration, spent: Duration, slice: Option<Duration>, exclusive: bool) -> Duration {
    if exclusive { budget } else { wait_left(budget, spent, slice) }
}

fn priority_screen(p: &Pending) -> bool {
    (p.screen || (p.lasting && !p.compute)) && !screen_budget().is_zero()
}

/// Waits for `p` while frame `frame` has budget left.
fn wait(p: &Pending, frame: u64) {
    let compute = p.compute && !compute_budget().is_zero();
    let screen = !compute && priority_screen(p);
    // Critical once-only compute passes (startup world frames and the character
    // head blend-shape map `61e54e90adccaf6a`) always keep the full exclusive
    // compute wait budget (`VICTORY_COMPUTE_WAIT_MS`). Later gameplay effect
    // shaders use a capped shared budget so a single slow shader compiles in the
    // background without freezing gameplay for 5 seconds.
    let critical_compute = compute
        && (frame < 180 || p.lasting);
    let exclusive = critical_compute || (screen && p.lasting);
    let retry = !compute && !screen && p.dropped_once.load(Ordering::Relaxed)
        && !wait_budget().is_zero() && !retry_budget().is_zero();
    let (bucket, budget, shared) = if compute {
        let b = if critical_compute {
            compute_budget()
        } else {
            let late = compute_late_budget();
            if late.is_zero() {
                compute_budget()
            } else {
                compute_budget().min(late)
            }
        };
        (2usize, b, !critical_compute && shared_budget())
    } else if screen {
        (1usize, screen_budget(), !exclusive && shared_budget())
    } else if retry {
        (3usize, retry_budget(), true)
    } else {
        (0usize, wait_budget(), shared_budget())
    };
    if budget.is_zero() {
        return;
    }
    // The frame the budget belongs to, and what was waited of it (or is
    // taken by a thread waiting now): 0 graphics, 1 screen, 2 compute, 3 retry.
    static SPENT: [Mutex<(u64, Duration)>; 4] = [const { Mutex::new((u64::MAX, Duration::ZERO)) }; 4];
    let spent_of = &SPENT[bucket];
    let (left, charged) = {
        let mut spent = spent_of.lock().unwrap_or_else(|e| e.into_inner());
        let charged = charged_frame(spent.0, frame);
        if spent.0 != charged {
            *spent = (charged, Duration::ZERO);
        }
        let slice = if shared && !p.compute && !screen && !retry { graphics_wait_slice() } else { None };
        let left = critical_wait_left(budget, spent.1, slice, exclusive);
        if shared {
            spent.1 += left;
        }
        (left, charged)
    };
    if left.is_zero() {
        return;
    }
    let waiting = crate::timeline::span("pipeline: first use waits for a host pipeline");
    let started = Instant::now();
    let (lock, done) = &p.completion;
    let mut held = lock.lock().unwrap_or_else(|e| e.into_inner());
    while p.made.get().is_none() {
        let rest = left.saturating_sub(started.elapsed());
        if rest.is_zero() {
            break;
        }
        held = done.wait_timeout(held, rest).unwrap_or_else(|e| e.into_inner()).0;
    }
    drop(held);
    let waited = started.elapsed().min(left);
    waiting.end();
    if screen && waited > Duration::from_millis(500) {
        tracing::info!(
            ms = waited.as_millis() as u64,
            made = p.made.get().is_some(),
            shaders = ?p.shaders,
            "a pass over the screen was waited for (VICTORY_SCREEN_WAIT_MS=0: dropped past half a second a frame)"
        );
    } else if compute && waited > Duration::from_millis(50) {
        tracing::info!(
            ms = waited.as_millis() as u64,
            made = p.made.get().is_some(),
            shaders = ?p.shaders,
            "a compute dispatch waited for its host pipeline (VICTORY_COMPUTE_WAIT_MS=0: off)"
        );
    }
    {
        let mut spent = spent_of.lock().unwrap_or_else(|e| e.into_inner());
        // A frame that began meanwhile has its own budget.
        if spent.0 == charged && !exclusive {
            if shared {
                spent.1 = spent.1.saturating_sub(left - waited);
            } else {
                spent.1 += waited;
            }
        }
    }
    #[cfg(feature = "diagnostics")]
    crate::copystat::add(
        crate::copystat::C::PipelineWaitUs,
        started.elapsed().as_micros() as u64,
    );
}

const NOT_QUEUED: u8 = 0;
const EARLY: u8 = 1;
const REQUESTED: u8 = 2;
const MAKING: u8 = 3;

/// How many workers may make pipelines at once that are known to take long
/// and that no draw has asked for: a quarter of them. On a fresh cache (a
/// change of the translator or the driver) the early list begins with
/// programs that take tens of seconds each: all 16 workers were in them
/// through the whole of the title's loading, 97 pipelines made in 20 s, and
/// the first minute and a half of the world ran at 0.5 to 1.6 s a frame,
/// dropping up to 2,900 draws a frame (run shaders-1).
/// `VICTORY_PIPELINE_SLOW=0`: in the order the title creates them, as before.
fn slow_limit() -> usize {
    static LIMIT: OnceLock<usize> = OnceLock::new();
    *LIMIT.get_or_init(|| {
        if std::env::var_os("VICTORY_PIPELINE_SLOW").is_some_and(|v| v == "0") {
            usize::MAX
        } else {
            (configured_workers() / 4).max(1)
        }
    })
}

struct Queue {
    /// Requested compute pipelines: highest priority so compute dispatches
    /// never stall behind graphics screen passes or early prewarm work.
    compute: VecDeque<Arc<Pending>>,
    /// Requested passes over the screen: before regular graphics, and taken by
    /// [`SCREEN_WORKERS`] alongside [`Queue::compute`].
    screen: VecDeque<Arc<Pending>>,
    early: VecDeque<Arc<Pending>>,
    /// Those of the early ones known to take long, and how many of them are
    /// being made ([`slow_limit`]).
    slow: VecDeque<Arc<Pending>>,
    slow_now: usize,
    early_now: usize,
    requested: VecDeque<Arc<Pending>>,
}

impl Queue {
    const fn new() -> Self {
        Self {
            compute: VecDeque::new(),
            screen: VecDeque::new(),
            early: VecDeque::new(),
            slow: VecDeque::new(),
            slow_now: 0,
            early_now: 0,
            requested: VecDeque::new(),
        }
    }

    /// Queues an unrequested pipeline or promotes one queued at creation.
    /// Returns whether it is new to the queue, or `None` if nothing changed.
    fn push(&mut self, p: &Arc<Pending>, priority: u8) -> Option<bool> {
        self.push_as(p, priority, slow_limit() != usize::MAX && super::library::slow(&p.key))
    }

    fn push_as(&mut self, p: &Arc<Pending>, priority: u8, slow: bool) -> Option<bool> {
        let prev = p.queue_state.load(Ordering::Relaxed);
        if prev >= priority {
            return None;
        }
        p.queue_state.store(priority, Ordering::Relaxed);
        if priority == REQUESTED && p.compute && !compute_budget().is_zero() {
            self.compute.push_back(p.clone());
        } else if priority == REQUESTED && priority_screen(p) {
            self.screen.push_back(p.clone());
        } else if priority == REQUESTED {
            self.requested.push_back(p.clone());
        } else if slow {
            self.slow.push_back(p.clone());
        } else {
            self.early.push_back(p.clone());
        }
        Some(prev == NOT_QUEUED)
    }

    #[cfg(test)]
    fn pop(&mut self, screens_only: bool, slow_limit: usize) -> Option<Arc<Pending>> {
        self.pop_bounded(screens_only, slow_limit, usize::MAX)
    }

    fn pop_bounded(&mut self, screens_only: bool, slow_limit: usize, early_limit: usize) -> Option<Arc<Pending>> {
        // An early entry can have been promoted and claimed already.
        let unclaimed = |list: &mut VecDeque<Arc<Pending>>| {
            std::iter::from_fn(|| list.pop_front()).find(|p| p.queue_state.load(Ordering::Relaxed) == EARLY)
        };
        let mut p = self.compute.pop_front().or_else(|| self.screen.pop_front());
        if p.is_none() && !screens_only {
            p = self.requested.pop_front();
            if p.is_none() && self.early_now < early_limit {
                p = unclaimed(&mut self.early);
                if p.is_none() && self.slow_now < slow_limit {
                    p = unclaimed(&mut self.slow);
                    if let Some(p) = &p {
                        p.was_slow.store(true, Ordering::Relaxed);
                        self.slow_now += 1;
                    }
                }
                if let Some(p) = &p {
                    p.was_early.store(true, Ordering::Relaxed);
                    self.early_now += 1;
                }
            }
        }
        let p = p?;
        p.queue_state.store(MAKING, Ordering::Relaxed);
        Some(p)
    }

    fn release_claim(&mut self, p: &Pending) -> bool {
        let slow = p.was_slow.swap(false, Ordering::Relaxed);
        let early = p.was_early.swap(false, Ordering::Relaxed);
        if slow { self.slow_now = self.slow_now.saturating_sub(1); }
        if early { self.early_now = self.early_now.saturating_sub(1); }
        slow || early
    }
}

static QUEUE: Mutex<Queue> = Mutex::new(Queue::new());
/// Separate condvars for general workers vs screen/compute-only workers so
/// pushing a regular graphics pipeline never spuriously wakes `screens_only`
/// workers, and each push wakes only one worker instead of a thundering herd.
static AVAILABLE_ANY: Condvar = Condvar::new();
static AVAILABLE_SCREEN: Condvar = Condvar::new();

/// Start or promote work for a draw without waiting behind the entire early
/// list. Queue changes and worker claims happen under the same lock.
fn start(p: &Arc<Pending>, priority: u8) {
    if p.queue_state.load(Ordering::Relaxed) >= priority {
        return;
    }
    if !workers() {
        if p.queue_state.swap(MAKING, Ordering::Relaxed) == NOT_QUEUED {
            p.make();
        }
        return;
    }
    let is_screen = priority == REQUESTED
        && (priority_screen(p) || (p.compute && !compute_budget().is_zero()));
    let mut queue = QUEUE.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(new) = queue.push(p, priority) {
        if new {
            PEAK.fetch_max(WAITING.fetch_add(1, Ordering::Relaxed) + 1, Ordering::Relaxed);
        }
        if is_screen {
            AVAILABLE_SCREEN.notify_one();
            AVAILABLE_ANY.notify_one();
        } else {
            AVAILABLE_ANY.notify_one();
        }
    }
}

/// Workers that make requested compute and screen passes alone, besides the
/// general workers (idle at 0% CPU when the compute/screen queues are empty,
/// and parallelize bursts of new compute shaders immediately on arrival).
const SCREEN_WORKERS: usize = 4;

fn release_claim(p: &Pending) {
    if p.was_early.load(Ordering::Relaxed) || p.was_slow.load(Ordering::Relaxed) {
        let mut queue = QUEUE.lock().unwrap_or_else(|e| e.into_inner());
        if queue.release_claim(p) { AVAILABLE_ANY.notify_one(); }
    }
}

// Reserve general workers for actual title requests, not speculative
// prewarm. A single worker must still be able to make early progress.
fn early_worker_limit(workers: usize, reserve: usize) -> usize {
    workers.saturating_sub(reserve).max(1)
}

fn early_limit() -> usize {
    static LIMIT: OnceLock<usize> = OnceLock::new();
    *LIMIT.get_or_init(|| {
        let reserve = std::env::var("VICTORY_PIPELINE_RESERVE_WORKERS").ok()
            .and_then(|s| s.trim().parse::<usize>().ok()).unwrap_or(2);
        early_worker_limit(configured_workers(), reserve)
    })
}

fn next(screens_only: bool) -> Arc<Pending> {
    let mut queue = QUEUE.lock().unwrap_or_else(|e| e.into_inner());
    let cond = if screens_only { &AVAILABLE_SCREEN } else { &AVAILABLE_ANY };
    loop {
        if let Some(p) = queue.pop_bounded(screens_only, slow_limit(), early_limit()) {
            return p;
        }
        queue = cond.wait(queue).unwrap_or_else(|e| e.into_inner());
    }
}

/// How many workers make pipelines: `asked` (`VICTORY_PIPELINE_WORKERS`, 1 to
/// 64), else two thirds of the logical processors, 2 to 16. They run below the
/// title's own threads, and a cold cache queues hundreds at once.
fn worker_count(asked: Option<usize>, processors: usize) -> usize {
    match asked {
        Some(n) => n.clamp(1, 64),
        None => (processors * 2 / 3).clamp(2, 16),
    }
}

fn configured_workers() -> usize {
    static COUNT: OnceLock<usize> = OnceLock::new();
    *COUNT.get_or_init(|| worker_count(
        std::env::var("VICTORY_PIPELINE_WORKERS").ok().and_then(|v| v.trim().parse().ok()),
        std::thread::available_parallelism().map_or(2, |n| n.get()),
    ))
}

/// Starts the workers ([`worker_count`]) on first use.
fn workers() -> bool {
    static RUNNING: OnceLock<bool> = OnceLock::new();
    *RUNNING.get_or_init(|| {
        let mut running = false;
        let workers = configured_workers();
        let screens = if screens_first() {
            std::env::var("VICTORY_PIPELINE_SCREEN_WORKERS").ok()
                .and_then(|s| s.trim().parse::<usize>().ok())
                .unwrap_or(SCREEN_WORKERS).min(SCREEN_WORKERS)
        } else { 0 };
        tracing::info!(workers, screens, early_limit = early_limit(), "pipeline workers");
        guard_start();
        for _ in 0..workers {
            running |= spawn_worker(false);
        }
        // A screen-only pool cannot service normal graphics requests.
        if running {
            for _ in 0..screens { let _ = spawn_worker(true); }
        }
        running
    })
}

/// Starts one worker: one for passes over the screen alone, or one of the
/// others.
fn spawn_worker(screens_only: bool) -> bool {
    let slot = NEXT_SLOT.fetch_add(1, Ordering::Relaxed);
    let spawned = std::thread::Builder::new()
        .name(format!("victory-pipelines-{slot}"))
        .spawn(move || {
            WORKER_SLOT.set(slot);
            // Below the title's own threads (loading, recording),
            // and the streaming one, which is below normal itself
            // (`VICTORY_PIPELINE_LOWEST=0`: level with it, as before).
            let lowest = !screens_only && std::env::var_os("VICTORY_PIPELINE_LOWEST").is_none_or(|v| v != "0");
            // SAFETY: a plain call on our own thread.
            unsafe {
                use windows::Win32::System::Threading::*;
                let priority = if lowest { THREAD_PRIORITY_LOWEST } else { THREAD_PRIORITY_BELOW_NORMAL };
                let _ = SetThreadPriority(GetCurrentThread(), priority);
            }
            loop {
                let p = next(screens_only);
                {
                    // (If the compiler crashes in here this thread never
                    // returns: `lost` does what follows for it.)
                    let _compile = Compile::begin(slot, &p, screens_only);
                    p.make();
                }
                release_claim(&p);
                if WAITING.fetch_sub(1, Ordering::Relaxed) == 1 {
                    drained();
                } else {
                    super::library::request_save();
                }
            }
        });
    if let Err(e) = spawned {
        tracing::warn!(error = %e, "no pipeline worker");
        false
    } else {
        true
    }
}

/// The most pipelines waiting at once since the workers last ran out.
static PEAK: AtomicU64 = AtomicU64::new(0);

/// The workers ran out of work: logged after a batch of 10 or more, and
/// the cache saved (at most every 20 s).
fn drained() {
    use super::library::{EARLY, LOADED, MADE};
    if PEAK.swap(0, Ordering::Relaxed) >= 10 {
        tracing::info!(
            made = MADE.load(Ordering::Relaxed),
            loaded = LOADED.load(Ordering::Relaxed),
            started_early = EARLY.load(Ordering::Relaxed),
            slow_this_run = super::library::SLOW_NOW.load(Ordering::Relaxed),
            "host pipelines all made"
        );
    }
    super::library::request_save();
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A waiter of an older frame takes from the newer frame's budget: it
    /// neither resets it nor goes without a wait.
    #[test]
    fn lasting_pipeline_budget_protects_known_luts_without_changing_ordinary_waits() {
        for hash in ["c0a7fe77b1862e10", "fcee612943c008e0", "a467d848ace5810d", "2a0d503ba0532798"] {
            assert!(lasting_shader("pixel", hash));
            assert!(!lasting_shader("vertex", hash));
        }
        assert!(lasting_shader("compute", "61e54e90adccaf6a"));
        assert!(!lasting_shader("pixel", "61e54e90adccaf6a"));
        assert!(!lasting_shader("pixel", "unknown"));
        let full = Duration::from_secs(5);
        let spent = Duration::from_secs(6);
        assert_eq!(critical_wait_left(full, spent, Some(Duration::from_millis(10)), true), full);
        assert_eq!(critical_wait_left(full, spent, None, false), Duration::ZERO);
        assert_eq!(critical_wait_left(full, Duration::ZERO, Some(Duration::from_millis(10)), false), Duration::from_millis(10));
    }

    #[test]
    fn a_graphics_wait_slice_never_extends_the_frame_budget() {
        let ms = Duration::from_millis;
        assert_eq!(wait_left(ms(50), ms(10), Some(ms(8))), ms(8));
        assert_eq!(wait_left(ms(50), ms(47), Some(ms(8))), ms(3));
        assert_eq!(wait_left(ms(50), ms(51), Some(ms(8))), Duration::ZERO);
        assert_eq!(wait_left(ms(50), ms(10), None), ms(40));
    }

    #[test]
    fn a_stale_waiter_takes_from_the_newer_frames_budget() {
        assert_eq!(charged_frame(u64::MAX, 7), 7);
        assert_eq!(charged_frame(7, 7), 7);
        assert_eq!(charged_frame(7, 8), 8);
        assert_eq!(charged_frame(8, 7), 8);
        assert_eq!(charged_frame(0, 0), 0);
    }

    #[test]
    fn worker_count_follows_the_processors_and_the_switch() {
        assert_eq!(worker_count(None, 1), 2);
        assert_eq!(worker_count(None, 24), 16);
        assert_eq!(worker_count(None, 64), 16);
        assert_eq!(worker_count(Some(0), 24), 1);
        assert_eq!(worker_count(Some(20), 24), 20);
    }

    /// A first use queues the pipeline and, within the budget, gets the
    /// worker's answer (here: no host pipeline for no shaders).
    #[test]
    fn first_use_is_made_by_a_worker() {
        let p = Arc::new(Pending::new(Vec::new(), None));
        assert!(ready(&p).is_none());
        assert_ne!(p.queue_state.load(Ordering::Relaxed), NOT_QUEUED);
        let started = Instant::now();
        while p.made.get().is_none() && started.elapsed() < Duration::from_secs(10) {
            std::thread::yield_now();
        }
        assert!(matches!(p.made.get(), Some(None)));
    }

    /// A pipeline the compiler crashed on is not made again: no compile.
    #[test]
    fn a_pipeline_on_the_bad_list_is_not_compiled() {
        let mut p = Pending::new(Vec::new(), None);
        p.key = "bad-pipeline-test".to_owned();
        bad_keys(|keys| keys.insert(p.key.clone()));
        let before = SKIPPED_BAD.load(Ordering::Relaxed);
        p.make();
        assert!(matches!(p.made.get(), Some(None)));
        assert!(SKIPPED_BAD.load(Ordering::Relaxed) > before);
    }

    #[test]
    fn pending_pipeline_is_recorded_for_the_next_launch() {
        let mut p = Pending::new(Vec::new(), None);
        p.key = "pending-pipeline-test".to_owned();
        // Simulate a worker that has taken the job but cannot finish it yet.
        p.queue_state.store(MAKING, Ordering::Relaxed);
        let p = Arc::new(p);

        assert!(!super::super::library::wanted_early(&p.key));
        assert!(ready(&p).is_none());
        assert!(p.made.get().is_none());
        assert!(super::super::library::wanted_early(&p.key));
    }

    #[test]
    fn speculative_pipeline_workers_reserve_capacity_for_live_requests() {
        assert_eq!(early_worker_limit(8, 2), 6);
        assert_eq!(early_worker_limit(1, 2), 1);
        assert_eq!(early_worker_limit(8, 0), 8);
        let new = || Arc::new(Pending::new(Vec::new(), None));
        let (a, b, live) = (new(), new(), new());
        let mut queue = Queue::new();
        queue.push_as(&a, EARLY, false);
        queue.push_as(&b, EARLY, false);
        assert!(Arc::ptr_eq(&queue.pop_bounded(false, 1, 1).unwrap(), &a));
        assert!(queue.pop_bounded(false, 1, 1).is_none());
        queue.push_as(&live, REQUESTED, false);
        assert!(Arc::ptr_eq(&queue.pop_bounded(false, 1, 1).unwrap(), &live));
        assert!(!queue.release_claim(&live));
        assert!(queue.release_claim(&a));
        assert!(!queue.release_claim(&a));
        assert!(Arc::ptr_eq(&queue.pop_bounded(false, 1, 1).unwrap(), &b));
    }

    #[test]
    fn draws_promote_early_pipelines_without_claiming_them_twice() {
        let earlier = Arc::new(Pending::new(Vec::new(), None));
        let promoted = Arc::new(Pending::new(Vec::new(), None));
        let requested = Arc::new(Pending::new(Vec::new(), None));
        let mut queue = Queue::new();

        assert_eq!(queue.push(&earlier, EARLY), Some(true));
        assert_eq!(queue.push(&promoted, EARLY), Some(true));
        assert_eq!(queue.push(&requested, REQUESTED), Some(true));
        assert_eq!(queue.push(&promoted, REQUESTED), Some(false));
        assert_eq!(queue.push(&promoted, REQUESTED), None);

        assert!(Arc::ptr_eq(&queue.pop(false, 1).unwrap(), &requested));
        assert!(Arc::ptr_eq(&queue.pop(false, 1).unwrap(), &promoted));
        assert_eq!(queue.push(&promoted, REQUESTED), None);
        assert!(Arc::ptr_eq(&queue.pop(false, 1).unwrap(), &earlier));
        assert!(queue.pop(false, 1).is_none());
    }

    #[test]
    fn pipelines_known_to_take_long_leave_workers_for_the_others() {
        let new = || Arc::new(Pending::new(Vec::new(), None));
        let (long, longer, asked, quick) = (new(), new(), new(), new());
        let mut queue = Queue::new();
        for p in [&long, &longer, &asked] {
            assert_eq!(queue.push_as(p, EARLY, true), Some(true));
        }
        assert_eq!(queue.push_as(&quick, EARLY, false), Some(true));
        // The quick one first, then one long one at a time; one a draw asks
        // for waits for nobody.
        assert!(Arc::ptr_eq(&queue.pop(false, 1).unwrap(), &quick));
        assert!(Arc::ptr_eq(&queue.pop(false, 1).unwrap(), &long));
        assert!(queue.pop(false, 1).is_none());
        assert_eq!(queue.push_as(&asked, REQUESTED, true), Some(false));
        assert!(Arc::ptr_eq(&queue.pop(false, 1).unwrap(), &asked));
        assert!(!asked.was_slow.load(Ordering::Relaxed));
        assert!(queue.pop(false, 1).is_none());
        queue.slow_now -= 1;
        assert!(Arc::ptr_eq(&queue.pop(false, 1).unwrap(), &longer));
        assert!(queue.pop(false, 1).is_none());
    }

    /// Passes over the screen go before all others, and workers of their own
    /// take nothing else.
    #[test]
    fn passes_over_the_screen_go_first() {
        let of = |screen| {
            let mut p = Pending::new(Vec::new(), None);
            p.screen = screen;
            Arc::new(p)
        };
        let (world, screen) = (of(false), of(true));
        let mut queue = Queue::new();
        assert_eq!(queue.push(&world, REQUESTED), Some(true));
        assert_eq!(queue.push(&screen, REQUESTED), Some(true));
        assert!(Arc::ptr_eq(&queue.pop(true, 1).unwrap(), &screen));
        assert!(queue.pop(true, 1).is_none());
        assert!(Arc::ptr_eq(&queue.pop(false, 1).unwrap(), &world));
    }
}
