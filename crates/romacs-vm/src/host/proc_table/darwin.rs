//! macOS's process table: the kernel's records of a process as sysdep.c's
//! Darwin branch reads them for `process-attributes`, and the list of every
//! process for `list-system-processes`. Where GNU asks sysctl for a `kinfo_proc`,
//! this asks `proc_pidinfo` for the BSD record that holds the same fields,
//! as the libc crate declares no `kinfo_proc`.
//!
//! No crate in Cargo.lock wraps libproc, `proc_pid_rusage` or the
//! `KERN_PROCARGS2` sysctl, and the libc crate declares no `devname_r` and
//! only a deprecated `mach_timebase_info`: each call is one small wrapper
//! here, over a local the call fills.
use super::{Attribute, Attributes, counter, integer, owner_attributes};
use crate::host::sys;
use romacs_keeper::bsd_info;
use std::ffi::c_int;
use std::io;

/// What macOS records of a process, as GNU's Darwin reader takes it.
struct ProcessRecord {
    euid: u32,
    egid: u32,
    /// The executable's file name, else the kernel's short command name.
    comm: Vec<u8>,
    /// R, S, Z, T or I; empty for a state GNU names none of.
    state: Vec<u8>,
    ppid: i64,
    pgrp: i64,
    tpgid: i64,
    /// The controlling terminal's device name, if it has one.
    ttname: Option<Vec<u8>>,
    nice: i64,
    /// The start, in nanoseconds since the epoch.
    start: i128,
    usage: Option<Usage>,
    task: Option<Task>,
    /// The command line, its arguments joined by spaces.
    args: Option<Vec<u8>>,
}

/// A process's CPU times, in nanoseconds, and its page-ins.
struct Usage {
    user: i128,
    system: i128,
    pageins: u64,
}

/// A process's memory, in bytes, its threads, and the machine's memory.
struct Task {
    virtual_size: u64,
    resident_size: u64,
    threads: i64,
    /// `hw.memsize`, if it answers.
    physical_memory: Option<u64>,
}

/// `<mach/mach_time.h>`'s `mach_timebase_info_data_t`: Mach time units are
/// NUMER/DENOM nanoseconds.
#[repr(C)]
struct Timebase {
    numer: u32,
    denom: u32,
}

// UNSAFE(the libc crate declares no devname_r, and mach_timebase_info only deprecated)
// SAFETY: these are the C library's own prototypes (stdlib.h,
// mach/mach_time.h): devname_r takes a device, a file type and a buffer
// with its length; mach_timebase_info fills one Timebase.
unsafe extern "C" {
    fn devname_r(dev: libc::dev_t, kind: libc::mode_t, buf: *mut libc::c_char, len: c_int) -> *mut libc::c_char;
    fn mach_timebase_info(info: *mut Timebase) -> libc::kern_return_t;
}

/// `proc_listallpids(3)`: every process's id, in the kernel's order.
///
/// # Errors
/// What `proc_listallpids` reports when it cannot count the processes.
// HOST(pure): a query of the kernel's process table
pub fn process_ids() -> io::Result<Vec<i32>> {
    // UNSAFE(no crate wraps libproc: proc_listallpids is the C library's)
    // SAFETY: a null buffer of no bytes asks only for the count, writing nothing.
    let count = unsafe { libc::proc_listallpids(std::ptr::null_mut(), 0) };
    let count = usize::try_from(count).map_err(|_| io::Error::last_os_error())?;
    // Room for processes made since the count.
    let mut pids = vec![0_i32; count + 64];
    let bytes = c_int::try_from(pids.len() * size_of::<i32>()).unwrap_or(c_int::MAX);
    // UNSAFE(no crate wraps libproc: proc_listallpids is the C library's)
    // SAFETY: PIDS is BYTES bytes of i32s, which the call writes at most.
    let filled = unsafe { libc::proc_listallpids(pids.as_mut_ptr().cast(), bytes) };
    pids.truncate(usize::try_from(filled).map_err(|_| io::Error::last_os_error())?);
    Ok(pids)
}

