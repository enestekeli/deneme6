//! Native compatibility workaround for the known no-output mixer lock leak.
//! Reference: gamingwithhomie/larp #211. Only build identity, RVAs and
//! short validation signatures are stored; the user's executable is untouched.

const BUILD: &str = "b99f876b74d4a77f03af5f878223b27bd647b5c35a79d5decd9f716504239e93";
const BRANCH: usize = 0x526_7747;
const EXIT: usize = 0x526_7C7F;
const OLD: [u8; 6] = [0x0F, 0x84, 0xAE, 0x05, 0x00, 0x00];
const EXIT_SIGNATURE: [u8; 30] = [
    0x48, 0x89, 0xF9, 0x48, 0x81, 0xC4, 0x68, 0x04, 0x00, 0x00, 0x5B, 0x5D, 0x5F, 0x5E, 0x41, 0x5C, 0x41, 0x5D,
    0x41, 0x5E, 0x41, 0x5F, 0xC5, 0xF8, 0x77, 0xE9, 0x13, 0x5E, 0xB3, 0xFF,
];

fn replacement(branch: usize, exit: usize) -> Option<[u8; 6]> {
    let next = i64::try_from(branch.checked_add(6)?).ok()?;
    let offset = i64::try_from(exit).ok()?.checked_sub(next)?;
    let mut code = [0x0F, 0x84, 0, 0, 0, 0];
    code[2..].copy_from_slice(&i32::try_from(offset).ok()?.to_le_bytes());
    Some(code)
}

fn eligible(hash: &str, size: usize) -> bool {
    hash.eq_ignore_ascii_case(BUILD)
        && BRANCH.checked_add(OLD.len()).is_some_and(|end| end <= size)
        && EXIT.checked_add(EXIT_SIGNATURE.len()).is_some_and(|end| end <= size)
}

fn signatures_match(branch: &[u8], exit: &[u8]) -> bool {
    branch == OLD && exit == EXIT_SIGNATURE
}

/// Applies the compatibility patch only on the exact known executable build,
/// before any guest code runs. A refused signature leaves the image alone.
///
/// # Safety
/// `base` and `size` describe the loaded image of `hash`; its code is
/// readable, stays mapped, and no guest code is executing yet.
#[cfg(windows)]
pub unsafe fn apply(hash: &str, base: usize, size: usize) {
    if std::env::var_os("VICTORY_AUDIO_MIX_UNLOCK").is_some_and(|v| v == "0")
        || !eligible(hash, size)
    {
        return;
    }
    use windows_sys::Win32::System::Diagnostics::Debug::FlushInstructionCache;
    use windows_sys::Win32::System::Memory::{PAGE_EXECUTE_READWRITE, VirtualProtect};
    use windows_sys::Win32::System::Threading::GetCurrentProcess;

    let (Some(branch), Some(exit)) = (base.checked_add(BRANCH), base.checked_add(EXIT)) else {
        return;
    };
    // SAFETY: exact image, checked bounds, guest has not started.
    let matches = unsafe {
        signatures_match(
            std::slice::from_raw_parts(branch as *const u8, OLD.len()),
            std::slice::from_raw_parts(exit as *const u8, EXIT_SIGNATURE.len()),
        )
    };
    if !matches {
        tracing::warn!("audio mixer compatibility patch refused: signature mismatch");
        return;
    }
    let Some(code) = replacement(BRANCH, EXIT) else { return };
    let mut old = 0;
    // SAFETY: checked branch in the mapped image; no concurrent execution.
    unsafe {
        if VirtualProtect(branch as *const _, code.len(), PAGE_EXECUTE_READWRITE, &mut old) == 0 {
            tracing::warn!("audio mixer compatibility patch refused: protection");
            return;
        }
        std::ptr::copy_nonoverlapping(code.as_ptr(), branch as *mut u8, code.len());
        let mut ignored = 0;
        let restored = VirtualProtect(branch as *const _, code.len(), old, &mut ignored) != 0;
        let flushed = FlushInstructionCache(GetCurrentProcess(), branch as *const _, code.len()) != 0;
        if !restored || !flushed {
            tracing::warn!(restored, flushed, "audio mixer patch written; protection/cache confirmation failed");
        } else {
            tracing::info!("audio mixer compatibility: no-output exit releases its lock");
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn audio_mix_unlock_validates_build_and_both_signatures() {
        assert!(eligible(BUILD, EXIT + EXIT_SIGNATURE.len()));
        assert!(!eligible(BUILD, EXIT + EXIT_SIGNATURE.len() - 1));
        assert!(!eligible("unknown", usize::MAX));
        assert!(signatures_match(&OLD, &EXIT_SIGNATURE));
        let mut wrong = EXIT_SIGNATURE;
        wrong[0] ^= 1;
        assert!(!signatures_match(&OLD, &wrong));
        assert!(!signatures_match(&OLD[..5], &EXIT_SIGNATURE));
        let new = replacement(BRANCH, EXIT).unwrap();
        assert_eq!(new, [0x0F, 0x84, 0x32, 0x05, 0x00, 0x00]);
        assert!(replacement(0, usize::MAX).is_none());
    }
}
