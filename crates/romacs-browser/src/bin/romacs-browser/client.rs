//! CEF's callbacks for one page: what the page's state and events are made
//! of. Each handler knows its page by its id (the session's, or for a
//! page a page opened the helper's, `popups.rs`) and updates the
//! UI thread's state ([`crate::state`]); a changed page is pushed once per
//! turn of the loop, by one posted flush.

use std::sync::Arc;
use std::sync::atomic::AtomicU64;

use arc_swap::ArcSwap;
// cef-rs's wrap macros name its traits and types unqualified.
use cef::*;
use romacs_browser::hold::Event;
use romacs_browser::adblock::{BlockerState, host_of_url};
use romacs_browser_proto::{PageEvent, PageState, Push};

use crate::{adblock_cef, state, video};

pub(crate) fn identifier(frame: &Frame) -> String {
    CefString::from(&frame.identifier()).to_string()
}

/// The client of the page called PAGE.
pub fn client(
    page: u64,
    private: bool,
    blocker: Arc<ArcSwap<BlockerState>>,
    page_host: Arc<ArcSwap<String>>,
    blocked_count: Arc<AtomicU64>,
) -> Client {
    let frames = state::with(|helper| helper.pages.get(&page).map(|entry| entry.video.frames.clone())).flatten().filter(|_| !private);
    PageClient::new(page, private, blocker, page_host, blocked_count, frames)
}

/// A `DevTools` observer for PAGE's calls.
pub fn observer(page: u64) -> DevToolsMessageObserver { Observer::new(page) }

/// Have CHANGE work on PAGE, and post a flush if its state is to be pushed.
fn change(page: u64, change: impl FnOnce(&mut state::Page)) {
    let post = state::with(|helper| {
        let Some(entry) = helper.pages.get_mut(&page) else { return false };
        change(entry);
        let post = entry.dirty && !helper.flush_posted;
        helper.flush_posted |= post;
        post
    });
    if post == Some(true) {
        cef::post_task(ThreadId::UI, Some(&mut Flush::new()));
    }
}

/// Change PAGE's state with CHANGE.
fn update(page: u64, change_state: impl FnOnce(&mut PageState)) { change(page, |entry| entry.update(change_state)); }

/// Change PAGE's state with CHANGE unless its temporary `"about:blank"`
/// bootstrap document still stands.
fn update_live(page: u64, change_state: impl FnOnce(&mut PageState)) {
    change(page, |entry| if !entry.loads.at_blank() { entry.update(change_state); });
}

fn is_blank(page: u64, url: &str) -> bool {
    state::with(|helper| helper.pages.get(&page).is_some_and(|entry| entry.loads.is_blank(url))) == Some(true)
}

/// Whether URL is a `mailto:` link, which no page loads (CEF would show an
/// error page in place of PAGE's): the session hears of it when the user
/// followed it (GESTURE), and of none a page goes to by itself.
fn keep_mailto(page: u64, url: &str, gesture: bool) -> bool {
    let mailto = url.get(..7).is_some_and(|scheme| scheme.eq_ignore_ascii_case("mailto:"));
    if mailto && gesture {
        state::with(|helper| helper.push(&Push::Mailto { page, url: url.to_owned() }));
    }
    mailto
}

fn is_main(frame: Option<&mut Frame>) -> bool { frame.is_some_and(|frame| frame.is_main() != 0) }

fn text(value: Option<&CefString>) -> String { value.map(ToString::to_string).unwrap_or_default() }

wrap_task! {
    struct Flush;
    impl Task {
        fn execute(&self) {
            state::with(state::Helper::flush);
        }
    }
}

