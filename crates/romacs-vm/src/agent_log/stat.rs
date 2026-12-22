//! What the agent rows ask of the system: file metadata without opening a
//! file, statx on Linux, asking only for the fields named, and fstatat on
//! macOS, which has no statx and answers every field at once.
use std::os::fd::AsFd;

/// The fields a caller reads.
#[derive(Clone, Copy)]
pub(super) enum Want {
    Type,
    Mtime,
    SizeMtime,
    Meta,
}

/// What a stat answered: the modification time (seconds, nanoseconds),
/// the inode and the size. A field not wanted may be zero.
pub(super) struct Meta {
    pub mtime: (i64, i64),
    pub ino: u64,
    pub size: u64,
}

/// How a root directory is opened for relative stats and reads: `O_PATH` on
/// Linux, a readable descriptor on macOS, which has no `O_PATH`.
#[cfg(target_os = "linux")]
pub(super) const ROOT: rustix::fs::OFlags = rustix::fs::OFlags::PATH.union(rustix::fs::OFlags::DIRECTORY).union(rustix::fs::OFlags::CLOEXEC);
#[cfg(target_os = "macos")]
pub(super) const ROOT: rustix::fs::OFlags = rustix::fs::OFlags::RDONLY.union(rustix::fs::OFlags::DIRECTORY).union(rustix::fs::OFlags::CLOEXEC);

/// The WANT fields of PATH, relative to DIR, following a symlink; `None`
/// when it cannot be stat'ed.
#[cfg(target_os = "linux")]
pub(super) fn at<P: rustix::path::Arg>(dir: impl AsFd, path: P, want: Want) -> Option<Meta> {
    let mask = match want {
        Want::Type => rustix::fs::StatxFlags::TYPE,
        Want::Mtime => rustix::fs::StatxFlags::MTIME,
        Want::SizeMtime => rustix::fs::StatxFlags::SIZE | rustix::fs::StatxFlags::MTIME,
        Want::Meta => rustix::fs::StatxFlags::MTIME | rustix::fs::StatxFlags::INO | rustix::fs::StatxFlags::SIZE,
    };
    // HOST(rustix::file, pure): reads agent session metadata without opening the file
    let st = rustix::fs::statx(dir, path, rustix::fs::AtFlags::empty(), mask).ok()?;
    Some(Meta { mtime: (st.stx_mtime.tv_sec, i64::from(st.stx_mtime.tv_nsec)), ino: st.stx_ino, size: st.stx_size })
}

/// Every field of PATH, relative to DIR, following a symlink; `None` when
/// it cannot be stat'ed.
#[cfg(target_os = "macos")]
pub(super) fn at<P: rustix::path::Arg>(dir: impl AsFd, path: P, _: Want) -> Option<Meta> {
    // HOST(rustix::file, pure): reads agent session metadata without opening the file
    let st = rustix::fs::statat(dir, path, rustix::fs::AtFlags::empty()).ok()?;
    Some(Meta { mtime: (st.st_mtime, st.st_mtime_nsec), ino: st.st_ino, size: u64::try_from(st.st_size).unwrap_or(0) })
}

/// PATH's modification time, inode and size, and whether a watch on its
/// directory sees every write to it: a symlink's target and another hard
/// link are written elsewhere.
#[cfg(target_os = "linux")]
pub(super) fn watchable<P: rustix::path::Arg + Copy>(dir: impl AsFd + Copy, path: P) -> Option<(Meta, bool)> {
    let mask = rustix::fs::StatxFlags::TYPE | rustix::fs::StatxFlags::NLINK | rustix::fs::StatxFlags::MTIME
        | rustix::fs::StatxFlags::INO | rustix::fs::StatxFlags::SIZE;
    // HOST(rustix::file, pure): reads agent session metadata without opening the file
    let st = rustix::fs::statx(dir, path, rustix::fs::AtFlags::SYMLINK_NOFOLLOW, mask).ok()?;
    // HOST(Path::is_symlink, pure): test the file type returned by statx
    if rustix::fs::FileType::from_raw_mode(u32::from(st.stx_mode)).is_symlink() {
        return at(dir, path, Want::Meta).map(|meta| (meta, false));
    }
    let meta = Meta { mtime: (st.stx_mtime.tv_sec, i64::from(st.stx_mtime.tv_nsec)), ino: st.stx_ino, size: st.stx_size };
    Some((meta, st.stx_nlink == 1))
}

/// PATH's modification time, inode and size. No directory is watched here.
#[cfg(target_os = "macos")]
pub(super) fn watchable<P: rustix::path::Arg + Copy>(dir: impl AsFd + Copy, path: P) -> Option<(Meta, bool)> {
    at(dir, path, Want::Meta).map(|meta| (meta, false))
}

#[cfg(test)]
mod tests {
    use crate::host::process_alive;

    #[test]
    fn this_process_runs_and_an_unused_pid_does_not() {
        assert!(process_alive(std::process::id(), None));
        assert!(!process_alive(999_999_999, None));
    }
}
