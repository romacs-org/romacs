//! Linux's process table, /proc, as sysdep.c's GNU/Linux branch reads it for
//! `process-attributes` and `list-system-processes`. The parsers are pure
//! over the files' bytes; the files are read through the host's own
//! recording reads.
use super::{Attribute, Attributes, counter, integer, owner_attributes};
use crate::host::{boot_clock, clock_ticks_per_second, metadata, page_size, read_dir, read_file};
use std::io;
use std::os::unix::fs::MetadataExt;

/// /proc's processes: `directory_files_internal`'s "[0-9]+" matches, in the
/// order read, each through string-to-number.
///
/// # Errors
/// The error opening /proc.
// HOST(pure): a listing of /proc
pub fn process_ids() -> io::Result<Vec<i32>> {
    Ok(read_dir("/proc")?.at_least(usize::MAX, crate::quit::NativeStop::never()).filter_map(Result::ok).map(|e| e.file_name())
        .filter_map(|name| name.to_str().filter(|n| n.bytes().any(|c| c.is_ascii_digit())).map(leading_number))
        .collect())
}

/// string-to-number of a /proc name: its leading decimal digits, else 0.
fn leading_number(name: &str) -> i32 {
    let digits = name.bytes().take_while(u8::is_ascii_digit).count();
    name[..digits].parse().unwrap_or(0)
}

/// What /proc holds of PID, in GNU's order: None when /proc/PID is missing.
/// NOW is asked once the process has answered.
// HOST(block): reads /proc, and an account lookup can wait on NSS
pub(crate) fn process_attributes(pid: i32, now: fn() -> i128) -> Option<Attributes> {
    let dir = format!("/proc/{pid}");
    let meta = metadata(&dir).ok()?;
    // The process may exit while it is read: read its files together first.
    let stat_bytes = read_file(format!("{dir}/stat"));
    let cmdline = read_file(format!("{dir}/cmdline"));
    let mut attrs = owner_attributes(meta.uid(), meta.gid());
    let (comm, stat) = match stat_bytes {
        Ok(bytes) if !bytes.is_empty() => {
            let (comm, stat) = parse_stat(&bytes);
            attrs.push(("comm", Attribute::Locale(comm.clone())));
            (comm, stat)
        }
        _ => (b"???".to_vec(), None),
    };
    if let Some(stat) = stat { stat_attributes(&stat, now, &mut attrs); }
    if let Ok(cmdline) = cmdline { attrs.push(("args", Attribute::Locale(command_line(&cmdline, &comm)))); }
    Some(attrs)
}

fn stat_attributes(stat: &Stat, now: fn() -> i128, attrs: &mut Attributes) {
    let tty = tty_name(&read_file("/proc/tty/drivers").unwrap_or_default(), stat.tty);
    attrs.extend([
        ("state", Attribute::Text(vec![stat.state])),
        ("ppid", integer(stat.ppid)),
        ("pgrp", integer(stat.pgrp)),
        ("sess", integer(stat.sess)),
        ("ttname", Attribute::Text(tty)),
        ("tpgid", integer(stat.tpgid)),
        ("minflt", integer(stat.minflt)),
        ("majflt", integer(stat.majflt)),
        ("cminflt", integer(stat.cminflt)),
        ("cmajflt", integer(stat.cmajflt)),
    ]);
    let clocks = boot_clock().map(|uptime| (uptime.as_nanos().cast_signed(), now()));
    cpu_attributes(stat, clock_ticks_per_second().cast_signed(), clocks, attrs);
    let rss = stat.rss.cast_unsigned().wrapping_mul(page_size() >> 10);
    let total = total_memory(&read_file("/proc/meminfo").unwrap_or_default());
    attrs.extend([
        ("pri", integer(stat.priority)),
        ("nice", integer(stat.nice)),
        ("thcount", integer(stat.thcount)),
        ("vsize", integer(stat.vsize / 1024)),
        ("rss", integer(rss)),
        ("pmem", Attribute::Float((100.0 * counter(rss) / counter(total)).min(100.0))),
    ]);
}

/// The times of STAT in ticks of HZ. The start, the time since it and the
/// CPU share need CLOCKS, the time since boot and since the epoch in
/// nanoseconds.
fn cpu_attributes(stat: &Stat, hz: i64, clocks: Option<(i128, i128)>, attrs: &mut Attributes) {
    let time = |ticks: i128| Attribute::Time { ticks, hz };
    attrs.extend([
        ("utime", time(stat.utime.into())),
        ("stime", time(stat.stime.into())),
        ("time", time((stat.stime + stat.utime).into())),
        ("cutime", time(stat.cutime.into())),
        ("cstime", time(stat.cstime.into())),
        ("ctime", time((stat.cstime + stat.cutime).into())),
    ]);
    let Some((uptime, now)) = clocks else { return };
    // Each in ticks of HZ, as GNU converts them before its arithmetic.
    let at_hz = |nanos: i128| (nanos * i128::from(hz)).div_euclid(1_000_000_000);
    let uptime = at_hz(uptime);
    let boot = at_hz(now) - uptime;
    let start_ticks = i128::from(stat.start);
    let elapsed = uptime - start_ticks;
    let rate = counter(hz);
    let pcpu = 100.0 * counter(stat.stime + stat.utime) / (rate * (counter(elapsed) / rate));
    attrs.extend([("start", time(boot + start_ticks)), ("etime", time(elapsed)), ("pcpu", Attribute::Float(pcpu))]);
}

