use romacs_display_protocol::px;
use super::*;
use std::sync::Mutex;

#[derive(Default)]
struct Host {
    fail: Option<u32>,
    /// The views with a target: as the renderer's, no other takes a page or
    /// a draw.
    targets: std::collections::HashSet<u32>,
    log: Vec<String>,
    draws: Vec<DocumentDraw>,
}

impl Host {
    fn has_target(&self, id: u32) -> Result<(), String> {
        if self.targets.contains(&id) { Ok(()) } else { Err(format!("document surface {id} has no target")) }
    }
}

impl DocumentGpuHost for Host {
    fn document_target(&mut self, id: u32, logical: (u32, u32), scale: f32) -> Result<(u32, u32), String> {
        self.log.push(format!("target {id} {logical:?}"));
        self.targets.insert(id);
        Ok((px::extent(px::of(logical.0) * scale), px::extent(px::of(logical.1) * scale)))
    }
    fn document_page_upload(&mut self, id: u32, key: PageKey, _w: u32, _h: u32, _rgba: &[u8]) -> Result<(), String> {
        self.has_target(id)?;
        self.log.push(format!("upload {} {}", key.page, key.width));
        Ok(())
    }
    fn document_page_drop(&mut self, _id: u32, key: PageKey) {
        self.log.push(format!("drop {}", key.page));
    }
    fn document_draw(&mut self, id: u32, draw: &DocumentDraw) -> Result<(), String> {
        self.has_target(id)?;
        if self.fail == Some(id) { return Err("draw refused".into()); }
        self.draws.push(draw.clone());
        Ok(())
    }
    fn document_free(&mut self, id: u32) {
        self.log.push(format!("free {id}"));
        self.targets.remove(&id);
    }
}

/// What a tick did: whether a view was redrawn, and whether one scrolls.
struct Ticked {
    redrawn: bool,
    moving: bool,
}

impl DocumentStore {
    /// A pass of the loop at NOW, then the frame of a window showing every
    /// view.
    fn tick(&mut self, now: Instant, host: &mut Host) -> Ticked {
        let before = host.draws.len();
        self.serve(now, host);
        self.draw(now, |_| true, host);
        Ticked { redrawn: host.draws.len() > before, moving: !self.gliding().is_empty() }
    }
}

struct NoPending;
impl Pending for NoPending {
    fn cancel(&self) {}
}

/// Renders every page at once, white, and remembers what was asked, and
/// in what order: `render PAGE` or `sizes`. Its pages are all 576 x 776
/// points, unless `real` gives each page's size. A render of page `hold`
/// waits in `held` until a test finishes it.
#[derive(Default)]
struct Source {
    asked: Mutex<Vec<(PageKey, bool)>>,
    calls: Mutex<Vec<String>>,
    pages: usize,
    real: Option<Vec<(f32, f32)>>,
    hold: Option<u32>,
    sizes_release: Option<Mutex<Receiver<()>>>,
    held: Mutex<Vec<Box<dyn FnOnce() + Send>>>,
}

type Done = Box<dyn FnOnce(Result<Picture, String>) + Send>;

/// A page narrower and shorter than the first.
const SMALL: (f32, f32) = (300.0, 400.0);

impl PageSource for Source {
    fn render(&self, key: PageKey, ahead: bool, done: Box<dyn FnOnce(Result<Picture, String>) + Send>) -> Box<dyn Pending> {
        self.asked.lock().unwrap().push((key, ahead));
        self.calls.lock().unwrap().push(format!("render {}", key.page));
        let finish = move |done: Done| done(Ok(Picture { width: key.width, height: 1, rgba: vec![255; key.width as usize * 4] }));
        if self.hold == Some(key.page) {
            self.held.lock().unwrap().push(Box::new(move || finish(done)));
        } else {
            finish(done);
        }
        Box::new(NoPending)
    }
    fn link_at(&self, page: u32, _x: f32, _y: f32) -> Option<DocumentEvent> {
        Some(DocumentEvent::Link { page: Some(page + 1), y: None, uri: None })
    }
    fn select(&self, page: u32, _from: (f32, f32), _to: (f32, f32)) -> Result<(String, Vec<PageRect>), String> {
        Ok((format!("text of {page}"), vec![[0.0, 0.0, 10.0, 10.0]]))
    }
    fn page_sizes(&self) -> Result<Vec<(f32, f32)>, String> {
        self.calls.lock().unwrap().push("sizes".to_owned());
        if let Some(release) = &self.sizes_release {
            release.lock().unwrap().recv_timeout(Duration::from_secs(10)).unwrap();
        }
        Ok(self.real.clone().unwrap_or_else(|| vec![(576.0, 776.0); self.pages]))
    }
}