wrap_client! {
    struct PageClient {
        page: u64,
        private: bool,
        blocker: Arc<ArcSwap<BlockerState>>,
        page_host: Arc<ArcSwap<String>>,
        blocked_count: Arc<AtomicU64>,
        frames: Option<video::Frames>,
    }
    impl Client {
        fn context_menu_handler(&self) -> Option<ContextMenuHandler> { Some(crate::menu::Menu::new(self.page)) }
        fn display_handler(&self) -> Option<DisplayHandler> { Some(Display::new(self.page)) }
        fn life_span_handler(&self) -> Option<LifeSpanHandler> { Some(Lifespan::new(self.page, self.private)) }
        fn load_handler(&self) -> Option<LoadHandler> { Some(Load::new(self.page, self.frames.clone())) }
        fn frame_handler(&self) -> Option<FrameHandler> { self.frames.clone().map(video::Lifetime::new) }
        fn render_handler(&self) -> Option<RenderHandler> { Some(Render::new(self.page)) }
        fn jsdialog_handler(&self) -> Option<JsdialogHandler> { Some(crate::dialogs::scripts(self.page)) }
        fn dialog_handler(&self) -> Option<DialogHandler> { Some(crate::dialogs::files(self.page)) }
        fn permission_handler(&self) -> Option<PermissionHandler> { Some(crate::dialogs::permissions(self.page)) }
        fn download_handler(&self) -> Option<DownloadHandler> { Some(crate::downloads::handler(self.page, self.private)) }
        fn request_handler(&self) -> Option<RequestHandler> {
            Some(Requests::new(
                self.page,
                Arc::clone(&self.blocker),
                Arc::clone(&self.page_host),
                Arc::clone(&self.blocked_count),
                self.frames.clone(),
            ))
        }
        fn on_process_message_received(&self, _browser: Option<&mut Browser>, frame: Option<&mut Frame>,
                                       source_process: ProcessId, message: Option<&mut ProcessMessage>) -> ::std::os::raw::c_int {
            let Some(message) = message.filter(|_| source_process == ProcessId::RENDERER) else { return 0 };
            if CefString::from(&message.name()).to_string() == crate::render::VIDEO {
                if let (Some(frames), Some(frame), Some(args)) = (&self.frames, frame, message.argument_list()) {
                    frames.playback(frame, &args);
                }
                return 1;
            }
            if crate::menu::answered(message) { return 1 }
            let Some(editable) = crate::render::focus_message(message) else { return 0 };
            let id = frame.as_deref().map(identifier).filter(|s| !s.is_empty());
            change(self.page, |entry| {
                entry.update(|state| state.editable_focus = editable);
                if editable {
                    entry.pointer.focused = id;
                } else if entry.pointer.focused == id {
                    entry.pointer.focused = None;
                }
            });
            1
        }
    }
}

wrap_display_handler! {
    struct Display { page: u64 }
    impl DisplayHandler {
        fn on_address_change(&self, _browser: Option<&mut Browser>, frame: Option<&mut Frame>, url: Option<&CefString>) {
            if is_main(frame) {
                let url = text(url);
                state::with(|helper| helper.step(self.page, |entry| entry.address_changed(&url)));
                update(self.page, |_| ());
            }
        }
        fn on_title_change(&self, _browser: Option<&mut Browser>, title: Option<&CefString>) {
            let title = text(title);
            update_live(self.page, |state| state.title = title);
        }
        fn on_loading_progress_change(&self, _browser: Option<&mut Browser>, progress: f64) {
            #[expect(clippy::cast_possible_truncation, reason = "a fraction from 0 to 1")]
            let progress = progress.clamp(0.0, 1.0) as f32;
            update_live(self.page, |state| state.progress = progress);
        }
    }
}

const _: () = assert!(romacs_browser::loads::ABORTED == sys::cef_errorcode_t::ERR_ABORTED as i64);