/// The fields of /proc/PID/stat after the command name that GNU reads.
#[derive(Debug, PartialEq)]
struct Stat {
    state: u8,
    ppid: i64, pgrp: i64, sess: i64, tty: i32, tpgid: i64,
    minflt: u64, cminflt: u64, majflt: u64, cmajflt: u64,
    utime: u64, stime: u64, cutime: u64, cstime: u64,
    priority: i64, nice: i64, thcount: i64, start: u64, vsize: u64, rss: i64,
}

/// /proc/PID/stat's first 1024 bytes: the command name between the first
/// `(' and the last `)' ("???" without both), and the fields after it when
/// all twenty parse (sysdep.c's sscanf).
fn parse_stat(bytes: &[u8]) -> (Vec<u8>, Option<Stat>) {
    let bytes = &bytes[..bytes.len().min(1024)];
    let bytes = &bytes[..bytes.iter().position(|&c| c == 0).unwrap_or(bytes.len())];
    let Some(open) = bytes.iter().position(|&c| c == b'(') else { return (b"???".to_vec(), None) };
    let Some(close) = bytes[open + 1..].iter().rposition(|&c| c == b')').map(|i| open + 1 + i) else { return (b"???".to_vec(), None) };
    let comm = bytes[open + 1..close].to_vec();
    let rest = bytes.get(close + 2..).unwrap_or_default();
    (comm, stat_fields(rest))
}

fn stat_fields(rest: &[u8]) -> Option<Stat> {
    fn num<T: std::str::FromStr>(w: &mut std::str::SplitAsciiWhitespace<'_>) -> Option<T> {
        w.next()?.parse().ok()
    }
    let text = std::str::from_utf8(rest).ok()?;
    let state = *rest.first()?;
    let mut fields = text.get(1..)?.split_ascii_whitespace();
    let w = &mut fields;
    let (ppid, pgrp, sess, tty, tpgid) = (num(w)?, num(w)?, num(w)?, num(w)?, num(w)?);
    num::<u64>(w)?; // flags
    let (minflt, cminflt, majflt, cmajflt) = (num(w)?, num(w)?, num(w)?, num(w)?);
    let (utime, stime, cutime, child_system) = (num(w)?, num(w)?, num(w)?, num(w)?);
    let (priority, nice, thcount) = (num(w)?, num(w)?, num(w)?);
    num::<i64>(w)?; // itrealvalue
    Some(Stat {
        state, ppid, pgrp, sess, tty, tpgid, minflt, cminflt, majflt, cmajflt,
        utime, stime, cutime, cstime: child_system, priority, nice, thcount,
        start: num(w)?, vsize: num(w)?, rss: num(w)?,
    })
}

/// sysdep.c `procfs_ttyname`: the /proc/tty/drivers device whose major is
/// RDEV's and whose minor range holds its minor, with the minor appended;
/// "" when none does.
fn tty_name(drivers: &[u8], rdev: i32) -> Vec<u8> {
    let rdev = rdev.cast_unsigned();
    let (major, minor) = ((rdev >> 8) & 0xfff, u64::from((rdev & 0xff) | ((rdev & 0xfff0_0000) >> 12)));
    let words: Vec<&[u8]> = drivers.split(u8::is_ascii_whitespace).filter(|w| !w.is_empty()).collect();
    for line in words.chunks(5) {
        let [_, name, line_major, range, ..] = line else { break };
        if std::str::from_utf8(line_major).ok().and_then(|m| m.parse::<u32>().ok()) != Some(major) { continue; }
        let (low, rest) = strtoul(range);
        let high = match rest.first() {
            None => low,
            Some(b'-') => strtoul(&rest[1..]).0,
            Some(_) => continue,
        };
        if (low..=high).contains(&minor) {
            let mut name = name.to_vec();
            name.extend_from_slice(minor.to_string().as_bytes());
            return name;
        }
    }
    Vec::new()
}

