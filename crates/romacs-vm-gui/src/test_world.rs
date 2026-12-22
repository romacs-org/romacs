//! A unit test's loadup from a world, as the program's launch has one
//! (`world.rs`): the chain and Romacs's definitions, which depend only on
//! the test's `Boot`. The first test process to ask for a boot has its
//! world built, by this executable running `BUILDER` alone, whatever the
//! asking test did before it asked, and every later one maps it and takes the startup steps in its own
//! process (`World::for_test`). A test then takes the session's steps
//! itself (`startup::resume_loadup`), after anything of its own process
//! (a private HOME), as a restored launch does. A world is keyed by this
//! executable and records every file its boot read, so a rebuilt
//! executable or an edited Lisp file builds it again. `--gnu-lisp`, whose
//! launch has no world, boots from source in every process. Anywhere else
//! (libtest's threads, a process that already maps an image, a refused
//! restore, `ROMACS_WORLD=off`) the boot runs from source, and answers the
//! same.
//!
//! Shared by the library's unit tests (lib.rs) and the program's (main.rs),
//! each executable with worlds of its own.
use crate::loadup::Loadup;
use crate::startup::{self, Launch};
use romacs_vm::Vm;
use romacs_vm::world::arena;
use romacs_vm::world::store::{self, World};

/// What a test's boot depends on: the launch, the frame of WIDTH by HEIGHT
/// with cells of LINE by COLUMN, the collection floor and whether the echo
/// area has a host. A world a boot.
#[derive(Clone, Copy, Debug)]
pub struct Boot {
    pub launch: Launch,
    pub frame: (u32, u32, u32, u32),
    pub floor: Option<usize>,
    pub echo_area: bool,
}

impl Boot {
    /// `--loadup` on the tests' 1200x800 frame of 20x10 cells.
    pub const LOADUP: Boot = Boot { launch: Launch::Loadup, frame: (1200, 800, 20, 10), floor: None, echo_area: false };
    /// `--gnu-lisp` on the same frame.
    pub const GNU_ONLY: Boot = Boot { launch: Launch::GnuOnly, ..Boot::LOADUP };

    /// The world's recipe, under GNU's Lisp in DIR.
    fn recipe(self, dir: &std::path::Path) -> Vec<String> {
        let (width, height, line, column) = self.frame;
        vec!["romacs-vm-gui unit tests".into(), format!("launch {:?}", self.launch),
             format!("geometry {width} {height} {line} {column}"), format!("floor {:?}", self.floor),
             format!("echo-area {}", self.echo_area), format!("lisp {}", dir.display()),
             startup::lisp_subdirs_recipe(dir)]
    }

    /// The arguments a builder of this `--loadup` boot's world runs this
    /// executable with: the one test, and the boot in a filter of its own,
    /// which names no test.
    fn builder_args(self) -> Vec<std::ffi::OsString> {
        let (width, height, line, column) = self.frame;
        let floor = self.floor.map_or("-".into(), |floor| floor.to_string());
        ["--exact".into(), "--nocapture".into(), BUILDER.into(),
         format!("{BUILDER_BOOT}{width} {height} {line} {column} {floor} {}", self.echo_area)].map(Into::into).into()
    }

    /// The boot ARGS, `builder_args`, name.
    fn asked_for(args: impl IntoIterator<Item = std::ffi::OsString>) -> Option<Boot> {
        let args: Vec<_> = args.into_iter().filter_map(|arg| arg.into_string().ok()).collect();
        let fields: Vec<&str> = args.iter().find_map(|arg| arg.strip_prefix(BUILDER_BOOT))?.split(' ').collect();
        let &[width, height, line, column, floor, echo_area] = fields.as_slice() else { return None };
        let number = |field: &str| field.parse().ok();
        Some(Boot { frame: (number(width)?, number(height)?, number(line)?, number(column)?),
                    floor: floor.parse().ok(), echo_area: echo_area == "true", ..Boot::LOADUP })
    }
}

/// The test that is a world's builder when its arguments name a boot.
const BUILDER: &str = "test_world::a_builder_boots_what_its_arguments_name";
const BUILDER_BOOT: &str = "world of boot ";

