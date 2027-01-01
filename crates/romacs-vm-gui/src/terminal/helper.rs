//! Terminal helper process: `romacs-vm-gui --terminal-helper SHELL`.
//!
//! One process per terminal: owns the PTY, the shell, and the Alacritty
//! emulator. Its standard input is its control socket, over which it is
//! handed the socket of each conversation, in Protocol v5.

use std::borrow::Cow;
use std::collections::HashMap;
use std::io::Write;
use std::os::fd::{AsFd, OwnedFd};
use std::os::unix::net::UnixStream;
use std::sync::{Arc, mpsc};
use std::time::Duration;

use alacritty_terminal::event::{Event, EventListener, WindowSize};
use alacritty_terminal::event_loop::{EventLoop, EventLoopSender, Msg};
use alacritty_terminal::sync::FairMutex;
use alacritty_terminal::term::{Config, TermMode};
use alacritty_terminal::tty::ToWinsize;
use alacritty_terminal::vte::ansi::{CursorShape, KeyboardModes, Rgb};
use alacritty_terminal::{Term, tty};
use romacs_record::{Decoder, Hello, Reader, channel, record};

use super::proto::{self, Damage, State, kind};
use super::publication::{Publisher, Wanted};
use super::sideband::{self, Directory};
use super::tap::Tap;

enum Wake {
    Terminal,
    Conversation(UnixStream),
    Record(u64, record::Record, Vec<OwnedFd>),
    Written(u64),
    Gone(u64),
    ControlClosed,
}

#[derive(Clone)]
struct Listener(mpsc::Sender<Event>, crossbeam_channel::Sender<()>);

impl EventListener for Listener {
    fn send_event(&self, event: Event) {
        if matches!(
            event,
            Event::PtyWrite(_)
                | Event::TextAreaSizeRequest(_)
                | Event::ColorRequest(_, _)
                | Event::Title(_)
                | Event::ResetTitle
                | Event::ClipboardStore(_, _)
                | Event::Bell
                | Event::Exit
        ) {
            let _ = self.0.send(event);
        }
        let _ = self.1.try_send(());
    }
}

fn read_size(reader: &mut Reader<'_>) -> Option<WindowSize> {
    let size = WindowSize {
        num_cols: reader.u16().ok()?,
        num_lines: reader.u16().ok()?,
        cell_width: reader.u16().ok()?,
        cell_height: reader.u16().ok()?,
    };
    let usable = romacs_vm::check_terminal_size(size.num_cols, size.num_lines).is_ok();
    (usable && size.cell_width != 0 && size.cell_height != 0 && reader.is_empty())
        .then_some(size)
}

fn cell_pixels(size: WindowSize) -> [u32; 2] {
    [size.cell_width, size.cell_height].map(u32::from)
}

fn narrow<T: TryFrom<usize> + Default>(value: usize) -> T {
    T::try_from(value).unwrap_or_default()
}

fn default_rgb(index: usize) -> Rgb {
    let [r, g, b] = proto::default_color(index);
    Rgb { r, g, b }
}

fn cursor_shape_wire(shape: CursorShape, visible: bool) -> u8 {
    if !visible {
        return 4;
    }
    match shape {
        CursorShape::Block => 0,
        CursorShape::Underline => 1,
        CursorShape::Beam => 2,
        CursorShape::HollowBlock => 3,
        CursorShape::Hidden => 4,
    }
}

/// A fresh random token for OSC 7577 (`OSC7577_TOKEN`), or None.
fn resume_token() -> Option<String> {
    use std::io::Read;
    let mut bytes = [0u8; 16];
    std::fs::File::open("/dev/urandom").and_then(|mut random| random.read_exact(&mut bytes)).ok()?;
    Some(data_encoding::HEXLOWER.encode(&bytes))
}

/// This machine's name, for telling a remote OSC 7 host from a local one.
#[cfg(target_os = "linux")]
fn local_host() -> String {
    std::fs::read_to_string("/proc/sys/kernel/hostname").map(|name| name.trim().to_owned()).unwrap_or_default()
}

/// This machine's name (uname's nodename), for telling a remote OSC 7 host
/// from a local one.
#[cfg(target_os = "macos")]
fn local_host() -> String { rustix::system::uname().nodename().to_string_lossy().into_owned() }