/// A document of PAGES pages, as an open of SOURCE yields it.
fn opening(source: Arc<Source>, pages: u32) -> Opening {
    Opening { source, pages, first_page: (576.0, 776.0) }
}

fn source(pages: usize) -> Arc<Source> {
    Arc::new(Source { pages, ..Source::default() })
}

/// A view of a 10-page document whose pages SMALL names are `SMALL`, opening.
fn opened_uneven(small: &[usize]) -> (DocumentStore, Arc<Source>, Host, Instant) {
    let real = (1..=10).map(|page| if small.contains(&page) { SMALL } else { (576.0, 776.0) }).collect();
    opening_source(Source { pages: 10, real: Some(real), ..Source::default() })
}

/// A view of SOURCE's document, opening at page 1's size, 576 x 776.
fn opening_source(source: Source) -> (DocumentStore, Arc<Source>, Host, Instant) {
    let mut store = DocumentStore::default();
    let source = Arc::new(source);
    store.create(1, (600, 800));
    store.sender().send(Message::Opened(1, Ok(opening(source.clone(), 10)))).unwrap();
    (store, source, Host::default(), Instant::now())
}

fn opened(pages: usize) -> (DocumentStore, Arc<Source>, Host, Instant) {
    let mut store = DocumentStore::default();
    let source = self::source(pages);
    store.create(1, (600, 800));
    store.sender().send(Message::Opened(1, Ok(opening(source.clone(), u32::try_from(pages).unwrap())))).unwrap();
    let mut host = Host::default();
    let now = Instant::now();
    store.tick(now, &mut host);
    store.tick(now, &mut host);
    (store, source, host, now)
}

#[test]
fn document_replies_wake_the_render_loop_without_a_poll() {
    let mut store = DocumentStore::default();
    let (wake, notifications) = channel();
    store.wake_with(move || wake.send(()).unwrap());
    store.create(1, (600, 800));
    let sender = store.sender();
    sender.send(Message::Opened(1, Ok(opening(source(1), 1)))).unwrap();
    notifications.try_recv().expect("opened");
    store.serve(Instant::now(), &mut Host::default());
    notifications.try_recv().expect("first picture");
    assert!(matches!(store.receiver.try_recv(), Ok(Message::Picture(1, _, Ok(_)))));
}

#[test]
fn clamped_scroll_does_not_claim_a_later_layout() {
    for (page, lines) in [(1, -1.0), (10, 1.0)] {
        for layout in [DocumentChange::Zoom(1.1), DocumentChange::Resize { width: 660, height: 800 }] {
            let (mut store, _, mut host, now) = opened(10);
            store.update(1, DocumentChange::Goto { page, y: None, center: false, sequence: 3 });
            store.tick(now, &mut host);
            store.tick(now, &mut host); // Take the last page's pictures.
            store.take_events();
            store.update(1, DocumentChange::Scroll { lines, pages: 0.0 });
            assert!(!store.tick(now, &mut host).redrawn);
            assert!(store.take_events().is_empty());
            store.update(1, layout);
            store.tick(now, &mut host);
            let events = store.take_events();
            assert!(matches!(events.as_slice(), [(1, DocumentEvent::Moved(p))] if p.goto == Some(0)), "{page}: {events:?}");
        }
    }
}

#[test]
fn a_clamped_scroll_keeps_the_jump_or_zoom_in_the_same_frame() {
    let (mut store, _, mut host, now) = opened(10);
    store.take_events();
    store.wheel(1, -40.0);
    store.update(1, DocumentChange::Zoom(1.1));
    store.tick(now, &mut host);
    assert!(matches!(store.take_events().as_slice(), [(1, DocumentEvent::Moved(p))] if p.goto == Some(0)));
    store.update(1, DocumentChange::Goto { page: 1, y: None, center: false, sequence: 7 });
    store.update(1, DocumentChange::Scroll { lines: -1.0, pages: 0.0 });
    store.tick(now, &mut host);
    assert!(matches!(store.take_events().as_slice(), [(1, DocumentEvent::Moved(p))] if p.goto == Some(7)));
}

#[test]
fn an_unchanged_jump_still_answers_the_latest_request() {
    let (mut store, _, mut host, now) = opened(10);
    assert!(matches!(store.take_events().last(), Some((1, DocumentEvent::Moved(place))) if place.goto == Some(0)));
    for sequence in [7, 9] {
        store.update(1, DocumentChange::Goto { page: 1, y: None, center: false, sequence });
    }
    store.tick(now, &mut host);
    assert!(matches!(store.take_events().as_slice(), [(1, DocumentEvent::Moved(place))] if place.page == 1 && place.goto == Some(9)));
    store.update(1, DocumentChange::Invert(true));
    store.tick(now, &mut host);
    assert!(store.take_events().is_empty());
    store.update(1, DocumentChange::Goto { page: 1, y: None, center: false, sequence: 10 });
    store.wheel(1, 45.0);
    store.tick(now, &mut host);
    assert!(matches!(store.take_events().as_slice(), [(1, DocumentEvent::Moved(place))] if place.top > 0.0 && place.goto.is_none()));
    store.update(1, DocumentChange::Zoom(1.1));
    store.tick(now, &mut host);
    assert!(matches!(store.take_events().as_slice(), [(1, DocumentEvent::Moved(place))] if place.goto == Some(0)));
}