/// PID's state letter, None for a state GNU names none of, and start,
/// in nanoseconds since the epoch: the cheap part of its record.
// HOST(pure): a query of the kernel's process table
#[must_use]
pub fn process_state(pid: i32) -> Option<(Option<u8>, i128)> {
    let bsd = bsd_info(pid)?;
    Some((state_letter(bsd.pbi_status), start_nanos(&bsd)))
}

/// What the kernel records of PID, in GNU's order: None when it has no such
/// process. NOW is asked once the process has answered.
// HOST(block): an account lookup can wait on NSS
pub(crate) fn process_attributes(pid: i32, now: fn() -> i128) -> Option<Attributes> {
    let record = process_record(pid)?;
    let mut attrs = owner_attributes(record.euid, record.egid);
    record_attributes(record, now(), &mut attrs);
    Some(attrs)
}

/// RECORD's attributes past its owner's, at NOW in nanoseconds since the
/// epoch: those the kernel would not tell are left out.
fn record_attributes(record: ProcessRecord, now: i128, attrs: &mut Attributes) {
    attrs.extend([
        ("comm", Attribute::Locale(record.comm)),
        ("state", Attribute::Text(record.state)),
        ("ppid", integer(record.ppid)),
        ("pgrp", integer(record.pgrp)),
    ]);
    attrs.extend(record.ttname.map(|name| ("ttname", Attribute::Text(name))));
    attrs.push(("tpgid", integer(record.tpgid)));
    time_attributes(record.usage.as_ref(), record.nice, record.start, now, attrs);
    if let Some(task) = record.task { task_attributes(&task, attrs); }
    attrs.extend(record.args.map(|args| ("args", Attribute::Locale(args))));
}

/// The CPU times and page-ins, the nice value, the start, the time since
/// it, and the CPU share over that time.
fn time_attributes(usage: Option<&Usage>, nice: i64, start: i128, now: i128, attrs: &mut Attributes) {
    let nanos = |ticks| Attribute::Time { ticks, hz: 1_000_000_000 };
    if let Some(usage) = usage {
        attrs.extend([
            ("utime", nanos(usage.user)),
            ("stime", nanos(usage.system)),
            ("time", nanos(usage.user + usage.system)),
            ("majflt", integer(usage.pageins)),
        ]);
    }
    // Ftime_convert of now, in microseconds, less the start.
    let elapsed = now / 1000 - start / 1000;
    attrs.extend([
        ("nice", integer(nice)),
        ("start", nanos(start)),
        ("etime", Attribute::Time { ticks: elapsed, hz: 1_000_000 }),
    ]);
    if let Some(usage) = usage.filter(|_| elapsed > 0) {
        let pcpu = 100.0 * (counter(usage.user + usage.system) / 1e9) / (counter(elapsed) / 1e6);
        attrs.push(("pcpu", Attribute::Float(pcpu)));
    }
}

fn task_attributes(task: &Task, attrs: &mut Attributes) {
    let rss = task.resident_size / 1024;
    attrs.extend([
        ("vsize", integer(task.virtual_size / 1024)),
        ("rss", integer(rss)),
        ("thcount", integer(task.threads)),
    ]);
    if let Some(total) = task.physical_memory {
        let pmem = 100.0 * counter(rss) / (counter(total) / 1024.0);
        attrs.push(("pmem", Attribute::Float(pmem.min(100.0))));
    }
}