wrap_load_handler! {
    struct Load { page: u64, frames: Option<video::Frames> }
    impl LoadHandler {
        fn on_loading_state_change(&self, _browser: Option<&mut Browser>, is_loading: ::std::os::raw::c_int,
                                   can_go_back: ::std::os::raw::c_int, can_go_forward: ::std::os::raw::c_int) {
            update_live(self.page, |state| {
                state.loading = is_loading != 0;
                state.can_go_back = can_go_back != 0;
                state.can_go_forward = can_go_forward != 0;
            });
            if is_loading == 0 {
                state::with(|helper| helper.step(self.page, |entry| entry.loads.stopped(&entry.state.url)));
            }
        }
        fn on_load_start(&self, _browser: Option<&mut Browser>, frame: Option<&mut Frame>, _transition_type: TransitionType) {
            let Some(frame) = frame else { return };
            let main = frame.is_main() != 0;
            let url = CefString::from(&frame.url()).to_string();
            if main && is_blank(self.page, &url) { return }
            if let Some(frames) = &self.frames { frames.start(frame, main, &url); }
            if !main { return }
            let host = host_of_url(&url).unwrap_or_default();
            let mut document = None;
            change(self.page, |entry| document = Some(entry.start_document(&url, host)));
            if let Some(document) = document { crate::requests::document_started(self.page, document); }
        }
        fn on_load_end(&self, _browser: Option<&mut Browser>, frame: Option<&mut Frame>, http_status_code: ::std::os::raw::c_int) {
            let Some(frame) = frame.filter(|frame| frame.is_main() != 0) else { return };
            let url = CefString::from(&frame.url()).to_string();
            state::with(|helper| helper.step(self.page, |entry| entry.loads.finished(&url, i64::from(http_status_code))));
        }
        fn on_load_error(&self, _browser: Option<&mut Browser>, frame: Option<&mut Frame>, error_code: Errorcode,
                         _error_text: Option<&CefString>, failed_url: Option<&CefString>) {
            if is_main(frame) {
                let (url, code) = (text(failed_url), i64::from(*error_code.as_ref() as i32));
                // A page-initiated failure has no session end to flush it.
                if code != romacs_browser::loads::ABORTED { change(self.page, |entry| entry.dirty = true); }
                state::with(|helper| helper.step(self.page, |entry| entry.loads.failed(&url, code)));
                // Any other failure's error page takes the document's place.
                if code != romacs_browser::loads::ABORTED { crate::requests::hold(self.page, Event::Stopped); }
            }
        }
    }
}

wrap_render_handler! {
    struct Render { page: u64 }
    impl RenderHandler {
        fn view_rect(&self, _browser: Option<&mut Browser>, rect: Option<&mut Rect>) {
            let viewport = state::with(|helper| helper.pages.get(&self.page).map(|entry| entry.viewport)).flatten();
            if let Some(rect) = rect {
                (rect.width, rect.height) = viewport.map_or((1, 1), romacs_browser::view::css_size);
            }
        }
        fn screen_info(&self, _browser: Option<&mut Browser>, screen_info: Option<&mut ScreenInfo>) -> ::std::os::raw::c_int {
            let viewport = state::with(|helper| helper.pages.get(&self.page).map(|entry| entry.viewport)).flatten();
            let (Some(info), Some(viewport)) = (screen_info, viewport) else { return 0 };
            let (width, height) = romacs_browser::view::css_size(viewport);
            info.device_scale_factor = romacs_browser::view::scale(viewport);
            info.rect = Rect { x: 0, y: 0, width, height };
            info.available_rect = info.rect.clone();
            1
        }
        /// A page paints in memory when headless, which only says it
        /// painted, or for a software helper, which sends its pixels.
        fn on_paint(&self, _browser: Option<&mut Browser>, type_: PaintElementType, _dirty_rects: Option<&[Rect]>,
                    buffer: *const u8, width: ::std::os::raw::c_int, height: ::std::os::raw::c_int) {
            let view = *type_.as_ref() == sys::cef_paint_element_type_t::PET_VIEW;
            crate::paint::send_software(self.page, view, buffer, width, height);
            if view {
                crate::requests::painted(self.page);
            }
        }
        /// Paints come as shared textures, and only to an accelerated
        /// helper, on Linux. A popup widget's paint goes where its rect
        /// last placed it.
        #[cfg(target_os = "linux")]
        fn on_accelerated_paint(&self, _browser: Option<&mut Browser>, type_: PaintElementType,
                                _dirty_rects: Option<&[Rect]>, info: Option<&AcceleratedPaintInfo>) {
            let Some(info) = info else { return };
            if *type_.as_ref() == sys::cef_paint_element_type_t::PET_VIEW {
                crate::paint::send(self.page, info);
                crate::requests::painted(self.page);
            } else {
                crate::paint::send_popup(self.page, info);
            }
        }
        /// A popup widget shows once CEF sizes it; when it hides, the
        /// display drops it at once, before any new paint of the view.
        fn on_popup_show(&self, _browser: Option<&mut Browser>, show: ::std::os::raw::c_int) {
            if show == 0 {
                crate::paint::hide_popup(self.page);
            }
        }
        fn on_popup_size(&self, _browser: Option<&mut Browser>, rect: Option<&Rect>) {
            if let Some(rect) = rect {
                crate::paint::place_popup(self.page, (rect.x, rect.y, rect.width, rect.height));
            }
        }
        fn on_virtual_keyboard_requested(&self, _browser: Option<&mut Browser>, input_mode: TextInputMode) {
            let editable = *input_mode.as_ref() != sys::cef_text_input_mode_t::CEF_TEXT_INPUT_MODE_NONE;
            update(self.page, |state| state.editable_focus = editable);
        }
    }
}