#[test]
fn opening_tells_lisp_and_draws_the_first_page() {
    let (mut store, source, host, _) = opened(10);
    let events = store.take_events();
    assert!(events.contains(&(1, DocumentEvent::Ready { pages: 10, edition: None })));
    assert!(matches!(events.last(), Some((1, DocumentEvent::Moved(place))) if place.page == 1));
    let draw = host.draws.last().unwrap();
    assert_eq!(draw.pages[0].key.page, 1);
    let asked = source.asked.lock().unwrap();
    assert!(asked.iter().any(|(k, ahead)| k.page == 1 && !ahead));
    assert!(asked.iter().any(|(k, ahead)| k.page == 2 && *ahead));
}

/// Tick while the store says it is busy, as the render loop does, and
/// expect view 1 to have its pages' own sizes then.
fn until_sized(store: &mut DocumentStore, host: &mut Host, now: Instant) {
    for _ in 0..500 {
        if !store.busy() {
            break;
        }
        store.tick(now, host);
        std::thread::sleep(Duration::from_millis(2));
    }
    assert_eq!(store.docs[&1].sizes_from, Sizes::Settled, "idle before the page sizes came");
}

#[test]
fn the_first_page_is_asked_for_before_every_page_size() {
    let (mut store, source, mut host, now) = opened_uneven(&[2]);
    store.tick(now, &mut host);
    assert!(store.take_events().contains(&(1, DocumentEvent::Ready { pages: 10, edition: None })), "ready at once, sizes unread");
    assert_eq!(source.calls.lock().unwrap().first().map(String::as_str), Some("render 1"));
    assert!(!source.calls.lock().unwrap().iter().any(|call| call == "sizes"), "no sizes before a page is shown");
    until_sized(&mut store, &mut host, now);
    let calls = source.calls.lock().unwrap().clone();
    assert_eq!(calls.iter().filter(|call| *call == "sizes").count(), 1, "{calls:?}");
    assert_eq!(store.docs[&1].sizes[1], SMALL, "the real sizes replace the estimate");
}

#[test]
fn real_sizes_keep_the_page_shown() {
    let (mut store, _, mut host, now) = opened_uneven(&[2]);
    store.update(1, DocumentChange::Goto { page: 7, y: Some(50.0), center: false, sequence: 1 });
    store.tick(now, &mut host);
    let (before, top) = (store.docs[&1].place().unwrap(), store.docs[&1].top);
    until_sized(&mut store, &mut host, now);
    let (after, moved) = (store.docs[&1].place().unwrap(), store.docs[&1].top);
    assert!(moved < top - 100.0, "page 2 shrank, so page 7 moved up the column: {top} -> {moved}");
    assert_eq!((after.page, after.top.round()), (before.page, before.top.round()));
}

/// A page gone to keeps its gap above it at the top when the page before it
/// changes size, and an unmoved view keeps the gap above page 1.
#[test]
fn real_sizes_keep_the_gap_above_the_page_gone_to() {
    let (mut store, _, mut host, now) = opened_uneven(&[6]);
    store.update(1, DocumentChange::Goto { page: 7, y: None, center: false, sequence: 1 });
    store.tick(now, &mut host);
    until_sized(&mut store, &mut host, now);
    let doc = &store.docs[&1];
    assert!((doc.column.tops[6] - doc.top - layout::GAP).abs() < 0.01, "page 7 a gap below the top");
    let (mut store, _, mut host, now) = opened_uneven(&[3]);
    store.tick(now, &mut host);
    until_sized(&mut store, &mut host, now);
    assert!(store.docs[&1].top.abs() < f32::EPSILON, "page 1 still a gap below the top");
}

#[test]
fn a_scroll_under_way_goes_on_when_the_sizes_come() {
    let (mut store, _, mut host, now) = opened(10);
    store.update(1, DocumentChange::Scroll { lines: 0.0, pages: 5.0 });
    store.tick(now, &mut host);
    let ahead = store.docs[&1].target - store.docs[&1].top;
    let mut real = vec![(576.0, 776.0); 10];
    real[1] = SMALL;
    store.sized(1, Ok(real));
    let doc = &store.docs[&1];
    assert!(ahead > 1000.0 && (doc.target - doc.top - ahead).abs() < 0.01, "{ahead} to go, then {}", doc.target - doc.top);
}