/// What the kernel records of PID, or None when it has no such process.
fn process_record(pid: i32) -> Option<ProcessRecord> {
    let bsd = bsd_info(pid)?;
    let ttname = (bsd.e_tdev != u32::MAX).then(|| terminal_name(bsd.e_tdev)).flatten();
    Some(ProcessRecord {
        euid: bsd.pbi_uid,
        egid: bsd.pbi_svgid,
        comm: executable_name(pid).unwrap_or_else(|| c_bytes(&bsd.pbi_comm)),
        state: state_letter(bsd.pbi_status).map(|c| vec![c]).unwrap_or_default(),
        ppid: bsd.pbi_ppid.into(),
        pgrp: bsd.pbi_pgid.into(),
        tpgid: bsd.e_tpgid.into(),
        ttname,
        nice: bsd.pbi_nice.into(),
        start: start_nanos(&bsd),
        usage: usage(pid),
        task: task(pid),
        args: process_arguments(pid).map(|mut args| { join_arguments(&mut args); args }),
    })
}

/// When BSD's process started, in nanoseconds since the epoch: with the
/// pid, its identity.
fn start_nanos(bsd: &libc::proc_bsdinfo) -> i128 {
    i128::from(bsd.pbi_start_tvsec) * 1_000_000_000 + i128::from(bsd.pbi_start_tvusec) * 1000
}

/// GNU's letter for a BSD process state.
fn state_letter(status: u32) -> Option<u8> {
    match status {
        libc::SRUN => Some(b'R'),
        libc::SSLEEP => Some(b'S'),
        libc::SZOMB => Some(b'Z'),
        libc::SSTOP => Some(b'T'),
        libc::SIDL => Some(b'I'),
        _ => None,
    }
}

/// The bytes of C string FIELD before its NUL.
fn c_bytes(field: &[libc::c_char]) -> Vec<u8> {
    field.iter().take_while(|&&c| c != 0).map(|&c| c.cast_unsigned()).collect()
}

/// `proc_pidinfo`'s task record of PID: its memory and threads.
fn task(pid: i32) -> Option<Task> {
    let mut info = std::mem::MaybeUninit::<libc::proc_taskinfo>::zeroed();
    let size = c_int::try_from(size_of::<libc::proc_taskinfo>()).ok()?;
    // UNSAFE(no crate wraps libproc: proc_pidinfo is the C library's)
    // SAFETY: INFO is SIZE bytes, which the call writes at most; the record
    // is plain integers, so its zeroed bytes, and any it wrote, are a value.
    let info = unsafe { (libc::proc_pidinfo(pid, libc::PROC_PIDTASKINFO, 0, info.as_mut_ptr().cast(), size) == size).then(|| info.assume_init())? };
    Some(Task {
        virtual_size: info.pti_virtual_size,
        resident_size: info.pti_resident_size,
        threads: info.pti_threadnum.into(),
        physical_memory: sys::sysctl::<u64>(c"hw.memsize").filter(|&bytes| bytes > 0),
    })
}

/// `proc_pid_rusage`'s CPU times of PID, converted from Mach time units to
/// nanoseconds, and its page-ins.
fn usage(pid: i32) -> Option<Usage> {
    let mut info = std::mem::MaybeUninit::<libc::rusage_info_v0>::zeroed();
    // UNSAFE(no crate wraps libproc: proc_pid_rusage is the C library's)
    // SAFETY: INFO is a whole rusage_info_v0, the flavor asked for, which the
    // call writes at most; it is plain integers, so any bytes are a value.
    let info = unsafe {
        (libc::proc_pid_rusage(pid, libc::RUSAGE_INFO_V0, info.as_mut_ptr().cast()) == 0).then(|| info.assume_init())?
    };
    let mut base = Timebase { numer: 1, denom: 1 };
    // UNSAFE(the libc crate declares mach_timebase_info only deprecated)
    // SAFETY: BASE is a live local the call fills.
    if unsafe { mach_timebase_info(&raw mut base) } != 0 || base.denom == 0 { base = Timebase { numer: 1, denom: 1 }; }
    let nanos = |units: u64| i128::from(units) * i128::from(base.numer) / i128::from(base.denom);
    Some(Usage { user: nanos(info.ri_user_time), system: nanos(info.ri_system_time), pageins: info.ri_pageins })
}

