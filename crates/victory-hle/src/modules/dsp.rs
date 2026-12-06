//! The console's audio DSP (`chad.dll`): streams that convolve blocks of
//! float samples with an impulse response (reverb), or run other block
//! transforms, on a coprocessor.
//!
//! A title connects once with a memory block for the DSP, activates
//! streams, and submits one command per block (gains, an input and an
//! output buffer). Activation hands back a status block whose second word is
//! the ticket of the last completed command and whose fourth is its result;
//! the title checks it one block later and treats a late command as an
//! overrun. Commands complete when submitted here.
//!
//! Experimental mono convolution uses the coprocessor's partitioned
//! response layout. An optional speaker-only approximation handles short-energy
//! impulse responses that have no supported convolver; room returns stay silent.
// Adapted from lobomfz/VIctory-xmem 11575d5 (GPL-3.0-or-later).
#![allow(non_snake_case)]
#![allow(clippy::not_unsafe_ptr_arg_deref)]

use std::ffi::c_void;
use std::collections::HashMap;
use std::sync::{Arc, Mutex, OnceLock};
mod convolve;

use super::xasync::E_INVALIDARG;
use super::xgameruntime::{HRESULT, S_OK};
use crate::{HleModule, hle_export};

const E_POINTER: HRESULT = 0x8000_4003_u32 as i32;
const E_OUTOFMEMORY: HRESULT = 0x8007_000E_u32 as i32;

const CONVOLUTION: u32 = 1;
/// Option bits that need a stereo stream, and one convolution refuses.
const STEREO_OPTIONS: u32 = 2 | 8;
const NOT_FOR_CONVOLUTION: u32 = 4;

pub struct Dsp {
    max_streams: u32,
    active: Mutex<u32>,
}

/// What activation describes.
#[repr(C, packed)]
pub struct StreamDesc {
    kind: u32,
    options: u32,
    frames: u32,
    channels: u32,
    ir_floats: u32,
    ir: *const f32,
}

/// The status block a stream's owner polls.
#[repr(C)]
pub struct Status {
    submitted: u32,
    completed: u32,
    reserved: u32,
    result: HRESULT,
}

pub struct Stream {
    dsp: *mut Dsp,
    frames: u32,
    channels: u32,
    convolver: Option<Box<convolve::Convolver>>,
    speaker_pass: bool,
    status: Box<Status>,
}

/// One block of work.
#[repr(C)]
pub struct Command {
    gains: [f32; 2],
    input: *const f32,
    output: *mut f32,
    reserved: u64,
}

pub extern "system" fn XDspConnectWithMaximumStreamLimit(
    base: *mut c_void,
    base_length: u32,
    ir_seconds: u32,
    max_streams: u32,
    max_channels: u32,
    out: *mut *mut Dsp,
) -> HRESULT {
    if base.is_null()
        || !(0x1_0000..=0x1F40_0000).contains(&base_length)
        || ir_seconds > 0x80
        || max_streams > 0x100
        || max_channels > 2
    {
        return E_INVALIDARG;
    }
    if out.is_null() {
        return E_POINTER;
    }
    tracing::info!(
        base_length,
        ir_seconds,
        max_streams,
        max_channels,
        "audio DSP connected"
    );
    let dsp = Box::new(Dsp {
        max_streams,
        active: Mutex::new(0),
    });
    // SAFETY: checked non-null.
    unsafe { out.write(Box::into_raw(dsp)) };
    S_OK
}

pub extern "system" fn XDspDisconnect(dsp: *mut Dsp) -> HRESULT {
    if dsp.is_null() {
        return E_INVALIDARG;
    }
    // SAFETY: made by `XDspConnectWithMaximumStreamLimit`; disconnected
    // once, after its streams.
    drop(unsafe { Box::from_raw(dsp) });
    S_OK
}

fn valid(desc: &StreamDesc) -> bool {
    let (kind, options, frames, channels) = (desc.kind, desc.options, desc.frames, desc.channels);
    let shape = if kind == CONVOLUTION {
        (1..=2).contains(&channels)
            && matches!(frames, 0x200 | 0x400)
            && options & NOT_FOR_CONVOLUTION == 0
    } else {
        channels == 1 && matches!(frames, 0x200 | 0x400 | 0x800)
    };
    shape && (options & STEREO_OPTIONS == 0 || channels == 2)
}