#[test]
fn a_scroll_eases_to_its_target_and_then_tells_where_it_is() {
    let (mut store, _, mut host, now) = opened(10);
    store.take_events();
    store.update(1, DocumentChange::Scroll { lines: 0.0, pages: 3.0 });
    let mut at = now;
    let mut frames = 0;
    loop {
        at += Duration::from_millis(8);
        frames += 1;
        if !store.tick(at, &mut host).moving || frames > 200 {
            break;
        }
        assert!(store.take_events().is_empty(), "nothing told while it moves");
    }
    assert!(frames > 5 && frames < 120, "eased over {frames} frames");
    let events = store.take_events();
    // Three screens down (2160 px) the top third is on page 4 (tops 12, 800, 1588, 2376).
    assert!(matches!(events.as_slice(), [(1, DocumentEvent::Moved(place))] if place.page == 4 && place.goto.is_none()));
}

/// View 1's place after scrolling five screens for 48 ms, each 8 ms ticked
/// at TICKS instants TWICE over, as by more windows showing it or faster
/// ones, scrolled on by a line half way.
fn scrolled(ticks: u32, twice: bool) -> f32 {
    let (mut store, _, mut host, now) = opened(10);
    store.update(1, DocumentChange::Scroll { lines: 0.0, pages: 5.0 });
    store.tick(now, &mut host);
    for step in 1..=6 * ticks {
        let at = now + Duration::from_millis(8) * step / ticks;
        for _ in 0..=u32::from(twice) { store.tick(at, &mut host); }
        if step == 3 * ticks { store.update(1, DocumentChange::Scroll { lines: 1.0, pages: 0.0 }); }
    }
    store.docs[&1].top
}

#[test]
fn a_scroll_goes_as_far_however_often_it_is_ticked() {
    let once = scrolled(1, false);
    // 3640 px on, 48 ms at a time constant of 55 ms.
    assert!((1900.0..2300.0).contains(&once), "{once}");
    for (ticks, twice) in [(1, true), (10, false), (80, true)] {
        let often = scrolled(ticks, twice);
        assert!((once - often).abs() < 1.0, "{ticks} ticks a frame, twice {twice}: {often}, not {once}");
    }
}

#[test]
fn a_scroll_ticked_again_at_one_instant_draws_nothing_more() {
    let (mut store, _, mut host, now) = opened(10);
    store.update(1, DocumentChange::Scroll { lines: 0.0, pages: 5.0 });
    for at in [now, now + Duration::from_millis(8)] {
        // The pages it comes to are asked for, taken and drawn.
        for _ in 0..3 { store.tick(at, &mut host); }
        let (top, draws) = (store.docs[&1].top, host.draws.len());
        for _ in 0..10 { assert!(store.tick(at, &mut host).moving); }
        assert_eq!((store.docs[&1].top.to_bits(), host.draws.len()), (top.to_bits(), draws));
    }
}

/// A key midway sends the scroll farther: the next frame goes on from where
/// the last one left it, as far as its own time takes it, whenever the loop
/// heard of the key. Defects: it starts over from where it began, or from the
/// loop's pass, and so stands still for a while.
#[test]
fn a_new_goal_midway_goes_on_from_the_last_frame() {
    let (mut store, _, mut host, now) = opened(10);
    store.update(1, DocumentChange::Scroll { lines: 0.0, pages: 2.0 });
    for step in 0..5 { store.tick(now + Duration::from_millis(8) * step, &mut host); }
    let before = store.docs[&1].top;
    store.update(1, DocumentChange::Scroll { lines: 0.0, pages: 2.0 });
    store.serve(now + Duration::from_millis(39), &mut host);
    assert_eq!(store.docs[&1].top.to_bits(), before.to_bits(), "a frame alone moves it");
    store.draw(now + Duration::from_millis(40), |_| true, &mut host);
    let doc = &store.docs[&1];
    let step = (doc.target - before) * (1.0 - (-8.0_f32 / 55.0).exp());
    assert!((doc.top - before - step).abs() < 1.0, "{} on, not {step}", doc.top - before);
}

/// Frames stop for a while midway, and then a key sends the scroll elsewhere,
/// or the pages are laid out anew: it goes there from where it is, from about
/// now on. Defect: the new way starts at the last frame's time, so its first
/// frame shows nearly all of it, or the loop ends it at once as overdue.
#[test]
fn a_new_goal_after_a_stall_starts_about_now() {
    let page = |pages| DocumentChange::Scroll { lines: 0.0, pages };
    for change in [page(2.0), page(-1.0), DocumentChange::Zoom(1.1)] {
        let (mut store, _, mut host, now) = opened(10);
        let at = |ms| now + Duration::from_millis(ms);
        store.update(1, page(2.0));
        for ms in [0, 16] { store.tick(at(ms), &mut host); }
        store.update(1, change.clone());
        let before = store.docs[&1].top;
        let way = store.docs[&1].target - before;
        store.serve(at(500), &mut host);
        store.draw(at(508), |_| true, &mut host);
        let gone = (store.docs[&1].top - before) / way;
        assert!((0.1..0.2).contains(&gone), "{change:?}: {gone} of its way in one frame");
    }
}

