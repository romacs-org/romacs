//! Linux child-process experiment for continuing a synthetic, resource-free
//! session. No command, worker or world store accepts these images.
use super::{ImageFields, Vm, arena, image_fields, take_root};
use crate::world::save::Closing;
use romacs_snapshot::{Copier, Partial, Schema};
use std::time::Duration;

#[derive(romacs_snapshot::Snapshot)]
struct Session;

/// Copy the fixture at a command boundary. The source stays borrowed for
/// the entire pass, including the write. Pass only a fresh empty memory
/// file and a synthetic VM with no resource history. These guards catch
/// fixture mistakes, not arbitrary interactive state.
///
/// # Errors
/// Refuse busy or foreign state, cancellation and failed writes.
pub fn capture(vm: &Vm, file: std::fs::File, key: [u8; 32], budget: Duration, mut cancel: impl FnMut() -> bool) -> Result<std::fs::File, String> {
    vm.copy_at_rest()?;
    vm.no_foreign_resource()?;
    if !vm.rooted.is_empty() || !vm.terminal_bindings.is_empty() || !vm.subprocesses.is_empty()
        || !vm.ui.detached() || !vm.process_jobs.is_idle() || !vm.isolates.is_empty()
        || vm.keeper.is_some() || vm.inotify.is_some() || !vm.file_watch.is_empty()
        || !crate::treesit::early_idle() || !crate::session_writer::SESSION.idle()
        || vm.objects.iter().any(|o| matches!(o, crate::data::Object::Buffer(b) if b.treesit.early.is_some()))
    {
        return Err("fixture holds external state".into());
    }
    arena::open_save()?;
    let _closing = Closing;
    // After adoption ordinary allocations can go to the platform heap.
    // Probe the same routing as the copy, and report errors outside it.
    let routed = {
        let _routing = arena::Routing::begin().ok_or("no save arena")?;
        let probe = Box::new(0_u8);
        arena::holds_save_address(std::ptr::from_ref(&*probe).addr())
    };
    if !routed { return Err("session capture requires the arena allocator".into()); }
    let fields = snapshot(vm, key, budget, &mut cancel)?;
    if !arena::holds_save_address(fields.root) { return Err("session root outside save arena".into()); }
    if cancel() { return Err("cancelled before write".into()); }
    // UNSAFE(only the copier knows that the root is a settled VM in the save arena)
    // SAFETY: snapshot boxed the complete root under Routing and nothing
    // references its allocations. Closing retains the arena through the write.
    unsafe { arena::write_save(&file, fields) }.map_err(|error| error.to_string())?;
    if cancel() { return Err("cancelled after write".into()); }
    Ok(file)
}

fn snapshot(vm: &Vm, key: [u8; 32], budget: Duration, cancel: &mut impl FnMut() -> bool) -> Result<ImageFields, String> {
    let mut partial = Partial::default();
    let mut copier = {
        let _routing = arena::Routing::begin().ok_or("no save arena")?;
        Copier::with_room(2 * vm.functions.len())
    };
    loop {
        if cancel() { return Err("cancelled during copy".into()); }
        // HOST(Instant::now, pure): bound work between cancellation checks
        copier.until(Some(std::time::Instant::now() + budget));
        let routing = arena::Routing::begin().ok_or("no save arena")?;
        if let Some(mut copy) = vm.copy_step(&mut partial, &mut copier) {
            drop(partial);
            drop(copier);
            copy.conses.resume_from(&vm.conses);
            copy.cells.resume_from(&vm.cells);
            copy.closures.resume_from(&vm.closures);
            copy.objects.resume_from(&vm.objects);
            let result = copy.at_rest_for_image(false).map(|vm| image_fields(vm, Session, key));
            drop(routing);
            return result.map_err(|why| why.as_str().to_owned());
        }
    }
}

/// Continue the mapped fixture, retaining only the original world's
/// permanent generation. The session's own entries are ordinary old data.
///
/// # Errors
/// Refuse a different key, carry type or a second adoption.
pub fn restore(key: &[u8; 32]) -> Result<Vm, String> {
    let (mut vm, Session) = take_root(key)?;
    vm.live_reinit();
    Ok(vm)
}

/// Total and vacant cons slots for checking reuse across a handoff.
#[must_use]
pub fn cons_slots(vm: &Vm) -> (usize, usize) {
    (vm.conses.len(), vm.conses.unused())
}

/// The library test binary, unlike the live image fixture, uses the system
/// allocator. Opening an arena would not route its allocations there.
#[test]
fn refuses_capture_without_the_arena_allocator() {
    assert!(!arena::serves_heap());
    let result = arena::pass_when_free(|| capture(&Vm::new(), tempfile::tempfile().unwrap(), [1; 32], Duration::ZERO, || false));
    assert_eq!(result.unwrap_err(), "session capture requires the arena allocator");
}