type IrKey = (usize, usize, u64, u64);
type IrCache = HashMap<IrKey, convolve::Parts>;
static IR_CACHE: Mutex<Option<IrCache>> = Mutex::new(None);
const IR_CACHE_BYTES: usize = 16 << 20;
const IR_CACHE_ENTRIES: usize = 64;
const MAX_IR_FLOATS: usize = 1 << 18;

fn convolve_enabled() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| std::env::var_os("VICTORY_DSP_CONVOLVE").is_some_and(|v| v == "1"))
}

const SPEAKER_BLOCK: usize = 2048;
const SPEAKER_FOOTER: u32 = 0xFFFF_ACE1;
const SPEAKER_MAX_FLOATS: usize = 1 << 19;

fn speaker_share(data: &[f32]) -> Option<f64> {
    if !data.len().is_multiple_of(SPEAKER_BLOCK) || data.len() > SPEAKER_MAX_FLOATS {
        return None;
    }
    let mut blocks = data.chunks_exact(SPEAKER_BLOCK);
    if blocks.clone().last().is_some_and(|b| b[0].to_bits() == SPEAKER_FOOTER) {
        let _ = blocks.next_back();
    }
    let (mut early, mut total) = (0.0f64, 0.0f64);
    for (i, b) in blocks.enumerate() {
        let energy: f64 = b.iter().map(|&x| f64::from(x).powi(2)).sum();
        total += energy;
        if i < 3 { early += energy; }
    }
    (total.is_finite() && total > 0.0).then(|| early / total)
}

/// Read only whole bounded responses, and only for the opt-in fallback.
fn speaker_fallback(desc: &StreamDesc) -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    if !*ON.get_or_init(|| std::env::var_os("VICTORY_DSP_SPEAKER_FILTER").is_some_and(|v| v == "1")) {
        return false;
    }
    let (kind, ir, n) = (desc.kind, desc.ir, desc.ir_floats as usize);
    if kind != CONVOLUTION || ir.is_null() || !(ir as usize).is_multiple_of(align_of::<f32>())
        || n == 0 || n > SPEAKER_MAX_FLOATS || !n.is_multiple_of(SPEAKER_BLOCK)
    { return false; }
    // SAFETY: activation's guest IR buffer is readable for the described length.
    let share = speaker_share(unsafe { std::slice::from_raw_parts(ir, n) });
    let pass = share.is_some_and(|v| v >= 0.98);
    tracing::debug!(n, share, pass, "audio DSP speaker response");
    pass
}

fn speaker_sample(value: f32) -> f32 {
    if value.is_finite() { (value * 5.0).clamp(-1.0, 1.0) } else { 0.0 }
}

fn parts_bytes(parts: &convolve::Parts) -> usize {
    parts.iter().map(|(re, im)| (re.len() + im.len()) * size_of::<f32>()).sum()
}

/// Cache only immutable spectra, not each stream's mutable overlap state.
fn convolver(desc: &StreamDesc) -> Option<Box<convolve::Convolver>> {
    if !convolve_enabled() { return None; }
    let (kind, frames, channels, floats, ir) =
        (desc.kind, desc.frames, desc.channels, desc.ir_floats as usize, desc.ir);
    if kind != CONVOLUTION || channels != 1 || ir.is_null()
        || !(ir as usize).is_multiple_of(align_of::<f32>())
        || floats == 0 || floats > MAX_IR_FLOATS {
        return None;
    }
    // SAFETY: the guest's activation description names its readable IR.
    let data = unsafe { std::slice::from_raw_parts(ir, floats) };
    let block = frames as usize;
    let key = convolve::layout_key(data, block)?;
    let fft = convolve::Fft::shared(2 * block);
    let cached = {
        let cache = IR_CACHE.lock().unwrap_or_else(|e| e.into_inner());
        cache.as_ref().and_then(|map| map.get(&key).cloned())
    };
    let parts = if let Some(parts) = cached {
        parts
    } else {
        // Keep FFT work outside the global cache lock.
        let response = convolve::response(data, block, &fft)?;
        let parts = convolve::prepare_parts(&response, block, &fft);
        let mut cache = IR_CACHE.lock().unwrap_or_else(|e| e.into_inner());
        let map = cache.get_or_insert_with(HashMap::new);
        if let Some(existing) = map.get(&key) {
            Arc::clone(existing)
        } else {
            let used: usize = map.values().map(parts_bytes).sum();
            if map.len() < IR_CACHE_ENTRIES && parts_bytes(&parts) <= IR_CACHE_BYTES.saturating_sub(used) {
                map.insert(key, Arc::clone(&parts));
            }
            parts
        }
    };
    let convolver = convolve::Convolver::from_parts(parts, block, fft);
    tracing::debug!(frames, floats, partitions = convolver.partitions(), "audio DSP convolution");
    Some(Box::new(convolver))
}