wrap_request_handler! {
    struct Requests {
        page: u64,
        blocker: Arc<ArcSwap<BlockerState>>,
        page_host: Arc<ArcSwap<String>>,
        blocked_count: Arc<AtomicU64>,
        frames: Option<video::Frames>,
    }
    impl RequestHandler {
        fn on_before_browse(
            &self,
            _browser: Option<&mut Browser>,
            frame: Option<&mut Frame>,
            request: Option<&mut Request>,
            user_gesture: ::std::os::raw::c_int,
            is_redirect: ::std::os::raw::c_int,
        ) -> ::std::os::raw::c_int {
            let Some(request) = request else { return 0 };
            let url = CefString::from(&request.url()).to_string();
            let main = is_main(frame);
            let intercepted = keep_mailto(self.page, &url, user_gesture != 0);
            if main {
                change(self.page, |entry| {
                    if entry.loads.going(&url, is_redirect != 0, !intercepted) {
                        entry.state.loading = true;
                        entry.dirty = true;
                    }
                });
            }
            if intercepted {
                return 1;
            }
            if main {
                if is_blank(self.page, &url) {
                    return 0;
                }
                let host = host_of_url(&url).unwrap_or_default();
                self.page_host.store(Arc::new(host.clone()));
                adblock_cef::prepare_cosmetics(self.page, &host, &url, false);
            }
            0
        }
        fn resource_request_handler(
            &self,
            _browser: Option<&mut Browser>,
            frame: Option<&mut Frame>,
            request: Option<&mut Request>,
            _is_navigation: ::std::os::raw::c_int,
            _is_download: ::std::os::raw::c_int,
            request_initiator: Option<&CefString>,
            _disable_default_handling: Option<&mut ::std::os::raw::c_int>,
        ) -> Option<ResourceRequestHandler> {
            let url = CefString::from(&request?.url()).to_string();
            if !adblock_cef::is_web_url(&url) {
                return None;
            }
            let initiator = request_initiator.map(ToString::to_string).unwrap_or_default();
            let capture = frame.and_then(|frame| self.frames.as_ref()?.capture(frame, &initiator));
            Some(adblock_cef::resource_handler(
                self.page,
                Arc::clone(&self.blocker),
                Arc::clone(&self.page_host),
                Arc::clone(&self.blocked_count),
                initiator,
                capture,
            ))
        }
        /// HTTP credentials, asked of the session (`dialogs.rs`).
        fn auth_credentials(&self, _browser: Option<&mut Browser>, origin_url: Option<&CefString>, is_proxy: ::std::os::raw::c_int,
                                host: Option<&CefString>, port: ::std::os::raw::c_int, realm: Option<&CefString>,
                                scheme: Option<&CefString>, callback: Option<&mut AuthCallback>) -> ::std::os::raw::c_int {
            let Some(callback) = callback else { return 0 };
            let ask = romacs_browser_proto::Ask::Auth {
                origin: text(origin_url), host: text(host), port: u16::try_from(port).unwrap_or_default(),
                realm: text(realm), scheme: text(scheme), proxy: is_proxy != 0,
            };
            crate::dialogs::auth(self.page, ask, callback);
            1
        }
        fn on_render_process_terminated(&self, _browser: Option<&mut Browser>, status: TerminationStatus,
                                        _error_code: ::std::os::raw::c_int, _error_string: Option<&CefString>) {
            if let Some(frames) = &self.frames { frames.clear(); }
            crate::prompts::cancel(self.page, crate::prompts::Which::Page);
            let status = i64::from(*status.as_ref() as i32);
            state::with(|helper| {
                helper.fail_calls(self.page, &format!("page {} crashed", self.page));
                if let Some(entry) = helper.pages.get_mut(&self.page) {
                    entry.pointer.buttons = 0;
                    entry.pointer.focused = None;
                }
                helper.event(self.page, PageEvent::Crashed, status);
            });
            crate::requests::hold(self.page, Event::Stopped);
        }
    }
}

