//! dyld's launch images. Their mappings (including shared-cache images)
//! need not have individual files on disk.
use super::super::{map, state};
use super::macho::{Image, command_size};
use std::ffi::CStr;
use std::sync::OnceLock;

// No heap allocation while the global allocator starts. Frameworks pull in
// many transitive dependencies on Darwin. Publish only a complete inventory.
static LOADED: [OnceLock<Library>; 2048] = [const { OnceLock::new() }; 2048];
static INVENTORY: OnceLock<Inventory> = OnceLock::new();

struct Inventory {
    count: usize,
    main: Library,
}

/// One permanently loaded Mach-O image.
#[derive(Clone, Copy, Debug)]
pub struct Library {
    /// Path reported by dyld, or a stable label for the main image.
    pub name: &'static [u8],
    base: usize,
    image: Image<'static>,
}

#[expect(
    deprecated,
    reason = "libc provides the dyld ABI without an additional dependency"
)]
fn count() -> u32 {
    // UNSAFE(only dyld knows which images are mapped)
    // SAFETY: the count query takes no arguments or pointers.
    unsafe { libc::_dyld_image_count() }
}

/// # Safety
/// The image list is stable during enumeration. A matching image and its
/// dyld name remain loaded for the life of this process.
#[expect(
    deprecated,
    reason = "libc provides the dyld ABI without an additional dependency"
)]
// UNSAFE(dyld has no lifetime-bound view of the image list)
// SAFETY: the caller keeps the list stable and the matching mapping alive.
unsafe fn at(index: u32, wanted: Option<&CStr>) -> Option<Library> {
    // UNSAFE(dyld exposes mapped Mach-O headers and names only as pointers)
    // SAFETY: dyld returns null for an invalid index. Under the caller's
    // loader lifetime guarantee the name is NUL terminated and dyld has
    // validated and mapped the native header and its sizeofcmds bytes in
    // read-only __TEXT. Only a permanent match escapes this call.
    unsafe {
        let path = libc::_dyld_get_image_name(index);
        let ptr = libc::_dyld_get_image_header(index).cast::<u8>();
        if path.is_null() || ptr.is_null() {
            return None;
        }
        let name = CStr::from_ptr(path);
        if wanted.is_some_and(|target| target != name) {
            return None;
        }
        let header = std::slice::from_raw_parts(ptr, 32);
        let commands = std::slice::from_raw_parts(ptr.add(32), command_size(header)?);
        Some(Library {
            name: name.to_bytes(),
            base: ptr as usize,
            image: Image::parse(header, commands)?,
        })
    }
}

pub(in super::super) fn take_inventory() {
    let count = count();
    let mut main = None;
    for i in 0..count {
        // UNSAFE(dyld has no safe launch image iterator)
        // SAFETY: first allocation, before threads or runtime dlopen. The
        // executable and its launch dependencies remain mapped until exit.
        let Some(mut lib) = (unsafe { at(i, None) }) else {
            return;
        };
        if lib.image.executable {
            // Moving an installation does not change the mapped code.
            lib.name = b"<executable>";
            if main.replace(lib).is_some() {
                return;
            }
        }
        let Some(slot) = LOADED.get(i as usize) else {
            return;
        };
        if slot.set(lib).is_err() {
            return;
        }
    }
    if let Some(main) = main {
        let _ = INVENTORY.set(Inventory {
            count: count as usize,
            main,
        });
    }
}

/// All launch images, including the executable. Its path may have been
/// replaced since launch, so bind the key to its mapped identity too.
pub fn libraries() -> Option<Vec<Library>> {
    state();
    LOADED[..INVENTORY.get()?.count]
        .iter()
        .map(|slot| slot.get().copied())
        .collect()
}

/// Look up a permanent image by dyld path.
///
/// # Safety
/// No thread may load or unload images during this search. The matching
/// library must remain loaded for the process's lifetime.
#[must_use]
// UNSAFE(dyld exposes borrowed paths and headers without a lifetime)
// SAFETY: the caller guarantees stable enumeration and permanent storage.
pub unsafe fn find_library(name: &CStr) -> Option<Library> {
    // UNSAFE(dyld enumeration borrows the loader's image list)
    // SAFETY: the caller guarantees stable enumeration and a permanent match.
    (0..count()).find_map(|i| unsafe { at(i, Some(name)) })
}

impl Library {
    /// The linker's `LC_UUID`, when present.
    #[must_use]
    pub fn build_id(&self) -> Option<&'static [u8]> {
        self.image.uuid
    }

    /// The mapped Mach-O header, at the beginning of `__TEXT`.
    #[must_use]
    pub fn address(&self) -> usize {
        self.base
    }

    /// Native 64-bit Darwin fixups target writable segments.
    #[must_use]
    pub fn text_relocations(&self) -> bool {
        false
    }

    /// Immutable mapped code and constants, paired with their file offsets.
    #[must_use]
    pub fn constant_segments(&self) -> Option<Vec<(u64, &'static [u8])>> {
        let mut out = Vec::new();
        for seg in self.image.constants(self.base)? {
            // UNSAFE(no Rust owner for dyld's mapped segments)
            // SAFETY: at admits only permanent dyld mappings. Each range is
            // the readable, non-writable file prefix of one mapped segment,
            // slid from __TEXT with checked bounds and length.
            let bytes = unsafe {
                std::slice::from_raw_parts(seg.bytes.start as *const u8, seg.bytes.len())
            };
            out.push((seg.offset, bytes));
        }
        Some(out)
    }
}

pub(in super::super) fn executable() -> Option<(usize, std::ops::Range<usize>)> {
    state();
    let main = INVENTORY.get()?.main;
    Some((main.base, main.image.span(map::os_page())?))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn launch_identity_covers_libsystem_and_the_running_code() {
        let libs = libraries().expect("complete launch inventory");
        let (base, span) = executable().expect("main image");
        assert!(span.contains(&(executable as *const () as usize - base)));
        let main = libs
            .iter()
            .find(|lib| lib.address() == base)
            .expect("mapped executable");
        assert_eq!(main.name, b"<executable>");
        assert_eq!(main.build_id().map(<[u8]>::len), Some(16));
        let system = libs
            .iter()
            .find(|lib| lib.name.ends_with(b"/libSystem.B.dylib"))
            .expect("libSystem");
        assert_eq!(system.build_id().map(<[u8]>::len), Some(16));
        for lib in libs {
            let segments = lib.constant_segments().expect("readable code");
            assert!(
                segments
                    .iter()
                    .any(|(_, bytes)| bytes.as_ptr() as usize == lib.address())
            );
        }
    }
}
