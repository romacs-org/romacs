//! A process's memory in kilobytes, by the system's own measure: Linux's
//! proportional set size (`/proc/PID/smaps_rollup`), macOS's physical
//! footprint (`proc_pid_rusage`), the figure Activity Monitor and jetsam
//! use. None is no reading, because the process is gone or the system
//! refused; Some(0) is only ever a reading of zero.

/// PID's proportional set size.
#[cfg(target_os = "linux")]
pub(super) fn kilobytes(pid: i32) -> Option<u64> {
    pss(&std::fs::read_to_string(format!("/proc/{pid}/smaps_rollup")).ok()?)
}

/// The `Pss:` figure of a `smaps_rollup` listing.
#[cfg(any(target_os = "linux", test))]
fn pss(rollup: &str) -> Option<u64> {
    rollup.lines().find_map(|line| line.strip_prefix("Pss:")?.split_whitespace().next()?.parse().ok())
}

/// PID's physical footprint. It is not proportional: summed across forked
/// workers it can overstate what they hold together.
#[cfg(target_os = "macos")]
pub(super) fn kilobytes(pid: i32) -> Option<u64> {
    let mut usage = std::mem::MaybeUninit::<libc::rusage_info_v2>::zeroed();
    // UNSAFE(neither rustix nor a safe crate in Cargo.lock wraps proc_pid_rusage)
    // SAFETY: the RUSAGE_INFO_V2 flavor writes at most one rusage_info_v2,
    // which USAGE is and outlives the call. libc types the buffer as a
    // pointer to `rusage_info_t` (itself `*mut c_void`), so the struct's
    // address is passed through that type. The struct holds only integers,
    // so it is initialized once the call returns 0.
    let usage = unsafe {
        if libc::proc_pid_rusage(pid, libc::RUSAGE_INFO_V2, usage.as_mut_ptr().cast()) != 0 {
            return None;
        }
        usage.assume_init()
    };
    Some(usage.ri_phys_footprint / 1024)
}

#[cfg(test)]
mod tests {
    use super::{kilobytes, pss};

    #[test]
    fn pss_reads_the_pss_line_and_keeps_zero() {
        assert_eq!(pss("Rss:  900 kB\nPss:  812 kB\nPss_Anon: 3 kB\n"), Some(812));
        assert_eq!(pss("Rss: 0 kB\nPss: 0 kB\n"), Some(0));
        assert_eq!(pss("Rss: 900 kB\n"), None);
        assert_eq!(pss(""), None);
    }

    #[test]
    fn a_live_process_measures_and_a_reaped_one_does_not() {
        let own = i32::try_from(std::process::id()).expect("pid fits i32");
        assert!(kilobytes(own).is_some_and(|kb| kb > 0), "own footprint {:?}", kilobytes(own));
        let mut child = std::process::Command::new("true").spawn().expect("spawn true");
        let pid = i32::try_from(child.id()).expect("pid fits i32");
        child.wait().expect("reap true");
        assert_eq!(kilobytes(pid), None);
    }
}