/// The file name of PID's executable, from `proc_pidpath`.
fn executable_name(pid: i32) -> Option<Vec<u8>> {
    let mut path = vec![0_u8; libc::PROC_PIDPATHINFO_MAXSIZE as usize];
    // UNSAFE(no crate wraps libproc: proc_pidpath is the C library's)
    // SAFETY: PATH is its length in bytes, which the call writes at most.
    let len = unsafe { libc::proc_pidpath(pid, path.as_mut_ptr().cast(), u32::try_from(path.len()).ok()?) };
    path.truncate(usize::try_from(len).ok().filter(|&len| len > 0)?);
    path.rsplit(|&c| c == b'/').next().map(<[u8]>::to_vec)
}

/// `devname_r(3)` of character device DEV.
fn terminal_name(dev: u32) -> Option<Vec<u8>> {
    let mut name = [0 as libc::c_char; 64];
    // UNSAFE(the libc crate declares no devname_r)
    // SAFETY: NAME is a live local of its length, which the call writes at
    // most, NUL included; it returns NAME, or another static string, or null.
    let found = unsafe { devname_r(dev.cast_signed(), libc::S_IFCHR, name.as_mut_ptr(), c_int::try_from(name.len()).ok()?) };
    if found.is_null() {
        return None;
    }
    // UNSAFE(devname_r's name is a C string: from_ptr is unsafe)
    // SAFETY: a non-null result is a NUL-terminated string, NAME or a static
    // one, that outlives this read.
    Some(unsafe { std::ffi::CStr::from_ptr(found) }.to_bytes().to_vec())
}

/// The `KERN_PROCARGS2` sysctl of PID: its argument count, executable path
/// and arguments. Keep NUL separators so a supervisor can match whole arguments.
// HOST(pure): a query of the kernel's process table
#[must_use]
pub fn process_arguments(pid: i32) -> Option<Vec<u8>> {
    let mut buffer = vec![0_u8; usize::try_from(sys::sysconf(libc::_SC_ARG_MAX)).ok()?];
    let mut len = buffer.len();
    let mut mib = [libc::CTL_KERN, libc::KERN_PROCARGS2, pid];
    // UNSAFE(rustix has no sysctl: sysctl is the C library's)
    // SAFETY: MIB is its 3 integers; BUFFER is LEN bytes, which the call
    // writes at most, setting LEN to what it wrote.
    let read = unsafe { libc::sysctl(mib.as_mut_ptr(), 3, buffer.as_mut_ptr().cast(), &raw mut len, std::ptr::null_mut(), 0) };
    (read == 0 && len > 0).then(|| argument_bytes(&buffer[..len.min(buffer.len())])).flatten()
}

/// sysdep.c's reading of a `KERN_PROCARGS2` record: past the argument count
/// and the executable path and its padding NULs, as many NUL-ended
/// strings as the count says.
fn argument_bytes(record: &[u8]) -> Option<Vec<u8>> {
    let count = usize::try_from(i32::from_ne_bytes(record.get(..4)?.try_into().ok()?)).ok()?;
    let rest = &record[4..];
    let path_end = rest.iter().position(|&c| c == 0).map_or(rest.len(), |at| at + 1);
    let rest = &rest[path_end..];
    let rest = &rest[rest.iter().position(|&c| c != 0).unwrap_or(rest.len())..];
    let mut end = 0;
    for _ in 0..count {
        if end >= rest.len() { break; }
        end += rest[end..].iter().position(|&c| c == 0).map_or(rest.len() - end, |at| at + 1);
    }
    let mut args = rest[..end].to_vec();
    if args.last() == Some(&0) { args.pop(); }
    Some(args)
}

