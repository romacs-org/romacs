//! `--isolate 0`: this binary as a worker isolate (`romacs_vm::isolate`,
//! lisp/vm/isolate.el). The worker boots as its spawner did: `--world
//! STORE KEY` adopts that exact world and refuses any other; with
//! `--live-image-fd GENERATION` too, the live image of its spawner's
//! session made from that world at that write generation
//! (lisp/vm/live-image.el), or the world when that image cannot be had: it
//! takes it from the first packet on its control socket, queued there by its spawner before
//! it started (`romacs_vm::isolate_take_live_image`);
//! `--source` runs the GNU loadup chain from source, `--bare` is a VM with
//! `*scratch*` current and the Lisp prelude alone (`Vm::bare_worker`);
//! `--compiled-store DIR` loads compiled Lisp from the store its spawner
//! loads from. It then serves the spawner on that socket, its standard
//! input as it starts (the 0), until the spawner's bye, its death, or SIGTERM.
use romacs_vm::Vm;
use std::path::PathBuf;

enum Boot { World(PathBuf, [u8; 32]), Live { generation: u32, store: PathBuf, key: [u8; 32] }, Source, Bare }

/// HEX, 64 hexadecimal digits, as a key.
fn key(hex: &str) -> Result<[u8; 32], String> {
    let mut key = [0u8; 32];
    if hex.len() != 64 || !hex.bytes().all(|digit| digit.is_ascii_hexdigit()) { return Err("world key must be 64 hexadecimal digits".into()); }
    for (i, byte) in key.iter_mut().enumerate() {
        *byte = u8::from_str_radix(&hex[2 * i..2 * i + 2], 16).map_err(|e| e.to_string())?;
    }
    Ok(key)
}

struct Start { parent: Option<i32>, boot: Boot, compiled: Option<PathBuf> }

fn parse(args: Vec<String>) -> Result<Start, String> {
    let mut args = args.into_iter();
    let (mut isolate, mut parent, mut boot, mut compiled, mut live) = (false, None, None, None, None);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--isolate" => {
                if args.next().as_deref() != Some("0") { return Err("--isolate takes 0, its standard input".into()); }
                isolate = true;
            }
            "--parent" => parent = Some(args.next().ok_or("missing parent pid")?.parse::<i32>().map_err(|e| e.to_string())?),
            "--world" => {
                let store = PathBuf::from(args.next().ok_or("missing world store")?);
                boot = Some(Boot::World(store, key(&args.next().ok_or("missing world key")?)?));
            }
            romacs_vm::ISOLATE_LIVE_IMAGE_FD => {
                let generation = args.next().ok_or("missing generation")?.parse::<u32>().map_err(|e| e.to_string())?;
                if live.replace(generation).is_some() { return Err("one live image at most".into()); }
            }
            "--compiled-store" => compiled = Some(PathBuf::from(args.next().ok_or("missing compiled store")?)),
            "--source" => boot = Some(Boot::Source),
            "--bare" => boot = Some(Boot::Bare),
            other => return Err(format!("unsupported worker argument {other}")),
        }
    }
    if !isolate { return Err("--isolate 0 required".into()); }
    let boot = match (boot.ok_or("a boot is required: --world, --source or --bare")?, live) {
        (Boot::World(store, key), Some(generation)) => Boot::Live { generation, store, key },
        (_, Some(_)) => return Err("a live image needs the --world it was made from".into()),
        (boot, None) => boot,
    };
    Ok(Start { parent, boot, compiled })
}

/// Run as a worker with ARGS (after `--isolate`, which the caller saw).
/// On the main thread, before the evaluator exists, so it inherits them:
/// the process's name (`romacs-worker`, for `ps`, `pgrep` and any CPU
/// policy that pins processes by name), the worker priority, and, for a
/// world boot, the compiled Lisp its spawner loads.
pub fn run(args: Vec<String>) -> Result<(), String> {
    let Start { parent, boot, compiled } = parse(args)?;
    let socket = romacs_vm::isolate_worker_socket(parent)?;
    let _ = romacs_vm::host::set_thread_name("romacs-worker");
    romacs_vm::host::lower_priority(romacs_vm::host::Priority::Worker);
    if let (Boot::World(..) | Boot::Live { .. }, Some(store)) = (&boot, compiled) {
        super::batch::configure_worker_compiled_lisp(store);
    }
    super::spawn_evaluator(move || -> Result<(), String> {
        let (mut vm, name, socket) = boot_vm(boot, socket)?;
        super::batch::attach_cells(&mut vm);
        // A worker of a live image boots its own workers as its session did.
        vm.eval_source(&format!("(setq isolate-boot '{})", if name == "live" { "world" } else { name }))?;
        vm.serve_isolate(socket, name)?;
        vm.shutdown_background_processes()
    })?.join().map_err(|_| "isolate worker panicked".to_owned())?
}

/// The VM BOOT says, with the boot's name and SOCKET back; a world or live
/// image that cannot be had is refused to the spawner on SOCKET, which
/// settles this worker's jobs with it and boots no more from it.
fn boot_vm(boot: Boot, socket: std::os::fd::OwnedFd) -> Result<(Vm, &'static str, std::os::fd::OwnedFd), String> {
    match boot {
        Boot::Bare => Ok((Vm::bare_worker()?, "bare", socket)),
        Boot::Source => {
            let mut vm = Vm::new();
            vm.set_frame_geometry(80, 25, 1, 1)?;
            super::startup::drive_loadup(&mut vm, &super::startup::lisp_dir())?;
            Ok((vm, "source", socket))
        }
        Boot::World(store, key) => match super::world::adopt(&store, key) {
            Ok((vm, _carry)) => Ok((world_ready(*vm)?, "world", socket)),
            Err(reason) => refused(socket, format!("isolate world unavailable: {reason}")),
        },
        Boot::Live { generation, store, key } => match map_live(generation, &key, &socket)? {
            Ok(()) => match super::world::restore_live(&key, generation) {
                Ok(vm) => Ok((live_ready(*vm)?, "live", socket)),
                // Mapped, the image is this process's: it cannot adopt its
                // world now. The refusal names the image, which its spawner
                // starts no more workers from; its world stays.
                Err(reason) => refused(socket, format!("isolate live image unavailable: {reason}")),
            },
            // Nothing mapped yet (the image gone or another, say): its world serves.
            Err(reason) => {
                romacs_vm::host::event_line("romacs-worker", &serde_json::json!({"event": "live-image-unavailable", "reason": reason, "boot": "world"}));
                boot_vm(Boot::World(store, key), socket)
            }
        },
    }
}