/// The frame of a window that does not show a view that scrolls leaves it
/// alone, even past the scroll's end: it would take the last step from the
/// window that shows it.
#[test]
fn a_frame_without_the_view_neither_moves_nor_draws_it() {
    let (mut store, _, mut host, now) = opened(10);
    store.update(1, DocumentChange::Scroll { lines: 0.0, pages: 2.0 });
    for ms in [0, 8, 16] { store.tick(now + Duration::from_millis(ms), &mut host); }
    let (top, draws) = (store.docs[&1].top, host.draws.len());
    store.draw(now + Duration::from_secs(1), |_| false, &mut host);
    assert_eq!((store.docs[&1].top.to_bits(), host.draws.len()), (top.to_bits(), draws));
    assert_eq!(store.gliding(), HashSet::from([1]));
}

/// A page made ahead comes while the view stands still: the picture is what
/// it was, so no frame is owed.
#[test]
fn a_page_made_ahead_draws_nothing() {
    let (mut store, source, mut host, now) = opening_source(Source { pages: 10, hold: Some(3), ..Source::default() });
    for _ in 0..500 {
        store.tick(now, &mut host);
        if store.docs[&1].sizes_from == Sizes::Settled { break; }
        std::thread::sleep(Duration::from_millis(2));
    }
    store.tick(now, &mut host);
    let draws = host.draws.len();
    for finish in source.held.lock().unwrap().drain(..) { finish(); }
    store.tick(now, &mut host);
    assert!(store.docs[&1].held.iter().any(|key| key.page == 3), "it is kept for later");
    assert_eq!(host.draws.len(), draws);
    store.update(1, DocumentChange::Goto { page: 3, y: None, center: false, sequence: 1 });
    store.tick(now, &mut host);
    assert_eq!(host.draws.last().unwrap().pages.first().map(|page| page.key.page), Some(3), "it is there once scrolled to");
    assert_eq!(source.asked.lock().unwrap().iter().filter(|(key, _)| key.page == 3).count(), 1);
}

/// A loop held up past the whole scroll still tells where the view is.
#[test]
fn a_scroll_one_late_tick_ends_tells_its_place() {
    let (mut store, _, mut host, now) = opened(10);
    store.take_events();
    store.update(1, DocumentChange::Scroll { lines: 0.0, pages: 3.0 });
    store.tick(now, &mut host);
    for late in [5, 6] { store.tick(now + Duration::from_secs(late), &mut host); }
    assert!(matches!(store.take_events().as_slice(), [(1, DocumentEvent::Moved(place))] if place.page == 4));
}

/// The views come in no fixed order: try enough pairs to meet both.
#[test]
fn a_jump_is_told_while_another_view_scrolls() {
    for pair in 0..16 {
        let (mut store, _, mut host, now) = opened(10);
        let (scrolling, jumping) = (2 * pair + 2, 2 * pair + 3);
        for id in [scrolling, jumping] {
            store.create(id, (600, 800));
            store.sender().send(Message::Opened(id, Ok(opening(source(10), 10)))).unwrap();
        }
        for _ in 0..3 { store.tick(now, &mut host); }
        store.take_events();
        store.update(scrolling, DocumentChange::Scroll { lines: 0.0, pages: 5.0 });
        store.update(jumping, DocumentChange::Goto { page: 3, y: None, center: false, sequence: 1 });
        store.tick(now + Duration::from_millis(8), &mut host);
        store.tick(now + Duration::from_millis(16), &mut host);
        assert!(matches!(store.take_events().as_slice(), [(id, DocumentEvent::Moved(place))] if *id == jumping && place.page == 3), "pair {pair}");
    }
}

#[test]
fn goto_before_opening_lands_once_open() {
    let mut store = DocumentStore::default();
    store.create(1, (600, 800));
    store.update(1, DocumentChange::Goto { page: 7, y: None, center: false, sequence: 1 });
    store.sender().send(Message::Opened(1, Ok(opening(source(10), 10)))).unwrap();
    let mut host = Host::default();
    store.tick(Instant::now(), &mut host);
    let moved = store.take_events().into_iter().find_map(|(_, e)| match e { DocumentEvent::Moved(p) => Some(p), _ => None });
    assert_eq!(moved.map(|p| (p.page, p.top)), Some((7, 0.0)));
}