/// Process PID's working directory, by /proc.
#[cfg(target_os = "linux")]
fn read_proc_cwd(pid: i32) -> Option<String> {
    std::fs::read_link(format!("/proc/{pid}/cwd"))
        .ok()
        .and_then(|path| path.into_os_string().into_string().ok())
}

/// Process PID's working directory, by `proc_pidinfo`: macOS has no /proc.
#[cfg(target_os = "macos")]
fn read_proc_cwd(pid: i32) -> Option<String> {
    let size = std::mem::size_of::<libc::proc_vnodepathinfo>();
    let mut info = std::mem::MaybeUninit::<libc::proc_vnodepathinfo>::zeroed();
    // UNSAFE(no crate in Cargo.lock wraps libproc's proc_pidinfo)
    // SAFETY: INFO is SIZE writable bytes; the call fills at most SIZE of them,
    // and a zeroed proc_vnodepathinfo is a valid value of its plain C fields.
    let info = unsafe {
        let filled = libc::proc_pidinfo(pid, libc::PROC_PIDVNODEPATHINFO, 0, info.as_mut_ptr().cast(), size.try_into().ok()?);
        (usize::try_from(filled).ok()? == size).then(|| info.assume_init())?
    };
    let path: Vec<u8> = info.pvi_cdir.vip_path.as_flattened().iter().map(|&c| c.cast_unsigned()).take_while(|&b| b != 0).collect();
    String::from_utf8(path).ok().filter(|path| !path.is_empty())
}

struct Terminal {
    term: Arc<FairMutex<Term<Listener>>>,
    channel: EventLoopSender,
    events: mpsc::Receiver<Event>,
    finished: mpsc::Receiver<()>,
    running: bool,
    size: WindowSize,
    child: Option<romacs_keeper::spawn::Pidfd>,
    foreground: Option<(std::fs::File, i32)>,
    title: Option<String>,
    directory: Directory,
    local_host: String,
    sideband: sideband::Shared,
    bell: u64,
    clipboard: Option<String>,
}

fn open_pty(
    shell: &str,
    size: WindowSize,
    cwd: Option<std::path::PathBuf>,
    kept: Option<(OwnedFd, OwnedFd)>,
    token: Option<&str>,
) -> Result<tty::Pty, String> {
    let mut env = HashMap::new();
    env.insert("TERM".into(), "xterm-256color".into());
    env.insert("COLORTERM".into(), "truecolor".into());
    env.insert("TERM_PROGRAM".into(), "romacs".into());
    if let Some(token) = token {
        env.insert("OSC7577_TOKEN".into(), token.into());
    }
    let shell = if shell.is_empty() {
        std::env::var("SHELL").ok().filter(|s| !s.is_empty()).unwrap_or_else(|| "/bin/sh".into())
    } else {
        shell.into()
    };
    let options = tty::Options {
        shell: Some(tty::Shell::new(shell, vec!["-i".into()])),
        working_directory: cwd,
        drain_on_exit: true,
        env,
    };
    match kept {
        Some((master, slave)) => {
            rustix::termios::tcsetwinsize(&master, size.to_winsize()).map_err(|e| e.to_string())?;
            tty::from_fd(&options, 0, master, slave)
        }
        None => tty::new(&options, size, 0),
    }
    .map_err(|e| e.to_string())
}

impl Terminal {
    fn start(shell: &str, size: WindowSize, wake: crossbeam_channel::Sender<()>, kept: Option<(OwnedFd, OwnedFd)>) -> Result<Self, String> {
        let (events_tx, events) = mpsc::channel();
        let listener = Listener(events_tx, wake.clone());
        let term = Arc::new(FairMutex::new(Term::new(
            Config {
                scrolling_history: romacs_vm::TERMINAL_HISTORY,
                kitty_keyboard: true,
                kitty_keyboard_mask: KeyboardModes::DISAMBIGUATE_ESC_CODES | KeyboardModes::REPORT_ALL_KEYS_AS_ESC,
                ..Config::default()
            },
            &size,
            listener.clone(),
        )));
        let cwd = std::env::current_dir().ok();
        let token = resume_token();
        let pty = open_pty(shell, size, cwd.clone(), kept, token.as_deref())?;
        let shell_pid = pty.child().id().cast_signed();
        let foreground = pty.file().try_clone().ok().map(|master| (master, shell_pid));
        let child = romacs_keeper::spawn::Pidfd::open(shell_pid).map_err(|e| e.to_string())?;
        let mut event_loop = EventLoop::new(term.clone(), listener.clone(), pty, true, false).map_err(|e| e.to_string())?;
        let sideband = sideband::Shared::default();
        sideband::lock(&sideband).cell = cell_pixels(size);
        event_loop.set_tap(Box::new(Tap::new(token, sideband.clone(), listener)));
        let channel = event_loop.channel();
        let handle = event_loop.spawn();
        let (done, finished) = mpsc::channel();
        std::thread::spawn(move || {
            drop(handle.join());
            let _ = done.send(());
            let _ = wake.try_send(());
        });
        Ok(Self {
            term, channel, events, finished, running: true, size, child: Some(child), foreground,
            title: None, directory: Directory::new(cwd.and_then(|p| p.into_os_string().into_string().ok())),
            local_host: local_host(), sideband, bell: 0, clipboard: None,
        })
    }

