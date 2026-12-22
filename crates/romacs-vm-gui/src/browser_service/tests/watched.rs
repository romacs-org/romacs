//! Whether a surface shows a page, on its way to the helper: from the
//! primitives that bind and free one, in the order the helper must read it.
use super::{Arc, BrowserHost, Link, Request, Service, open};
use romacs_vm::{DisplayHost, FaceFont, FontEntity, FontQuery, OpenedFont, Vm};

/// A display that binds and frees page surfaces, and draws nothing.
struct Surfaces;
impl DisplayHost for Surfaces {
    fn window_system(&self) -> &'static str { "pgtk" }
    fn display_name(&self) -> String { String::new() }
    fn list_fonts(&mut self, _: &FontQuery) -> Vec<FontEntity> { vec![] }
    fn font_families(&mut self) -> Vec<String> { vec![] }
    fn open_font(&mut self, _: &FontEntity, _: i64) -> Option<OpenedFont> { None }
    fn char_font(&mut self, _: &FaceFont, _: char) -> Option<(OpenedFont, u32)> { None }
    fn bind_browser_surface(&mut self, _: u64, _: u32) -> Result<(), String> { Ok(()) }
    fn free_surface(&mut self, _: u32) {}
}

/// A VM on a display with page 1 open on a service whose start stays
/// queued, and the service's link, where the page's requests wait.
fn browser() -> (Vm, Arc<super::Mutex<super::Owned>>, impl Sized) {
    let mut service = Service::new(Arc::new(|| {}));
    let (jobs, queue) = std::sync::mpsc::channel();
    service.jobs = Some(Arc::new(jobs));
    assert_eq!(service.open(&open()).unwrap(), 1);
    let owned = service.owned.clone();
    let mut vm = Vm::new();
    vm.set_display_host(Some(Box::new(Surfaces)));
    assert!(vm.open_display());
    vm.set_browser_host(Some(Box::new(service)));
    (vm, owned, queue)
}

/// The requests OWNED's link holds for its helper, but the popup ids'.
fn queued(owned: &super::Mutex<super::Owned>) -> Vec<Request> {
    let owned = super::lock(owned);
    let Link::Starting(queue) = &owned.link else { panic!("no start waits") };
    let mut decoder = romacs_record::Decoder::default();
    for wire in queue { decoder.push(wire); }
    std::iter::from_fn(|| decoder.pop().unwrap())
        .map(|record| Request::decode(record.kind, &record.payload).unwrap().unwrap())
        .filter(|request| !matches!(request, Request::PopupIds { .. })).collect()
}

/// A page bound before its helper runs is watched as soon as it is open;
/// a freed surface ends that once, however often it is freed.
#[test]
fn a_bound_page_is_watched_after_its_open_until_its_surface_goes() {
    let (mut vm, owned, _queue) = browser();
    let watched = |watched| Request::Watched { page: 1, watched };
    assert!(vm.eval_source("(integerp (setq t-surface (romacs-browser--bind-surface 1)))").unwrap().is_t());
    let sent = queued(&owned);
    assert!(matches!(&sent[..], [Request::Open { page: 1, .. }, last] if *last == watched(true)), "{sent:?}");
    vm.eval_source("(romacs-browser--unbind-surface 1 t-surface)").unwrap();
    // A stale free must not blank the page for the surface bound since.
    vm.eval_source("(progn (setq t-new (romacs-browser--bind-surface 1)) (romacs-browser--unbind-surface 1 t-surface))").unwrap();
    assert_eq!(queued(&owned)[1..], [watched(true), watched(false), watched(true)]);
}

/// Surfaces come and go for a dead page, an unknown one, and in a session
/// with no browser, without an error.
#[test]
fn a_surface_binds_and_goes_without_a_browser_to_tell() {
    let both = "(let ((surface (romacs-browser--bind-surface 1))) (and (integerp surface) (null (romacs-browser--unbind-surface 1 surface))))";
    let (mut vm, owned, _queue) = browser();
    assert!(vm.eval_source(&both.replace("surface 1", "surface 9")).unwrap().is_t());
    assert!(matches!(&queued(&owned)[..], [Request::Open { .. }]), "a page no one opened is not told");
    super::lock(&owned).link = Link::Idle;
    assert!(vm.eval_source(both).unwrap().is_t());
    vm.set_browser_host(None);
    assert!(vm.eval_source(both).unwrap().is_t());
}