/// Map the live image of world KEY at GENERATION, taken from SOCKET where
/// its spawner queued it. Why not, before anything is mapped: nothing
/// handed, or no image of that world at that generation. An error for a
/// first packet on SOCKET that is no such image.
fn map_live(generation: u32, key: &[u8; 32], socket: &std::os::fd::OwnedFd) -> Result<Result<(), String>, String> {
    use std::os::fd::AsFd;
    let handed = romacs_vm::isolate_take_live_image(socket.as_fd(), generation)?;
    Ok(handed.ok_or_else(|| "no live image was handed".to_owned())
        .and_then(|image| super::world::map_live(&image, &romacs_vm::world::save::live_key(key, generation))))
}

/// REASON said to the spawner on SOCKET, and returned.
fn refused<T>(socket: std::os::fd::OwnedFd, reason: String) -> Result<T, String> {
    romacs_vm::isolate_refuse(socket, &reason)?;
    Err(reason)
}

/// VM, adopted from a world, made a worker: the errors its world's build
/// noted said, as a source worker says its own, its restart run, and batch.
fn world_ready(mut vm: Vm) -> Result<Vm, String> {
    vm.world_reinit();
    super::startup::say_noted_lisp_errors(&mut vm)?;
    vm.eval_source("(romacs-world-restart)")?;
    // A worker is batch, whatever its world.
    vm.eval_source("(setq noninteractive t)")?;
    Ok(vm)
}

/// VM, adopted from a live image, made a worker: the session's own state,
/// buffers' directories and the environment lists, is kept, and startup is
/// not run again (the session ran it); what the session's process held is
/// dropped (`romacs--live-image-adopted`).
fn live_ready(mut vm: Vm) -> Result<Vm, String> {
    vm.live_reinit();
    vm.eval_source("(romacs--live-image-adopted)")?;
    vm.eval_source("(setq noninteractive t)")?;
    Ok(vm)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(list: &[&str]) -> Vec<String> {
        list.iter().map(ToString::to_string).collect()
    }

    /// A bare worker has `*scratch*` current before its prelude or any job
    /// runs Lisp, as GNU's `init_buffer_once` leaves a session (romacs#314).
    #[test]
    fn a_bare_boot_makes_scratch_current_before_lisp() {
        let (socket, _peer) = std::os::unix::net::UnixStream::pair().unwrap();
        let (mut vm, name, _socket) = boot_vm(Boot::Bare, socket.into()).unwrap();
        assert_eq!(name, "bare");
        let buffers = vm.eval_source("(list (mapcar #'buffer-name (buffer-list)) (buffer-name (make-indirect-buffer \"*scratch*\" \"ind\")))").unwrap();
        assert_eq!(buffers.display().unwrap(), r#"(("*scratch*") "ind")"#);
    }

    /// 64 bytes that are no hexadecimal digits are refused, a character
    /// across a pair of them too.
    #[test]
    fn a_world_key_is_hexadecimal_digits_alone() {
        assert_eq!(key(&"aB".repeat(32)), Ok([0xab; 32]));
        for bad in [format!("a\u{e9}{}", "0".repeat(61)), "+f".repeat(32), "0".repeat(63)] {
            assert_eq!(key(&bad), Err("world key must be 64 hexadecimal digits".into()), "{bad}");
        }
    }

    #[test]
    fn a_world_worker_is_given_its_spawners_compiled_store() {
        let key = "ab".repeat(32);
        let start = parse(args(&["--isolate", "0", "--parent", "7", "--world", "/w", &key, "--compiled-store", "/s"])).unwrap();
        assert!(matches!(start.boot, Boot::World(ref store, k) if store == std::path::Path::new("/w") && k == [0xab; 32]));
        assert_eq!(start.compiled.as_deref(), Some(std::path::Path::new("/s")));
        assert_eq!(start.parent, Some(7));
        assert!(parse(args(&["--isolate", "3", "--bare"])).is_err(), "the socket is standard input");
        let start = parse(args(&["--isolate", "0", "--world", "/w", &key])).unwrap();
        assert!(start.compiled.is_none());
        // A live image's worker is given the world it falls back to.
        let start = parse(args(&["--isolate", "0", "--live-image-fd", "4", "--world", "/w", &key])).unwrap();
        assert!(matches!(start.boot, Boot::Live { generation: 4, ref store, key: k } if store == std::path::Path::new("/w") && k == [0xab; 32]));
        assert!(parse(args(&["--isolate", "0", "--live-image-fd", "4", "--bare"])).is_err());
        assert!(parse(args(&["--isolate", "0", "--world", "/w", &key, "--live-image-fd", "4", "--live-image-fd", "4"])).is_err());
        assert!(parse(args(&["--isolate", "0", "--world", "/w", &key, "--live-image-fd"])).is_err());
        assert!(parse(args(&["--isolate", "0", "--bare", "--compiled-store"])).is_err());
    }
}