pub extern "system" fn XDspActivate(
    dsp: *mut Dsp,
    desc: *const StreamDesc,
    status: *mut *const Status,
    stream: *mut *mut Stream,
) -> HRESULT {
    if status.is_null() || stream.is_null() {
        return E_POINTER;
    }
    if dsp.is_null() || desc.is_null() {
        return E_INVALIDARG;
    }
    // SAFETY: checked non-null; the title passes its description.
    let desc = unsafe { &*desc };
    if !valid(desc) {
        return E_INVALIDARG;
    }
    let (kind, options, frames, channels) = (desc.kind, desc.options, desc.frames, desc.channels);
    tracing::debug!(
        kind,
        options,
        frames,
        channels,
        "audio DSP stream activated"
    );
    {
        // SAFETY: a connection from `XDspConnectWithMaximumStreamLimit`.
        let dsp = unsafe { &*dsp };
        let mut active = dsp.active.lock().unwrap_or_else(|e| e.into_inner());
        if *active >= dsp.max_streams {
            return E_OUTOFMEMORY;
        }
        *active += 1;
    }
    let convolver = convolver(desc);
    let speaker_pass = convolver.is_none() && speaker_fallback(desc);
    let new = Box::new(Stream {
        dsp,
        frames: desc.frames,
        channels: desc.channels,
        convolver,
        speaker_pass,
        status: Box::new(Status {
            submitted: 0,
            completed: 0,
            reserved: 0,
            result: S_OK,
        }),
    });
    // SAFETY: checked non-null.
    unsafe {
        status.write(&*new.status);
        stream.write(Box::into_raw(new));
    }
    S_OK
}

pub extern "system" fn XDspDeactivate(stream: *mut Stream) -> HRESULT {
    if stream.is_null() {
        return E_INVALIDARG;
    }
    // SAFETY: made by `XDspActivate`; deactivated once.
    let stream = unsafe { Box::from_raw(stream) };
    // SAFETY: the connection outlives its streams.
    let dsp = unsafe { &*stream.dsp };
    *dsp.active.lock().unwrap_or_else(|e| e.into_inner()) -= 1;
    S_OK
}

/// Completes one block using convolution, speaker approximation, or silence.
pub extern "system" fn XDspSubmitCommand(
    stream: *mut Stream,
    command: *const Command,
    ticket: *mut u32,
) -> HRESULT {
    if stream.is_null() || command.is_null() {
        return E_INVALIDARG;
    }
    // SAFETY: a stream from `XDspActivate`, the title's command.
    let (stream, command) = unsafe { (&mut *stream, &*command) };
    if !command.output.is_null() {
        let samples = (stream.frames * stream.channels) as usize;
        if let Some(convolver) = stream.convolver.as_mut() {
            // Stage into reusable memory first; input and output may alias.
            let input = convolver.input_buf();
            if command.input.is_null() {
                input.fill(0.0);
            } else {
                // SAFETY: one mono block; the input borrow ends before output.
                input.copy_from_slice(unsafe { std::slice::from_raw_parts(command.input, samples) });
            }
            let output = unsafe { std::slice::from_raw_parts_mut(command.output, samples) };
            convolver.process_buffered(output);
        } else if stream.speaker_pass && !command.input.is_null() {
            // SAFETY: guest buffers hold a block; copy supports overlapping buffers.
            unsafe {
                std::ptr::copy(command.input, command.output, samples);
                for sample in std::slice::from_raw_parts_mut(command.output, samples) {
                    *sample = speaker_sample(*sample);
                }
            }
        } else {
            // SAFETY: the title's output buffer holds one block.
            unsafe { std::ptr::write_bytes(command.output, 0, samples) };
        }
    }
    let status = &mut *stream.status;
    let next = status.submitted.wrapping_add(1);
    // SAFETY: the status block is read by title code on other threads.
    unsafe {
        std::ptr::write_volatile(&mut status.submitted, next);
        std::ptr::write_volatile(&mut status.result, S_OK);
        std::ptr::write_volatile(&mut status.completed, next);
    }
    if !ticket.is_null() {
        // SAFETY: optional out parameter.
        unsafe { ticket.write(next) };
    }
    S_OK
}

