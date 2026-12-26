use super::StartupInput;
use crate::host_types::FrontendKey::{self, Character, Keysym};
use crate::render_thread::RenderApp;
use crate::thread_comm::{
    ConfigCommand, EmacsComms, FrameRef, InputCutoff, InputEvent, InputInterrupt, RenderCommand, ThreadComms, WindowCommand,
};
use romacs_display_protocol::TransportModifierBit::Ctrl;
use romacs_display_protocol::busy_logo::BusyMark;
use romacs_display_protocol::frame_time::EventTime;
use romacs_display_protocol::key_edge::KeyEdge;
use std::sync::Arc;
use winit::event::{ElementState, Ime, KeyEvent, WindowEvent};
use winit::keyboard::{Key, KeyCode, KeyLocation, ModifiersState, NamedKey, PhysicalKey};
use winit::window::WindowId;

const WINDOW: WindowId = WindowId::from_raw(1);
const FRAME: u64 = 0x42;
const F7: FrontendKey = Keysym(0xffc4);

fn key(code: KeyCode, logical: Key, state: ElementState, is_synthetic: bool) -> WindowEvent {
    let event = KeyEvent {
        physical_key: PhysicalKey::Code(code),
        logical_key: logical.clone(),
        text: None,
        location: KeyLocation::Standard,
        state,
        repeat: false,
        text_with_all_modifiers: None,
        key_without_modifiers: logical,
    };
    WindowEvent::KeyboardInput { device_id: None, event, is_synthetic }
}

fn f7(state: ElementState, is_synthetic: bool) -> WindowEvent {
    key(KeyCode::F7, Key::Named(NamedKey::F7), state, is_synthetic)
}

fn x(state: ElementState) -> WindowEvent {
    key(KeyCode::KeyX, Key::Character("x".into()), state, false)
}

fn control(state: ElementState) -> WindowEvent {
    key(KeyCode::ControlLeft, Key::Named(NamedKey::Control), state, false)
}

fn modifiers(state: ModifiersState) -> WindowEvent {
    WindowEvent::ModifiersChanged(state.into())
}

/// The traced X11 start: F7 is down as the window gains the focus.
fn traced() -> Vec<WindowEvent> {
    vec![
        WindowEvent::Focused(false),
        WindowEvent::Focused(true),
        f7(ElementState::Pressed, true),
        modifiers(ModifiersState::empty()),
        modifiers(ModifiersState::empty()),
        f7(ElementState::Pressed, false),
        f7(ElementState::Released, false),
    ]
}

/// An app whose `WINDOW` is up, its frame's name still in the queue: a
/// session's first window.
fn app() -> (RenderApp, EmacsComms) {
    let (emacs, render) = ThreadComms::new().split();
    let mut app = RenderApp::new(render, 800, 600, "test".to_string());
    app.frame_windows.primary_winit_id = Some(WINDOW);
    ask(&emacs, RenderCommand::Window(WindowCommand::AdoptPrimaryFrame { frame: FrameRef::Frame(FRAME) }));
    (app, emacs)
}

/// The evaluator asks COMMAND while the GPU starts.
fn ask(emacs: &EmacsComms, command: RenderCommand) {
    emacs.cmd_tx.try_send(command).unwrap();
}

/// EVENTS come while the GPU starts, and it is up with the window focused
/// or not.
fn start(app: &mut RenderApp, events: impl IntoIterator<Item = WindowEvent>, focused: bool) {
    let mut input = StartupInput::default();
    for event in events {
        input.hold(event, app.comms.arrival());
    }
    assert!(!app.process_startup_commands());
    assert!(!app.finish_startup(WINDOW, focused, input, None));
}

#[derive(Debug, PartialEq)]
enum Heard {
    Focus(bool, u64),
    Key(FrontendKey, u32, bool, u64),
    Edge(KeyEdge),
}

fn heard(emacs: &EmacsComms) -> Vec<Heard> {
    let bare = |event| if let InputEvent::Tracked { event, .. } = event { *event } else { event };
    emacs.input_rx.try_iter().map(bare).map(|event| match event {
        InputEvent::WindowFocus { focused, emacs_frame_id } => Heard::Focus(focused, emacs_frame_id),
        InputEvent::Key { key, modifiers, pressed, emacs_frame_id } => Heard::Key(key, modifiers, pressed, emacs_frame_id),
        InputEvent::KeyEdge(edge) => Heard::Edge(edge),
        other => panic!("not of the keyboard: {other:?}"),
    }).collect()
}

/// The held press replayed at focus is no command, the real one is, and
/// the focus the events tell is not told again. The loss X11 opens the
/// window with is no focus change.
#[test]
fn a_key_typed_as_the_window_opens_is_heard_once() {
    let (mut app, emacs) = app();
    start(&mut app, traced(), true);
    assert_eq!(heard(&emacs), [
        Heard::Focus(true, FRAME),
        Heard::Key(F7, 0, true, FRAME),
        Heard::Key(F7, 0, false, FRAME),
    ]);
}

