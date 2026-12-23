//! Keeping the program's code in memory. Its pages are a file's, so the
//! kernel drops them first when memory is short, and the next key that runs
//! one waits for it behind the disk's other work: seconds on a busy machine.
//! Pages of the process's own go to swap instead, and later than a file's.
//! `arena::own_image` does the same for the startup image.
use std::fs::File;
use std::ops::Range;
use std::os::unix::fs::FileExt;

/// Copy the program's code and constants into this process's own memory, for
/// a thread beside the VM's. Returns how many bytes are: 0 where there is no
/// `/proc`, fewer than all where the kernel refuses.
pub(super) fn own_code() -> usize {
    let (Ok(maps), Ok(memory)) = (
        std::fs::read("/proc/self/maps"),
        File::options().read(true).write(true).open("/proc/self/mem"),
    ) else { return 0 };
    let page = rustix::param::page_size();
    fixed_ranges(&String::from_utf8_lossy(&maps), own_code as fn() -> usize as usize).into_iter()
        .flat_map(|range| range.step_by(page))
        .take_while(|&at| own_page(&memory, at).is_ok())
        .count() * page
}

/// Write the first byte of the page at AT back as it is. The kernel gives
/// this process a copy of a private page before it writes one, even where
/// the mapping allows no write. `madvise`, as `arena::own_image` uses, needs
/// a writable mapping, and code is never made one.
fn own_page(memory: &File, at: usize) -> std::io::Result<()> {
    let mut byte = [0];
    memory.read_exact_at(&mut byte, at as u64)?;
    // SAFETY: a write to memory the compiler does not see, so no `unsafe`
    // marks it. AT is a page of `fixed_ranges`: the program's own code and
    // constants, mapped for the process's life and written by no thread, so
    // the byte just read is still there and no memory changes.
    memory.write_all_at(&byte, at as u64)
}

/// The private mappings in MAPS (`/proc/self/maps`) that nothing can write,
/// of the program the address CODE is in. The loader mapped it as one run of
/// lines. A line of the same file elsewhere is a passing one, such as a
/// backtrace's to read symbols, whose addresses may be another's by now.
fn fixed_ranges(maps: &str, code: usize) -> Vec<Range<usize>> {
    let mappings: Vec<_> = maps.lines().filter_map(mapping).collect();
    mappings.chunk_by(|(.., file), (.., next)| file == next)
        .find(|run| run.iter().any(|(range, ..)| range.contains(&code)))
        .into_iter().flatten()
        .filter(|(_, access, file)| !file.is_empty() && access.starts_with("r-") && access.ends_with('p'))
        .map(|(range, ..)| range.clone())
        .collect()
}

/// A line's addresses, access and file, empty for none:
/// "START-END ACCESS OFFSET DEVICE INODE FILE".
fn mapping(line: &str) -> Option<(Range<usize>, &str, &str)> {
    let mut fields = line.splitn(6, ' ');
    let (start, end) = fields.next()?.split_once('-')?;
    let access = fields.next()?;
    let file = fields.nth(3).unwrap_or_default().trim_start();
    let address = |hex| usize::from_str_radix(hex, 16).ok();
    Some((address(start)?..address(end)?, access, file))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_the_programs_own_unwritable_mappings_are_named() {
        let maps = "\
1000-3000 r--p 00000000 00:1f 77                         /opt/my romacs (deleted)
3000-6000 r-xp 00002000 00:1f 77                         /opt/my romacs (deleted)
6000-7000 rw-p 00005000 00:1f 77                         /opt/my romacs (deleted)
7000-8000 r--s 00000000 00:1f 77                         /opt/my romacs (deleted)
8000-9000 ---p 00000000 00:1f 77                         /opt/my romacs (deleted)
9000-a000 rw-p 00000000 00:00 0 \n\
a000-b000 r-xp 00000000 00:1f 78                         /usr/lib/libc.so.6
b000-f000 r--p 00000000 00:1f 77                         /opt/my romacs (deleted)
f000-10000 r-xp 00000000 00:00 0                         [vdso]
";
        assert_eq!(fixed_ranges(maps, 0x3010), [0x1000..0x3000, 0x3000..0x6000]);
        assert!(fixed_ranges(maps, 0x9010).is_empty());
    }

    /// The kernel counts every page of the code as this process's own, in
    /// memory or in swap.
    #[test]
    #[cfg(target_os = "linux")]
    fn owned_code_is_the_processs_own_memory() {
        let maps = std::fs::read_to_string("/proc/self/maps").unwrap();
        let ranges = fixed_ranges(&maps, own_code as fn() -> usize as usize);
        let size: usize = ranges.iter().map(ExactSizeIterator::len).sum();
        assert!(size > 1 << 20);
        assert_eq!(own_code(), size);
        let smaps = std::fs::read_to_string("/proc/self/smaps").unwrap();
        for range in ranges {
            let head = format!("{:x}-{:x} ", range.start, range.end);
            let own: usize = smaps.lines().skip_while(|line| !line.starts_with(&head)).skip(1)
                .take_while(|line| !line.starts_with("VmFlags:"))
                .filter_map(|line| line.strip_prefix("Anonymous:").or_else(|| line.strip_prefix("Swap:")))
                .map(|size| size.trim().trim_end_matches(" kB").parse::<usize>().unwrap()).sum();
            assert_eq!(own * 1024, range.len());
        }
    }
}