    fn input(&self, bytes: Vec<u8>) {
        if !bytes.is_empty() {
            let _ = self.channel.send(Msg::Input(Cow::Owned(bytes)));
        }
    }

    fn input_if_screen_gen(&self, expected_gen: u64, bytes: Vec<u8>) {
        if !bytes.is_empty() {
            let _ = self.channel.send(Msg::InputIfScreenGen(expected_gen, Cow::Owned(bytes)));
        }
    }

    fn drain_events(&mut self) -> bool {
        let mut changed = false;
        while let Ok(event) = self.events.try_recv() {
            match event {
                Event::PtyWrite(text) => self.input(text.into_bytes()),
                Event::TextAreaSizeRequest(format) => self.input(format(self.size).into_bytes()),
                Event::ColorRequest(index, format) => {
                    let color = {
                        let term = self.term.lock();
                        if index < proto::COLORS {
                            term.colors()[index].unwrap_or_else(|| default_rgb(index))
                        } else {
                            default_rgb(index)
                        }
                    };
                    self.input(format(color).into_bytes());
                }
                Event::Title(title) => {
                    self.title = Some(title);
                    changed = true;
                }
                Event::ResetTitle => {
                    self.title = None;
                    changed = true;
                }
                Event::Bell => {
                    self.bell = self.bell.saturating_add(1);
                    changed = true;
                }
                Event::ClipboardStore(_, text) => {
                    self.clipboard = Some(text);
                    changed = true;
                }
                Event::Exit => {
                    self.running = false;
                    changed = true;
                }
                _ => {}
            }
        }
        if self.finished.try_recv().is_ok() {
            self.running = false;
            changed = true;
        }
        changed
    }

    fn resize(&mut self, size: WindowSize, publisher: Option<&mut Publisher>) {
        // Growing rows precedes column reflow, including on reattachment.
        if !self.running || size == self.size || romacs_vm::check_terminal_size(self.size.num_cols, size.num_lines).is_err() {
            return;
        }
        let mut term = self.term.lock();
        if self.channel.send(Msg::Resize(size)).is_err() {
            return;
        }
        self.size = size;
        let lineage = sideband::lock(&self.sideband).resize(&mut term, size, cell_pixels(size));
        if let Some(publisher) = publisher {
            let (primary, alternate) = term.grids_mut();
            publisher.resized(lineage, primary, alternate);
        }
    }

    /// Whether the shell is in the foreground, and the foreground process
    /// with its working directory (else the shell's).
    fn probe(&self) -> (bool, Option<(i32, String)>) {
        let Some((master, shell_pid)) = self.foreground.as_ref().filter(|_| self.running) else { return (false, None) };
        let fg_pid = rustix::termios::tcgetpgrp(master).ok().map(|g| g.as_raw_nonzero().get());
        let probe = fg_pid
            .and_then(|pid| Some((pid, read_proc_cwd(pid)?)))
            .or_else(|| Some((*shell_pid, read_proc_cwd(*shell_pid)?)));
        (fg_pid == Some(*shell_pid), probe)
    }

    /// The shell's foreground state, and whether the directory changed.
    fn foreground_info(&mut self) -> (bool, bool) {
        let (shell_fg, probe) = self.probe();
        (shell_fg, self.directory.adopt(probe, &self.sideband, &self.local_host))
    }