/// The keys go nowhere, not to the frame selected in place of theirs.
#[test]
fn a_frame_deleted_while_starting_leaves_its_input_to_no_other() {
    let (mut app, emacs) = app();
    ask(&emacs, RenderCommand::Window(WindowCommand::DestroyWindow { frame: FrameRef::Frame(FRAME) }));
    ask(&emacs, RenderCommand::Window(WindowCommand::RealizeFrame {
        frame: FrameRef::Frame(FRAME + 1), width: 640, height: 480, title: "replacement".into(),
        adopt_primary: false, request: None,
    }));
    start(&mut app, traced(), true);
    assert_eq!(heard(&emacs), []);
    assert_eq!(app.frame_windows.primary_event_frame_id(), FRAME + 1);
}

#[test]
fn a_chord_and_composed_text_keep_their_order_behind_a_focus_no_event_told() {
    let (mut app, emacs) = app();
    start(&mut app, [
        modifiers(ModifiersState::CONTROL),
        x(ElementState::Pressed),
        x(ElementState::Released),
        modifiers(ModifiersState::empty()),
        WindowEvent::Ime(Ime::Commit("λ".into())),
        x(ElementState::Pressed),
    ], true);
    assert_eq!(heard(&emacs), [
        Heard::Focus(true, FRAME),
        Heard::Key(Character('x'), Ctrl.mask(), true, FRAME),
        Heard::Key(Character('x'), Ctrl.mask(), false, FRAME),
        Heard::Key(Character('λ'), 0, true, FRAME),
        Heard::Key(Character('x'), 0, true, FRAME),
    ]);
}

#[test]
fn a_focus_lost_while_starting_lets_go_of_what_was_held() {
    let (mut app, emacs) = app();
    ask(&emacs, RenderCommand::Config(ConfigCommand::KeyEdges(true)));
    start(&mut app, [
        WindowEvent::Focused(true),
        control(ElementState::Pressed),
        modifiers(ModifiersState::CONTROL),
        modifiers(ModifiersState::empty()),
        WindowEvent::Focused(false),
    ], false);
    let heard = heard(&emacs);
    assert_eq!(heard[0], Heard::Focus(true, FRAME), "no loss without its gain");
    assert!(matches!(heard[1], Heard::Edge(KeyEdge { code: Some("ControlLeft"), pressed: true, .. })), "{heard:?}");
    assert_eq!(heard[2..], [Heard::Edge(KeyEdge::RESET), Heard::Focus(false, FRAME)]);
    assert_eq!((app.modifiers, app.edge_modifier_keys), (0, 0));
}

/// A quit hook that takes every `x`, and the evaluator's discards.
struct Hook(Arc<InputCutoff>);

impl InputInterrupt for Hook {
    fn interrupt(&self, event: &InputEvent) -> bool {
        matches!(event, InputEvent::Key { key: Character('x'), .. })
    }
    fn input_generation(&self) -> u64 { self.0.current() }
    fn busy_marks(&self, _: EventTime) -> Vec<BusyMark> { Vec::new() }
}

/// `discard-input` drops what was typed before it, which quits nothing
/// either, and what is typed after it keeps the time it was typed.
#[test]
fn a_discard_while_starting_drops_only_what_came_before_it() {
    let (mut app, emacs) = app();
    let cutoff = Arc::new(InputCutoff::default());
    app.comms.input_interrupt = Some(Arc::new(Hook(cutoff.clone())));
    let mut input = StartupInput::default();
    input.hold(x(ElementState::Pressed), app.comms.arrival());
    input.hold(WindowEvent::Ime(Ime::Commit("λ".into())), app.comms.arrival());
    cutoff.discard_now();
    let typed = app.comms.arrival();
    input.hold(f7(ElementState::Pressed, false), typed);
    assert!(!app.finish_startup(WINDOW, false, input, None));
    let queued: Vec<_> = emacs.input_rx.try_iter().collect();
    assert_eq!(queued.iter().map(|event| cutoff.is_discarded(event)).collect::<Vec<_>>(), [true, true, false]);
    let InputEvent::Tracked { delivery, event } = &queued[2] else { panic!("undated: {:?}", queued[2]) };
    assert!(matches!(**event, InputEvent::Key { key: F7, pressed: true, .. }));
    assert_eq!(delivery.ingress(), Some(typed.at));
}

#[test]
fn only_the_keyboards_events_are_held() {
    let arrival = app().0.comms.arrival();
    let mut input = StartupInput::default();
    input.hold(WindowEvent::PointerLeft {
        device_id: None,
        position: None,
        primary: true,
        kind: winit::event::PointerKind::Mouse,
    }, arrival);
    input.hold(WindowEvent::RedrawRequested, arrival);
    assert!(input.into_events().is_empty());
}