pub(crate) fn module() -> HleModule {
    HleModule {
        name: "dsp",
        dlls: &["chad.dll"],
        exports: vec![
            hle_export!(XDspConnectWithMaximumStreamLimit),
            hle_export!(XDspDisconnect),
            hle_export!(XDspActivate),
            hle_export!(XDspDeactivate),
            hle_export!(XDspSubmitCommand),
        ],
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn speaker_filter_distinguishes_rooms_and_rejects_bad_responses() {
        let mut data = vec![0.0f32; 8 * SPEAKER_BLOCK];
        data[..SPEAKER_BLOCK].fill(1.0);
        data[7 * SPEAKER_BLOCK] = f32::from_bits(SPEAKER_FOOTER);
        assert_eq!(speaker_share(&data), Some(1.0));
        data[4 * SPEAKER_BLOCK..5 * SPEAKER_BLOCK].fill(1.0);
        assert_eq!(speaker_share(&data), Some(0.5));
        data[0] = f32::NAN;
        assert_eq!(speaker_share(&data), None);
        assert_eq!(speaker_share(&[1.0]), None);
        assert_eq!(speaker_share(&vec![0.0; SPEAKER_BLOCK]), None);
        assert_eq!(speaker_sample(0.1), 0.5);
        assert_eq!(speaker_sample(0.5), 1.0);
        assert_eq!(speaker_sample(-0.5), -1.0);
        assert_eq!(speaker_sample(f32::NAN), 0.0);
    }

    #[test]
    fn convolution_stream_as_the_title_drives_it() {
        let mut base = vec![0u8; 0x10_0000];
        let mut dsp = std::ptr::null_mut();
        assert_eq!(
            XDspConnectWithMaximumStreamLimit(
                base.as_mut_ptr().cast(),
                0x10_0000,
                24,
                0x80,
                1,
                &mut dsp
            ),
            S_OK
        );
        let ir = vec![0f32; 0x800];
        // Stereo convolution with option 2, as the title asks for.
        let desc = StreamDesc {
            kind: CONVOLUTION,
            options: 2,
            frames: 0x400,
            channels: 2,
            ir_floats: 0x800,
            ir: ir.as_ptr(),
        };
        let (mut status, mut stream) = (std::ptr::null(), std::ptr::null_mut());
        assert_eq!(XDspActivate(dsp, &desc, &mut status, &mut stream), S_OK);
        let mut output = vec![1f32; 0x800];
        let input = vec![0.5f32; 0x800];
        let command = Command {
            gains: [1.0, 1.0],
            input: input.as_ptr(),
            output: output.as_mut_ptr(),
            reserved: 0,
        };
        let mut ticket = 0;
        assert_eq!(XDspSubmitCommand(stream, &command, &mut ticket), S_OK);
        // SAFETY: the stream's status block.
        let (completed, result) = unsafe { ((*status).completed, (*status).result) };
        assert_eq!((completed, result), (ticket, S_OK));
        assert!(output.iter().all(|&s| s == 0.0));
        assert_eq!(XDspDeactivate(stream), S_OK);

        // Mono streams refuse stereo options; transforms are mono only.
        let bad = StreamDesc {
            channels: 1,
            ..desc
        };
        assert_eq!(
            XDspActivate(dsp, &bad, &mut status, &mut stream),
            E_INVALIDARG
        );
        let transform = StreamDesc {
            kind: 2,
            options: 0,
            channels: 1,
            ir_floats: 0,
            ir: std::ptr::null(),
            ..desc
        };
        assert_eq!(
            XDspActivate(dsp, &transform, &mut status, &mut stream),
            S_OK
        );
        assert_eq!(XDspDeactivate(stream), S_OK);
        assert_eq!(XDspDisconnect(dsp), S_OK);
    }
}
