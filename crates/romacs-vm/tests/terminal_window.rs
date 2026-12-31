//! What a terminal's window tells its program, and where it shows the grid.
#[path = "support/cells.rs"]
mod cells;
use romacs_vm::{TerminalBatch, TerminalHost, TerminalInputState, TerminalPublication, TerminalSize, Vm};
use std::cell::RefCell;
use std::rc::Rc;

include!("support/eval_ok.rs");

#[derive(Default)]
struct State {
    batch: Option<TerminalBatch>,
    revision: u64,
    exited: bool,
    sizes: Vec<TerminalSize>,
}

#[derive(Clone, Default)]
struct Host(Rc<RefCell<State>>);

impl TerminalHost for Host {
    fn create(&mut self, _: &str, _: &str, size: TerminalSize) -> Result<u64, String> {
        self.0.borrow_mut().sizes.push(size);
        Ok(1)
    }
    fn send(&mut self, _: u64, _: &[u8]) -> Result<(), String> { Ok(()) }
    fn resize(&mut self, _: u64, size: TerminalSize) -> Result<(), String> {
        self.0.borrow_mut().sizes.push(size);
        Ok(())
    }
    fn input_state(&mut self, _: u64) -> Result<TerminalInputState, String> {
        Ok(TerminalInputState { running: !self.0.borrow().exited, ..Default::default() })
    }
    fn changed_sessions(&mut self) -> Vec<u64> { if self.0.borrow().batch.is_some() { vec![1] } else { vec![] } }
    fn publication(&mut self, _: u64) -> Result<TerminalPublication, String> {
        Ok(TerminalPublication::Delta(Box::new(self.0.borrow_mut().batch.take().ok_or("nothing new")?)))
    }
    fn close(&mut self, _: u64) -> Result<(), String> { Ok(()) }
}

fn terminal() -> (Vm, Host) {
    let mut vm = Vm::new();
    let host = Host::default();
    vm.set_frame_geometry(800, 600, 20, 10).unwrap();
    cells::attach(&mut vm);
    vm.set_terminal_host(Some(Box::new(host.clone()))).unwrap();
    vm.set_device_scale(1.5);
    vm.eval_source(r#"(set-buffer (get-buffer-create "t")) (setq truncate-lines t)
        (romacs--term-create "/bin/sh" "/" 80 24) (set-window-buffer (selected-window) (current-buffer))"#).unwrap();
    (vm, host)
}

/// The program prints TEXT on a grid of COLUMNS, its cursor at the end.
fn print(vm: &mut Vm, host: &Host, columns: u16, text: &str) { print_at(vm, host, columns, text, text.len()); }

fn print_at(vm: &mut Vm, host: &Host, columns: u16, text: &str, cursor: usize) {
    let mut state = host.0.borrow_mut();
    state.revision += 1;
    state.batch = Some(TerminalBatch { columns, ..TerminalBatch::full(state.revision, text, cursor, 0) });
    drop(state);
    assert!(vm.poll_terminal_output().unwrap());
}

fn show(vm: &mut Vm, width: u32) -> String {
    vm.set_frame_geometry(width, 600, 20, 10).unwrap();
    vm.frame_snapshot(width, 600).unwrap();
    eval(vm, "(window-hscroll)")
}

/// A program that draws up to the right edge leaves its cursor there. Until
/// it has drawn again in a narrower window, its old lines are too wide.
#[test]
fn a_narrower_window_shows_the_grid_from_its_left_edge() {
    for old in ["x".repeat(79), "漢".repeat(40)] {
        let (mut vm, host) = terminal();
        show(&mut vm, 800);
        print(&mut vm, &host, 80, &format!("top\n{old}"));
        assert_eq!(show(&mut vm, 800), "0");
        assert_eq!(show(&mut vm, 500), "0", "THE_OLD_LINES_ARE_NOT_FOLLOWED");
    }
}

/// A shell line longer than the grid is one line of the buffer, and
/// characters can be wider than their cells. Either pushes the cursor out of
/// the window. It is followed, and the left edge comes back once it fits.
#[test]
fn a_cursor_out_of_the_window_is_followed_and_let_go() {
    for long in ["x".repeat(90), "漢".repeat(60)] {
        let (mut vm, host) = terminal();
        print(&mut vm, &host, 80, &format!("top\n{long}"));
        assert_ne!(show(&mut vm, 800), "0", "THE_CURSOR_STAYS_IN_VIEW");
        print(&mut vm, &host, 80, &format!("top\n{}", "y".repeat(78)));
        assert_eq!(show(&mut vm, 800), "0", "THE_LEFT_EDGE_COMES_BACK");
    }
}

/// The program will not draw again, in a window made narrower after it ended.
#[test]
fn the_last_lines_of_an_ended_program_are_followed() {
    let (mut vm, host) = terminal();
    host.0.borrow_mut().exited = true;
    print(&mut vm, &host, 80, &"x".repeat(79));
    assert_eq!(show(&mut vm, 800), "0");
    assert_ne!(show(&mut vm, 500), "0");
}

/// While a window is made narrower its grid comes a little later. A long
/// shell line does not jump to its start and back in between.
#[test]
fn a_long_line_stays_where_it_is_until_the_new_grid_comes() {
    let (mut vm, host) = terminal();
    print(&mut vm, &host, 80, &"x".repeat(90));
    let before = show(&mut vm, 800);
    assert_eq!(show(&mut vm, 500), before);
    print(&mut vm, &host, 50, &"x".repeat(90));
    assert_eq!(show(&mut vm, 500), "44");
}

/// The cursor moves back in a line longer than the grid. What it is on would
/// be cut at the window's edge if the left edge came back too early.
#[test]
fn a_character_at_the_right_edge_is_never_cut_under_the_cursor() {
    for (width, at, on) in [(800, 80, "x"), (795, 79, "x"), (800, 79, "漢")] {
        let (mut vm, host) = terminal();
        let columns = u16::try_from(width / 10).unwrap();
        let line = format!("{}{on}{}", "x".repeat(at), "x".repeat(10));
        print(&mut vm, &host, columns, &line);
        assert_ne!(show(&mut vm, width), "0");
        print_at(&mut vm, &host, columns, &line, at);
        assert_ne!(show(&mut vm, width), "0", "{on} at {at} in {width}");
    }
}

#[test]
fn a_program_hears_the_cells_of_the_screen_its_window_is_on() {
    let (mut vm, host) = terminal();
    let cell = |host: &Host| host.0.borrow().sizes.last().map(|s| (s.cell_width, s.cell_height)).unwrap();
    assert_eq!(cell(&host), (15, 30), "AT_THE_START");
    show(&mut vm, 800);
    assert_eq!(cell(&host), (15, 30));
    vm.set_device_scale(2.0);
    show(&mut vm, 800);
    assert_eq!(cell(&host), (20, 40), "ON_ANOTHER_SCREEN");
    let told = host.0.borrow().sizes.len();
    show(&mut vm, 800);
    assert_eq!(host.0.borrow().sizes.len(), told, "TOLD_ONCE");
}
