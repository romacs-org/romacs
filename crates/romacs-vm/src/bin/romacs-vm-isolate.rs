//! A bare worker isolate (`Vm::bare_worker`), serving the spawner on the
//! control socket `--isolate 0` says is its standard input (`romacs_vm::isolate`).
//! The GUI binary is the worker for its own launches; this one is for tests
//! and embedders whose VM is bare.
use romacs_vm::Vm;

fn main() {
    if let Err(error) = run() {
        // HOST(escape): stdout and stderr are sends another process reads
        eprintln!("romacs-vm-isolate: {error}");
        // HOST(escape): ends the process: its parent sees the status
        std::process::exit(1);
    }
}

fn run() -> Result<(), String> {
    let mut args = std::env::args().skip(1);
    let (mut isolate, mut parent) = (false, None);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--isolate" => {
                if args.next().as_deref() != Some("0") { return Err("--isolate takes 0, its standard input".into()); }
                isolate = true;
            }
            "--parent" => parent = Some(args.next().ok_or("missing parent pid")?.parse::<i32>().map_err(|e| e.to_string())?),
            "--bare" => {}
            other => return Err(format!("unsupported worker argument {other}")),
        }
    }
    if !isolate { return Err("--isolate 0 required".into()); }
    let socket = romacs_vm::isolate_worker_socket(parent)?;
    let mut vm = Vm::bare_worker()?;
    vm.serve_isolate(socket, "bare")?;
    vm.shutdown_background_processes()
}