wrap_life_span_handler! {
    struct Lifespan { page: u64, private: bool }
    impl LifeSpanHandler {
        /// A page opens another as a page of its own (`popups.rs`), never
        /// a window: one would land on a display the helper must not use.
        fn on_before_popup(&self, _browser: Option<&mut Browser>, _frame: Option<&mut Frame>, popup_id: ::std::os::raw::c_int,
                           target_url: Option<&CefString>, _target_frame_name: Option<&CefString>,
                           target_disposition: WindowOpenDisposition, user_gesture: ::std::os::raw::c_int,
                           _popup_features: Option<&PopupFeatures>, window_info: Option<&mut WindowInfo>,
                           client: Option<&mut Option<Client>>, settings: Option<&mut BrowserSettings>,
                           extra_info: Option<&mut Option<DictionaryValue>>,
                           _no_javascript_access: Option<&mut ::std::os::raw::c_int>) -> ::std::os::raw::c_int {
            let url = text(target_url);
            if keep_mailto(self.page, &url, user_gesture != 0) {
                return 1;
            }
            if let Some(info) = extra_info { *info = crate::render::extra_info(self.private); }
            crate::popups::before(crate::popups::Asked {
                opener: self.page, popup_id, url, disposition: target_disposition,
                window: window_info, client, settings,
            })
        }
        fn on_before_popup_aborted(&self, _browser: Option<&mut Browser>, popup_id: ::std::os::raw::c_int) {
            state::with(|helper| helper.discard_popups(self.page, Some(popup_id)));
        }
        /// A session's page is made inside the call that opens it
        /// (`requests.rs`); a page's popup here.
        fn on_after_created(&self, browser: Option<&mut Browser>) {
            if let Some(browser) = browser.filter(|_| self.page >= romacs_browser_proto::POPUP_BASE) {
                crate::popups::created(self.page, browser);
            }
        }
        fn on_before_close(&self, _browser: Option<&mut Browser>) {
            closed(self.page);
        }
    }
}

/// A failed creation needs the same cleanup as CEF's final callback.
/// Return all handles from the borrow before canceling or releasing any.
pub fn closed(page: u64) {
    let (gone, downloads, pending, quit) = state::with(|helper| {
        let downloads = helper.close_downloads(page);
        let pending = helper.discard_popups(page, None);
        (helper.closed(page), downloads, pending, helper.ending && helper.pages.is_empty())
    }).unwrap_or_default();
    drop(pending);
    crate::prompts::cancel_all(gone.map(|entry| entry.prompts).unwrap_or_default());
    crate::downloads::cancel_all(downloads);
    if quit {
        cef::quit_message_loop();
    }
}

wrap_dev_tools_message_observer! {
    struct Observer { page: u64 }
    impl DevToolsMessageObserver {
        /// The page's agent is gone (its renderer died, say): no answer
        /// to a call in flight will come.
        fn on_dev_tools_agent_detached(&self, _browser: Option<&mut Browser>) {
            let should_post = state::with(|helper| {
                helper.fail_calls(self.page, &format!("page {}: its DevTools agent detached", self.page));
                helper.pages.get(&self.page).is_some_and(|entry| entry.loads.waits())
            });
            if should_post == Some(true) {
                crate::requests::post_launch_bootstrap(self.page);
            }
        }
        fn on_dev_tools_method_result(&self, _browser: Option<&mut Browser>, message_id: ::std::os::raw::c_int,
                                      success: ::std::os::raw::c_int, result: Option<&[u8]>) {
            let (ok, result) = romacs_browser::cdp::reply(success != 0, result.unwrap_or_default());
            if adblock_cef::on_internal_result(message_id, ok, &result) {
                return;
            }
            state::with(|helper| {
                if let Some((_, request)) = helper.calls.remove(&message_id) {
                    helper.push(&Push::Reply { request, ok, result });
                }
            });
        }
    }
}