/// strtoul with base 0: hexadecimal after 0x, octal after 0, else
/// decimal; the value and what follows it.
fn strtoul(s: &[u8]) -> (u64, &[u8]) {
    let (radix, digits) = match s {
        [b'0', b'x' | b'X', rest @ ..] if rest.first().is_some_and(u8::is_ascii_hexdigit) => (16, rest),
        [b'0', ..] => (8, s),
        _ => (10, s),
    };
    let n = digits.iter().take_while(|c| (**c as char).is_digit(radix)).count();
    let value = std::str::from_utf8(&digits[..n]).ok().and_then(|d| u64::from_str_radix(d, radix).ok()).unwrap_or(0);
    (value, &digits[n..])
}

/// sysdep.c `procfs_get_total_memory`: `MemTotal` in KiB, else 2 GiB.
fn total_memory(meminfo: &[u8]) -> u64 {
    meminfo.split(|&c| c == b'\n')
        .find_map(|line| line.strip_prefix(b"MemTotal:"))
        .and_then(|rest| std::str::from_utf8(rest).ok()?.split_ascii_whitespace().next()?.parse().ok())
        .unwrap_or(2 * 1024 * 1024)
}

/// /proc/PID/cmdline as GNU shows it: trailing NULs dropped, NULs as
/// spaces, whitespace and backslashes escaped with a backslash; when empty,
/// "[COMM]".
fn command_line(cmdline: &[u8], comm: &[u8]) -> Vec<u8> {
    let end = cmdline.iter().rposition(|&c| c != 0).map_or(0, |i| i + 1);
    let mut out = Vec::with_capacity(end);
    for &c in &cmdline[..end] {
        if matches!(c, b' ' | b'\t' | b'\n' | b'\x0b' | b'\x0c' | b'\r' | b'\\') { out.push(b'\\'); }
        out.push(if c == 0 { b' ' } else { c });
    }
    if out.is_empty() { [b"[", comm, b"]"].concat() } else { out }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stat_line_fields() {
        let line = b"123 (a (b) c) S 1 123 123 0 -1 4194560 10 20 3 4 5 6 7 8 20 0 1 0 999 4096 50 18446744073709551615";
        let (comm, stat) = parse_stat(line);
        assert_eq!(comm, b"a (b) c");
        let stat = stat.unwrap();
        assert_eq!((stat.state, stat.ppid, stat.tty, stat.minflt, stat.cminflt, stat.utime, stat.start, stat.vsize, stat.rss),
                   (b'S', 1, 0, 10, 20, 5, 999, 4096, 50));
        assert_eq!(parse_stat(b"1 no-paren"), (b"???".to_vec(), None));
    }

    #[test]
    fn tty_names_and_command_lines() {
        let drivers = b"/dev/tty /dev/tty 5 0 system:/dev/tty\npty_slave /dev/pts 136 0-1048575 pty:slave\nserial /dev/ttyS 4 064-0111 serial\n";
        assert_eq!(tty_name(drivers, (136 << 8) | 3), b"/dev/pts3");
        assert_eq!(tty_name(drivers, (4 << 8) | 0o70), b"/dev/ttyS56");
        assert_eq!(tty_name(drivers, 0), b"");
        assert_eq!(command_line(b"emacs\0-Q\0a b\\c\0\0", b"emacs"), b"emacs -Q a\\ b\\\\c");
        assert_eq!(command_line(b"", b"kworker"), b"[kworker]");
        assert_eq!(total_memory(b"MemTotal:       16000 kB\nMemFree: 1 kB\n"), 16000);
        assert_eq!(total_memory(b""), 2 * 1024 * 1024);
    }

    /// GNU's order, and its arithmetic in ticks: started 10 s after a boot
    /// that was 100 s ago, a process has run 90 s and used 9 s of them.
    #[test]
    fn times_are_ticks_and_need_the_clocks() {
        let line = b"7 (x) S 1 7 7 0 -1 0 0 0 0 0 600 300 20 10 20 0 1 0 1000 4096 50";
        let stat = parse_stat(line).1.unwrap();
        let time = |ticks| Attribute::Time { ticks, hz: 100 };
        let cpu = [("utime", time(600)), ("stime", time(300)), ("time", time(900)),
                   ("cutime", time(20)), ("cstime", time(10)), ("ctime", time(30))];
        let mut attrs = Attributes::new();
        cpu_attributes(&stat, 100, None, &mut attrs);
        assert_eq!(attrs, cpu);
        attrs.clear();
        cpu_attributes(&stat, 100, Some((100_000_000_000, 5_000_000_000_000)), &mut attrs);
        assert_eq!(attrs[..6], cpu);
        assert_eq!(attrs[6..], [("start", time(491_000)), ("etime", time(9_000)), ("pcpu", Attribute::Float(10.0))]);
    }

    #[test]
    fn a_missing_process_has_no_attributes_and_asks_no_clock() {
        assert_eq!(process_attributes(-1, || unreachable!()), None);
    }
}