/// BOOT's VM after the chain and Romacs's definitions, with the chain's
/// report: from its world when this process can map one, else from source.
///
/// # Panics
///
/// When the boot fails.
pub fn chain(boot: Boot) -> (Vm, Loadup) {
    let dir = startup::lisp_root(&startup::lisp_dir()).unwrap();
    // `--gnu-lisp' has no world, as its launch has none (main.rs: worlds
    // are `--loadup''s), and no per-process steps a restore would take
    // again (`romacs-world-restart'): its session takes GNU's at session time.
    if boot.launch == Launch::GnuOnly {
        return booted(boot, &dir, false).unwrap();
    }
    // In this executable's profile directory (it is in PROFILE/deps).
    let exe = std::env::current_exe().unwrap();
    let store = exe.parent().and_then(std::path::Path::parent).unwrap().join("romacs-vm-gui-test-worlds");
    World::for_test(store, &boot.recipe(&dir), || boot.builder_args(), || booted(boot, &dir, true))
        .unwrap_or_else(|| booted(boot, &dir, false).unwrap())
}

/// Restore the shared loadup world, then start this test's private session.
/// Set the frame before running the session steps, just as a restored launch does.
#[cfg(test)]
pub(crate) fn session(frame: (u32, u32, u32, u32), name: &str) -> (Vm, startup::Started) {
    let (mut vm, loadup) = chain(Boot::LOADUP);
    crate::test_home::private_home(&mut vm, name);
    if frame != Boot::LOADUP.frame {
        let (width, height, line, column) = frame;
        vm.set_frame_geometry(width, height, line, column).unwrap();
    }
    let started = startup::resume_loadup(&mut vm, Launch::Loadup, loadup).unwrap();
    (vm, started)
}

/// A finished session in its editable scratch buffer.
#[cfg(test)]
pub(crate) fn editor(frame: (u32, u32, u32, u32), name: &str) -> Vm {
    let (mut vm, started) = session(frame, name);
    vm.eval_source("(setq inhibit-startup-screen t)").unwrap();
    startup::finish_loadup(&mut vm, &started).unwrap();
    vm
}

/// BOOT's chain from source, recording for a world when WORLD.
fn booted(boot: Boot, dir: &std::path::Path, world: bool) -> Result<(Vm, Loadup), String> {
    let mut vm = Vm::new();
    if world {
        // GNU's dump point, as the launch's builder ends (`world::build`):
        // the chain leaves its startup steps, which no world can capture,
        // to each restored process (`romacs-world-restart`).
        romacs_vm::host::end_at_dump_point();
        vm.world_begin();
    }
    let (width, height, line, column) = boot.frame;
    vm.set_frame_geometry(width, height, line, column)?;
    if let Some(floor) = boot.floor {
        vm.set_collection_floor(floor);
    }
    if boot.echo_area {
        vm.set_echo_area_host(true);
    }
    let loadup = startup::initialize_chain(&mut vm, boot.launch, None, dir)?;
    startup::install_session_definitions(&mut vm, boot.launch, dir)?;
    Ok((vm, loadup))
}

/// Named by `BUILDER`. A builder ends inside `chain`.
#[test]
fn a_builder_boots_what_its_arguments_name() {
    if let Some(boot) = Boot::asked_for(std::env::args_os()) {
        let _booted = chain(boot);
        panic!("a builder of {boot:?} built no world");
    }
    for boot in [Boot::LOADUP, Boot { frame: (1000, 700, 24, 9), floor: Some(1), echo_area: true, ..Boot::LOADUP }] {
        let read = Boot::asked_for(boot.builder_args()).unwrap();
        assert_eq!(format!("{read:?}"), format!("{boot:?}"));
    }
}

/// A step of the boot that a world cannot capture leaves no world, and each
/// test here then boots from source and passes, only slower.
#[test]
fn a_loadup_boot_is_restored_from_its_world() {
    // Asked before the boot: a restore gives new blocks another range.
    let restorable = romacs_vm::host::one_test_process() && arena::serves_heap() && !store::disabled();
    let restored = std::thread::Builder::new().stack_size(64 << 20).spawn(|| {
        let _booted = chain(Boot::LOADUP);
        arena::mapped_image().is_some()
    }).unwrap().join().unwrap();
    assert_eq!(restored, restorable, "restored from a world; `test world:' above says why not");
}