    fn publish_rows(&mut self, publisher: &mut Publisher, history: bool, revision: u64) -> Option<Damage> {
        let (shell_foreground, probe) = self.probe();
        let mut term = self.term.lock();
        // Under the lock the tap parses with, so the directory is as current as the sideband.
        self.directory.adopt(probe, &self.sideband, &self.local_host);
        let mode = *term.mode();
        let active_alt = mode.contains(TermMode::ALT_SCREEN);
        let screen_gen = term.screen_gen();
        let cursor_shape = cursor_shape_wire(term.cursor_style().shape, mode.contains(TermMode::SHOW_CURSOR));
        let mut side = sideband::lock(&self.sideband);
        let state = State {
            revision: 0,
            screen_gen,
            columns: self.size.num_cols,
            rows: self.size.num_lines,
            mode: mode.bits(),
            cursor_shape,
            running: self.running,
            shell_foreground,
            colors: (0..proto::COLORS)
                .filter_map(|i| term.colors()[i].map(|rgb| (narrow(i), [rgb.r, rgb.g, rgb.b])))
                .collect(),
            title: self.title.clone(),
            cwd: self.directory.path.clone(),
            bell: self.bell,
            clipboard: self.clipboard.take(),
            side: side.publish(self.directory.host.clone()),
        };
        let wanted = Wanted { history, placeholders: term.has_placeholders() };
        let damage = publisher.capture(term.grids_mut(), active_alt, wanted, state, revision, &mut side.images);
        term.track_image_clears(side.images.newest_rows());
        damage
    }

    fn shutdown(&mut self) {
        use romacs_keeper::spawn::signal;
        let Some(child) = self.child.take() else { return };
        // The event loop's thread reaps the shell. On Linux the pidfd names
        // it for good; on macOS a signal goes by pid once its queue says it
        // has not exited, so one sent just as the shell exits and is
        // reaped could reach a process given its pid in between.
        let _ = signal(&child, None, libc::SIGHUP);
        if self.finished.recv_timeout(Duration::from_secs(1)).is_err() {
            let _ = signal(&child, None, libc::SIGKILL);
            let _ = self.channel.send(Msg::Shutdown);
            let _ = self.finished.recv_timeout(Duration::from_millis(500));
        }
    }
}

struct Conversation {
    id: u64,
    stream: UnixStream,
    writer: crossbeam_channel::Sender<Damage>,
    version: u16,
    acked: bool,
    writing: bool,
    /// Nothing is sent yet, so the screen goes first, without its history.
    screen_first: bool,
    publisher: Publisher,
    fds: Vec<OwnedFd>,
}

impl Drop for Conversation {
    fn drop(&mut self) {
        let _ = self.stream.shutdown(std::net::Shutdown::Both);
    }
}

fn send(stream: &mut UnixStream, kind: u16, payload: &[u8]) -> bool {
    let mut wire = Vec::new();
    record::encode(0, proto::CLASS, kind, payload, &mut wire);
    stream.write_all(&wire).is_ok()
}

impl Conversation {
    fn open(id: u64, mut stream: UnixStream, wake: &crossbeam_channel::Sender<Wake>) -> Option<Self> {
        let mut wire = Vec::new();
        Hello { epoch: 0, pid: std::process::id(), classes: vec![proto::helper_class()] }
            .record()
            .encode_into(&mut wire);
        stream.write_all(&wire).ok()?;
        listen(id, stream.try_clone().ok()?, wake.clone());
        let writer = write_publications(id, stream.try_clone().ok()?, wake.clone());
        Some(Self {
            id,
            stream,
            writer,
            version: 0,
            acked: true,
            writing: false,
            screen_first: true,
            publisher: Publisher::default(),
            fds: Vec::new(),
        })
    }

    fn acknowledge(&mut self, payload: &[u8]) -> bool {
        let mut reader = Reader(payload);
        if reader.u64().ok() != Some(self.publisher.sent()) || !reader.is_empty() {
            return false;
        }
        self.acked = true;
        true
    }

    fn publish(&mut self, terminal: &mut Terminal, revision: &mut u64) -> bool {
        let next = *revision + 1;
        let Some(mut damage) = terminal.publish_rows(&mut self.publisher, !self.screen_first, next) else {
            return true;
        };
        if !damage.header_fits() {
            self.publisher = Publisher::default();
            let Some(fresh) = terminal.publish_rows(&mut self.publisher, !self.screen_first, next) else {
                return false;
            };
            damage = fresh;
        }
        *revision = next;
        self.acked = false;
        self.writing = true;
        self.screen_first = false;
        self.writer.try_send(damage).is_ok()
    }
}