#[test]
fn zoom_keeps_the_place_and_shows_the_old_picture_meanwhile() {
    let mut store = DocumentStore::default();
    store.create(1, (600, 800));
    store.sender().send(Message::Opened(1, Ok(opening(source(10), 10)))).unwrap();
    let mut host = Host::default();
    store.tick(Instant::now(), &mut host);
    store.tick(Instant::now(), &mut host);
    store.update(1, DocumentChange::Goto { page: 4, y: Some(100.0), center: false, sequence: 1 });
    store.update(1, DocumentChange::Zoom(2.0));
    store.tick(Instant::now(), &mut host);
    let place = store.take_events().into_iter().rev().find_map(|(_, e)| match e { DocumentEvent::Moved(p) => Some(p), _ => None }).unwrap();
    assert_eq!(place.page, 4);
    assert!((place.scale - 2.0).abs() < 0.01);
}

#[test]
fn marks_on_shown_pages_become_tints() {
    let (mut store, _, mut host, now) = opened(3);
    store.update(1, DocumentChange::Marks(vec![
        DocumentMark { page: 1, rect: [0.0, 0.0, 100.0, 20.0], color: [1.0, 1.0, 0.0, 0.4] },
        DocumentMark { page: 3, rect: [0.0, 0.0, 100.0, 20.0], color: [1.0, 1.0, 0.0, 0.4] },
    ]));
    store.tick(now, &mut host);
    let tints = &host.draws.last().unwrap().tints;
    assert_eq!(tints.iter().filter(|t| t.color.map(f32::to_bits) == [1.0f32, 1.0, 0.0, 0.4].map(f32::to_bits)).count(), 1);
}

#[test]
fn a_drag_selects_and_a_click_follows_a_link() {
    let (mut store, _, mut host, now) = opened(3);
    store.take_events();
    store.press(1, (0.2, 0.2));
    assert!(store.motion(1, (0.6, 0.3)));
    store.release(1);
    store.press(1, (0.5, 0.5));
    store.release(1);
    let mut events = Vec::new();
    for _ in 0..200 {
        store.tick(now, &mut host);
        events.extend(store.take_events());
        if events.len() >= 2 { break; }
        std::thread::sleep(Duration::from_millis(2));
    }
    assert!(events.iter().any(|(_, e)| matches!(e, DocumentEvent::Selected { page: 1, text, .. } if text == "text of 1")));
    assert!(events.iter().any(|(_, e)| matches!(e, DocumentEvent::Link { page: Some(2), .. })));
}

#[test]
fn pictures_past_the_limit_are_dropped_far_ones_first() {
    let (mut store, _, mut host, now) = opened(80);
    for page in 1..=60 {
        store.update(1, DocumentChange::Goto { page, y: None, center: false, sequence: 1 });
        store.tick(now, &mut host);
    }
    let held = store.docs[&1].held.len();
    assert!(held <= KEPT_PICTURES + 5, "held {held}");
    assert!(host.log.iter().any(|l| l == "drop 1"));
}

/// The GPU lost and a new renderer up: the view gets a target there and its
/// pages again, and a page still being rendered at the loss goes to the new
/// renderer, asked for once.
#[test]
fn a_view_draws_again_on_the_renderer_after_a_loss() {
    let (mut store, source, mut lost, now) = opening_source(Source { pages: 10, hold: Some(2), ..Source::default() });
    store.tick(now, &mut lost);
    store.tick(now, &mut lost);
    assert!(lost.log.iter().any(|l| l.starts_with("upload 1 ")), "{:?}", lost.log);
    store.renderer_lost();
    // Page 2 comes while there is no renderer.
    for finish in source.held.lock().unwrap().drain(..) { finish(); }
    let mut host = Host::default();
    store.tick(now, &mut host);
    store.tick(now, &mut host);
    let count = |what: &str| host.log.iter().filter(|l| l.starts_with(what)).count();
    assert_eq!((count("target 1 "), count("upload 1 "), count("upload 2 ")), (1, 1, 1), "{:?}", host.log);
    let asked = |page| source.asked.lock().unwrap().iter().filter(|(key, _)| key.page == page).count();
    assert_eq!((asked(1), asked(2)), (2, 1), "page 1's picture died with the renderer, page 2's was on its way");
    assert_eq!(host.draws.last().unwrap().pages[0].key.page, 1);
}

#[test]
fn the_last_view_releases_queued_and_late_openings_without_another_frame() {
    let mut store = DocumentStore::default();
    for late in [true, false] {
        store.create(1, (600, 800));
        let sender = store.sender();
        let book = source(1);
        let weak = Arc::downgrade(&book);
        let reply = Message::Opened(1, Ok(opening(book, 1)));
        if late {
            store.free(1, None);
            let _ = sender.send(reply);
        } else {
            sender.send(reply).unwrap();
            store.free(1, None);
        }
        assert!(weak.upgrade().is_none(), "opening still held, late={late}");
    }
}