fn join_arguments(args: &mut [u8]) {
    for c in args { if *c == 0 { *c = b' '; } }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn arguments_are_read_past_the_path_and_joined() {
        let mut record = 2_i32.to_ne_bytes().to_vec();
        record.extend_from_slice(b"/bin/sh\0\0\0sh\0-c\0HOME=/x\0");
        let mut args = argument_bytes(&record).unwrap();
        assert_eq!(args, b"sh\0-c");
        join_arguments(&mut args);
        assert_eq!(args, b"sh -c");
        assert_eq!(argument_bytes(b"\x01"), None);
    }

    #[test]
    fn this_process_is_in_the_table_and_its_record_is_its_own() {
        let me = std::process::id().cast_signed();
        assert!(process_ids().unwrap().contains(&me));
        let record = process_record(me).unwrap();
        assert_eq!(record.euid, rustix::process::geteuid().as_raw());
        assert_eq!(record.ppid, rustix::process::getppid().map_or(0, |parent| i64::from(parent.as_raw_nonzero().get())));
        assert_eq!(record.state, b"R");
        assert!(record.usage.is_some_and(|usage| usage.user > 0));
        assert!(record.task.is_some_and(|task| task.threads >= 1 && task.resident_size > 0));
        assert!(!record.comm.is_empty() && record.args.is_some());
        assert!(process_record(-1).is_none());
    }

    fn record() -> ProcessRecord {
        ProcessRecord {
            euid: 501, egid: 20, comm: b"x".to_vec(), state: b"S".to_vec(), ppid: 1, pgrp: 7, tpgid: 7,
            ttname: None, nice: 0, start: 10_000_000_000, usage: None, task: None, args: None,
        }
    }

    fn attributes(record: ProcessRecord, now: i128) -> Attributes {
        let mut attrs = Attributes::new();
        record_attributes(record, now, &mut attrs);
        attrs
    }

    /// The kernel withholds the usage, memory and arguments of a process
    /// that is another user's.
    #[test]
    fn what_the_kernel_withholds_is_left_out() {
        let nanos = |ticks| Attribute::Time { ticks, hz: 1_000_000_000 };
        assert_eq!(attributes(record(), 100_000_000_000), [
            ("comm", Attribute::Locale(b"x".to_vec())), ("state", Attribute::Text(b"S".to_vec())),
            ("ppid", integer(1)), ("pgrp", integer(7)), ("tpgid", integer(7)), ("nice", integer(0)),
            ("start", nanos(10_000_000_000)), ("etime", Attribute::Time { ticks: 90_000_000, hz: 1_000_000 }),
        ]);
    }

    /// GNU's order, and a CPU share only over a time that has passed.
    #[test]
    fn a_whole_record_has_every_attribute_in_gnus_order() {
        let whole = || ProcessRecord {
            ttname: Some(b"ttys001".to_vec()),
            usage: Some(Usage { user: 6_000_000_000, system: 3_000_000_000, pageins: 4 }),
            task: Some(Task { virtual_size: 8192, resident_size: 4096, threads: 2, physical_memory: Some(8192) }),
            args: Some(b"x y".to_vec()),
            ..record()
        };
        let attrs = attributes(whole(), 100_000_000_000);
        let keys: Vec<_> = attrs.iter().map(|(key, _)| *key).collect();
        assert_eq!(keys, ["comm", "state", "ppid", "pgrp", "ttname", "tpgid", "utime", "stime", "time", "majflt",
                          "nice", "start", "etime", "pcpu", "vsize", "rss", "thcount", "pmem", "args"]);
        assert!(attrs.contains(&("pcpu", Attribute::Float(10.0))) && attrs.contains(&("pmem", Attribute::Float(50.0))));
        assert!(attributes(whole(), 10_000_000_000).iter().all(|(key, _)| *key != "pcpu"));
    }

    #[test]
    fn a_missing_process_has_no_attributes_and_asks_no_clock() {
        assert_eq!(process_attributes(-1, || unreachable!()), None);
    }
}