fn write_publications(id: u64, mut stream: UnixStream, wake: crossbeam_channel::Sender<Wake>) -> crossbeam_channel::Sender<Damage> {
    let (writer, pending) = crossbeam_channel::bounded::<Damage>(1);
    std::thread::spawn(move || {
        while let Ok(damage) = pending.recv() {
            if !damage.write_frames(|kind, bytes| send(&mut stream, kind, bytes)) {
                let _ = wake.send(Wake::Gone(id));
                return;
            }
            let _ = wake.send(Wake::Written(id));
        }
    });
    writer
}

fn listen(id: u64, stream: UnixStream, wake: crossbeam_channel::Sender<Wake>) {
    std::thread::spawn(move || {
        let (mut decoder, mut buffer) = (Decoder::default(), vec![0u8; 1 << 16]);
        let mut fds = Vec::new();
        'read: while let Ok(count @ 1..) = channel::receive(&stream, &mut buffer, &mut fds) {
            decoder.push(&buffer[..count]);
            loop {
                match decoder.pop() {
                    Ok(Some(record)) => {
                        if wake.send(Wake::Record(id, record, std::mem::take(&mut fds))).is_err() {
                            break 'read;
                        }
                    }
                    Ok(None) => break,
                    Err(_) => break 'read,
                }
            }
        }
        let _ = wake.send(Wake::Gone(id));
    });
}

#[derive(Default)]
struct Helper {
    terminal: Option<Terminal>,
    conversation: Option<Conversation>,
    conversations: u64,
    revision: u64,
    dirty: bool,
    foreground: bool,
}

impl Helper {
    fn handle_open(
        &mut self,
        id: u64,
        size: WindowSize,
        shell: &str,
        notify: &crossbeam_channel::Sender<()>,
        slave: &mut Option<OwnedFd>,
    ) -> Result<(), String> {
        let Some(talk) = self.conversation.as_mut().filter(|t| t.id == id) else { return Ok(()) };
        match &mut self.terminal {
            Some(terminal) => terminal.resize(size, Some(&mut talk.publisher)),
            None => match Terminal::start(shell, size, notify.clone(), talk.fds.drain(..).next().zip(slave.take())) {
                Ok(started) => self.terminal = Some(started),
                Err(error) => return Err(format!("Cannot start {shell}: {error}")),
            },
        }
        talk.fds.clear();
        self.dirty = true;
        Ok(())
    }

    fn record(
        &mut self,
        id: u64,
        record: record::Record,
        fds: Vec<OwnedFd>,
        shell: &str,
        notify: &crossbeam_channel::Sender<()>,
        slave: &mut Option<OwnedFd>,
    ) -> Result<bool, String> {
        let Some(talk) = self.conversation.as_mut().filter(|t| t.id == id) else { return Ok(true) };
        let mut r = Reader(&record.payload);
        talk.fds.extend(fds);
        match record.kind {
            _ if talk.version == 0 => {
                talk.version = Hello::read(&record)
                    .ok()
                    .and_then(|theirs| romacs_record::hello::agree(&proto::helper_class(), &theirs.classes).version().ok())
                    .unwrap_or(0);
                if talk.version == 0 {
                    self.conversation = None;
                }
            }
            kind::OPEN => {
                if let Some(size) = read_size(&mut r) {
                    self.handle_open(id, size, shell, notify, slave)?;
                }
            }
            kind::INPUT => {
                if let Some(terminal) = &self.terminal {
                    terminal.input(record.payload);
                    self.dirty = true;
                }
            }
            kind::INPUT_GEN => {
                if let Some(terminal) = &self.terminal
                    && let Ok(expected_gen) = r.u64()
                {
                    terminal.input_if_screen_gen(expected_gen, r.0.to_vec());
                    self.dirty = true;
                }
            }
            kind::ACK => self.dirty |= talk.acknowledge(&record.payload),
            kind::REFRESH => {
                talk.publisher = Publisher::default();
                talk.acked = true;
                talk.screen_first = false;
                self.dirty = true;
            }
            kind::CLOSE => return Ok(false),
            _ => {}
        }
        Ok(true)
    }