#[test]
fn free_cancels_and_releases_the_target() {
    let (mut store, _, mut host, _) = opened(3);
    store.free(1, Some(&mut host));
    assert!(store.is_empty());
    assert_eq!(host.log.last().unwrap(), "free 1");
}

/// A place deeper down its page than the estimate's height is found on that
/// page once the real sizes come, not on the page the estimate put there.
#[test]
fn a_place_lisp_sent_the_view_to_is_found_again_in_the_real_sizes() {
    let real = std::iter::once((576.0, 776.0)).chain(std::iter::repeat_n((576.0, 1200.0), 9)).collect();
    let (mut store, _, mut host, now) = opening_source(Source { pages: 10, real: Some(real), ..Source::default() });
    store.update(1, DocumentChange::Goto { page: 7, y: Some(1000.0), center: false, sequence: 1 });
    store.tick(now, &mut host);
    until_sized(&mut store, &mut host, now);
    let doc = &store.docs[&1];
    let (page, y) = doc.column.page_at(doc.top).unwrap();
    assert_eq!((page + 1, y.round()), (7, 1000.0));
}

#[test]
fn a_centered_jump_keeps_its_point_when_the_preceding_page_shrinks() {
    let (mut store, _, mut host, now) = opened_uneven(&[6]);
    store.tick(now, &mut host);
    store.update(1, DocumentChange::Goto { page: 7, y: Some(60.0), center: true, sequence: 1 });
    let doc = &store.docs[&1];
    assert_eq!(doc.column.page_at(doc.top).unwrap().0 + 1, 6);
    until_sized(&mut store, &mut host, now);
    let doc = &store.docs[&1];
    let (page, y) = doc.column.page_at(doc.top + doc.surface().1 / 3.0).unwrap();
    assert_eq!((page + 1, y.round()), (7, 60.0));
}

#[test]
fn a_pending_jump_centers_in_the_resized_view_even_if_the_estimate_was_right() {
    let (mut store, _, mut host, now) = opened_uneven(&[]);
    store.tick(now, &mut host);
    store.update(1, DocumentChange::Goto { page: 7, y: Some(60.0), center: true, sequence: 1 });
    store.update(1, DocumentChange::Resize { width: 600, height: 480 });
    until_sized(&mut store, &mut host, now);
    let doc = &store.docs[&1];
    let (page, y) = doc.column.page_at(doc.top + doc.surface().1 / 3.0).unwrap();
    assert_eq!((page + 1, y.round()), (7, 60.0));
}

#[test]
fn scrolling_supersedes_a_pending_bookmark() {
    let (mut store, _, mut host, now) = opened_uneven(&[2]);
    store.update(1, DocumentChange::Goto { page: 7, y: Some(50.0), center: false, sequence: 1 });
    store.tick(now, &mut host);
    store.wheel(1, 80.0);
    until_sized(&mut store, &mut host, now);
    let doc = &store.docs[&1];
    let (page, y) = doc.column.page_at(doc.top).unwrap();
    assert_eq!((page + 1, y.round()), (7, 130.0));
}

#[test]
fn page_sizes_wait_for_the_page_shown() {
    let (release, wait) = channel();
    let (mut store, source, mut host, now) = opening_source(Source {
        pages: 10, hold: Some(1), sizes_release: Some(Mutex::new(wait)), ..Source::default()
    });
    store.tick(now, &mut host);
    store.tick(now, &mut host);
    assert!(store.docs[&1].held.iter().any(|key| key.page == 2));
    assert!(host.draws.last().unwrap().pages.is_empty());
    assert_eq!(store.docs[&1].sizes_from, Sizes::Estimated);
    let finish = source.held.lock().unwrap().pop().unwrap();
    finish();
    store.tick(now, &mut host);
    assert_eq!(host.draws.last().unwrap().pages[0].key.page, 1);
    assert!(store.docs[&1].asked.is_empty());
    assert_eq!(store.docs[&1].sizes_from, Sizes::Asked);
    assert!(store.busy());
    release.send(()).unwrap();
    until_sized(&mut store, &mut host, now);
    assert!(!store.busy());
}

#[test]
fn showing_an_already_uploaded_page_starts_the_size_scan() {
    let (mut store, _, mut host, now) = opening_source(Source { pages: 10, hold: Some(1), ..Source::default() });
    store.tick(now, &mut host);
    store.tick(now, &mut host);
    assert_eq!(store.docs[&1].sizes_from, Sizes::Estimated);
    store.update(1, DocumentChange::Goto { page: 2, y: None, center: false, sequence: 1 });
    store.tick(now, &mut host);
    assert_eq!(host.draws.last().unwrap().pages[0].key.page, 2);
    assert_eq!(store.docs[&1].sizes_from, Sizes::Asked);
}

fn staged_pair(hold: Option<u32>) -> (DocumentStore, Arc<Source>, Host, Instant) {
    let (mut store, _, mut host, now) = opened(10);
    until_sized(&mut store, &mut host, now);
    let next = Arc::new(Source { hold, pages: 10, ..Source::default() });
    store.create(2, (600, 800));
    store.update(2, DocumentChange::Stage { source: 1, revision: 1 });
    store.opened(2, Ok(opening(next.clone(), 10)));
    store.sized(2, Ok(vec![(576.0, 776.0); 10]));
    store.take_events();
    store.tick(now, &mut host);
    (store, next, host, now)
}

#[test]
fn staging_requires_every_visible_page_at_the_resized_width() {
    let (mut store, next, mut host, now) = staged_pair(Some(2));
    store.update(1, DocumentChange::Resize { width: 424, height: 800 });
    store.update(2, DocumentChange::Stage { source: 1, revision: 2 });
    store.tick(now, &mut host);
    store.tick(now, &mut host);
    assert!(!store.take_events().iter().any(|(_, e)| matches!(e, DocumentEvent::Staged { .. })));
    for finish in next.held.lock().unwrap().drain(..) { finish(); }
    store.tick(now, &mut host);
    let events = store.take_events();
    let [(2, DocumentEvent::Staged { revision: 2, ticket, .. })] = &events[..] else { panic!("{events:?}") };
    assert!(ticket.current());
    let pages = &host.draws.last().unwrap().pages;
    assert_eq!(pages.len(), 2);
    assert!(pages.iter().all(|p| p.key.width == 400));
    store.wheel(1, 120.0);
    assert!(!ticket.current());
    store.tick(now, &mut host);
    assert_eq!(store.docs[&1].top.to_bits(), store.docs[&2].top.to_bits());
}

#[test]
fn a_failed_staged_draw_never_publishes_or_frees_the_live_view() {
    let (mut store, _, mut host, now) = staged_pair(None);
    host.fail = Some(2);
    store.tick(now, &mut host);
    assert!(matches!(store.take_events().as_slice(),
        [(2, DocumentEvent::Failed { error, .. })] if error == "draw refused"));
    store.free(2, Some(&mut host));
    assert!(host.targets.contains(&1));
    assert!(!host.targets.contains(&2));
}

#[test]
fn an_unrenderable_visible_page_aborts_only_its_candidate() {
    let (mut store, next, mut host, now) = staged_pair(Some(1));
    let key = next.asked.lock().unwrap().iter().find(|(k, _)| k.page == 1).unwrap().0;
    store.pictured(2, key, Err("bad page".into()), &mut host);
    store.tick(now, &mut host);
    assert!(matches!(store.take_events().as_slice(),
        [(2, DocumentEvent::Failed { error, .. })] if error.contains("bad page")));
    assert!(store.docs[&2].failed);
    assert!(host.targets.contains(&1));
}

#[test]
fn a_new_scale_or_lost_renderer_needs_a_new_draw_before_presentation() {
    let (mut store, _, mut host, now) = staged_pair(None);
    for change in 0..3 {
        store.tick(now, &mut host);
        store.tick(now, &mut host);
        let events = store.take_events();
        let ticket = events.iter().find_map(|(_, event)| match event {
            DocumentEvent::Staged { ticket, .. } => Some(ticket),
            _ => None,
        }).unwrap();
        assert!(ticket.current());
        match change {
            0 => store.set_scale(1.5),
            1 => store.renderer_lost(),
            _ => break,
        }
        assert!(!ticket.current());
    }
    store.update(2, DocumentChange::Publish);
    store.presented(|id| id == 1);
    assert!(store.take_events().is_empty());
    store.presented(|id| id == 2);
    assert!(matches!(store.take_events().as_slice(), [(2, DocumentEvent::Presented)]));
}

#[test]
fn publication_retires_only_an_unpresented_predecessor() {
    let (mut store, _, mut host, now) = staged_pair(None);
    store.tick(now, &mut host);
    assert_eq!(store.update(2, DocumentChange::Publish), None);
    store.create(3, (600, 800));
    store.update(3, DocumentChange::Stage { source: 2, revision: 1 });
    store.opened(3, Ok(opening(Arc::new(Source { pages: 10, ..Source::default() }), 10)));
    store.sized(3, Ok(vec![(576.0, 776.0); 10]));
    store.tick(now, &mut host);
    store.tick(now, &mut host);
    assert_eq!(store.update(3, DocumentChange::Publish), Some(2));
}