    fn publish(&mut self) {
        let Some(terminal) = &mut self.terminal else { return };
        self.dirty |= terminal.drain_events();
        let (now, cwd_changed) = terminal.foreground_info();
        self.dirty |= cwd_changed || std::mem::replace(&mut self.foreground, now) != now;
        if let Some(talk) = self.conversation.as_mut().filter(|c| c.version != 0 && c.acked && !c.writing && self.dirty) {
            self.dirty = talk.screen_first;
            if !talk.publish(terminal, &mut self.revision) {
                self.conversation = None;
            }
        }
    }

    fn idle_tick(&self) -> Option<Duration> {
        let attached = self.conversation.is_some();
        let running = self.terminal.as_ref().is_some_and(|t| t.running);
        (attached && running).then_some(Duration::from_millis(500))
    }
}

fn accept(control: UnixStream, wake: crossbeam_channel::Sender<Wake>) {
    std::thread::spawn(move || {
        let mut current = None::<UnixStream>;
        let mut byte = [0u8; 16];
        loop {
            let mut fds = Vec::new();
            match channel::receive(&control, &mut byte, &mut fds) {
                Ok(1..) => {
                    for fd in fds {
                        let stream = UnixStream::from(fd);
                        let Ok(newest) = stream.try_clone() else { continue };
                        if let Some(old) = current.replace(newest) {
                            let _ = old.shutdown(std::net::Shutdown::Both);
                        }
                        let _ = wake.send(Wake::Conversation(stream));
                    }
                }
                _ => break,
            }
        }
        if let Some(stream) = current {
            let _ = stream.shutdown(std::net::Shutdown::Both);
        }
        let _ = wake.send(Wake::ControlClosed);
    });
}

/// The control socket this helper was started with as its standard input,
/// and the PTY slave where its spawner made one, its standard output. Both
/// are null from here on: no child inherits them, a second call finds no
/// socket, and the PTY closes with its shell.
fn take_ends() -> std::io::Result<(UnixStream, Option<OwnedFd>)> {
    use std::io::IsTerminal;
    if rustix::net::sockopt::socket_type(std::io::stdin())? != rustix::net::SocketType::STREAM {
        return Err(std::io::ErrorKind::InvalidInput.into());
    }
    let control = romacs_vm::host::take_control_socket()?;
    let output = std::io::stdout();
    if !output.is_terminal() { return Ok((control.into(), None)); }
    let slave = output.as_fd().try_clone_to_owned()?;
    rustix::stdio::dup2_stdout(std::fs::File::options().write(true).open("/dev/null")?)?;
    Ok((control.into(), Some(slave)))
}

/// Run a helper for SHELL (empty for the user's `$SHELL`) until closed.
///
/// # Errors
/// Returns an error if standard input is no control socket or spawning the
/// shell fails.
pub fn run(shell: &str) -> Result<(), String> {
    let (control, mut slave) = take_ends().map_err(|error| format!("a terminal helper needs its control socket as standard input: {error}"))?;
    let (wake, woken) = crossbeam_channel::unbounded();
    let (notify, notified) = crossbeam_channel::bounded(1);
    accept(control, wake.clone());
    let mut helper = Helper::default();
    loop {
        let tick = helper.idle_tick().map_or_else(crossbeam_channel::never, crossbeam_channel::after);
        let event = crossbeam_channel::select_biased! {
            recv(woken) -> command => Some(command.unwrap_or(Wake::ControlClosed)),
            recv(notified) -> _ => Some(Wake::Terminal),
            recv(tick) -> _ => None,
        };
        match event {
            Some(Wake::Terminal) => helper.dirty = true,
            Some(Wake::Conversation(stream)) => {
                helper.conversations += 1;
                helper.conversation = Conversation::open(helper.conversations, stream, &wake);
            }
            Some(Wake::Record(id, record, fds)) => {
                if !helper.record(id, record, fds, shell, &notify, &mut slave)? {
                    break;
                }
            }
            Some(Wake::Written(id)) => {
                if let Some(talk) = helper.conversation.as_mut().filter(|t| t.id == id) {
                    talk.writing = false;
                }
            }
            Some(Wake::Gone(id)) => {
                if helper.conversation.as_ref().is_some_and(|c| c.id == id) {
                    helper.conversation = None;
                }
            }
            Some(Wake::ControlClosed) => break,
            None => {}
        }
        helper.publish();
    }
    if let Some(terminal) = &mut helper.terminal {
        terminal.shutdown();
    }
    Ok(())
}
