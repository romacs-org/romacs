# crates/romacs-browser
The one process that loads libcef. A session starts it staged beside the user's CEF
and drives its pages over one control socket; Chromium runs it again as each subprocess.

## Boundary
- Romacs ships no CEF or Widevine CDM: it uses the user's. Only the binary loads CEF (Linux stub link, macOS staged framework via application.m).
- Records and staging (`stage`: leased, repaired) are `crates/romacs-browser-proto`'s; the bindings `crates/vendor/cef` and `crates/vendor/cef-dll-sys`.
- No GPU code: the Wayland endpoint (`crates/romacs-browser/src/display.rs`)
  advertises the render node and formats the session's `Display` names.

## Contracts
- `romacs-browser --control-fd N --profile DIR` and `--headless` or `--frames-fd M`; the rest is CEF's. Exits: `romacs_browser_proto::exit`.
  Stderr lines start `profile-locked:`, `init-failed:`, `display-missing:`
  (no `Display` or `SoftwareDisplay`), `display-failed:`, `frames-closed:`, `frame-too-large:` (once per page and software view size).
- The first libcef call in every process is `cef_api_hash(15100, 0)`.
- A reply over a record's size is sent as a failed call saying so.
- A `mailto:` navigation never loads: a followed one is a `Push::Mailto`.
- `menu.rs` clears Chromium's menu and pushes the targets. An edit needs the last
  click's serial, and `guard.rs` in the renderer checks it still meets the clicked element.
- A page's pending state is pushed before each of its events, changed
  state at most once per loop turn. Requests wait in one queue (`loads.rs`): a start
  (not `chrome-error:`) serves the oldest, a failure the one of its URL
  else the oldest, a fragment move the oldest of its URL. History without a start ends at CEF's target once loading stops. Each end echoes
  that serial. An error page ends as its failed load, or nothing once a
  newer request came; a replaced request's abort ends nothing. With none
  waiting, the state before the end says loading ended.
- A framed page a surface shows (`Request::Watched`) paints at most 120 a second, any
  other 10, none sent, each still letting held input go (`watch.rs`; rates: `pace.rs`).
- One paint per helper is outstanding until its ack or the stream's end, awaited 50 ms; one
  behind it is skipped. A skipped or late one is repainted (`paint.rs`), its page slowed (`pace.rs`).
  Popups go at their last `OnPopupSize` origin, a pending hide before the page's next paint;
  software paints compose them here. A broken frame socket alone ends the helper.

## Tests
- `cargo test --offline -p romacs-browser`: units, the staged helper (`crates/romacs-browser/tests/helper.rs`);
  lacking a CEF, a Vulkan GPU or an Xvfb (`ROMACS_TEST_XVFB`) prints `skipped:`, which fails the macOS CI.

## Traps
- On Linux libcef must come before libc in the binary's needed list (`ffi.rs`'s
  `#[link]`): its `close` finds libc's through `dlsym(RTLD_NEXT)`.
- No CEF call while the state is borrowed (`state::with`): CEF calls back.
- Copying the helper while another thread forks can fail its exec with
  ETXTBSY: stage and spawn under one lock.
- Linux `PR_SET_PDEATHSIG` fires when the spawning thread ends: spawn from a
  thread that lives as long as the session.
- Chromium drops input to a document it has not painted: `hold.rs` holds a
  page's input, and all after it, from a main-frame load start to its paint.
- A script's `.focus()` raises no `OnVirtualKeyboardRequested`;
  `OnFocusedNodeChanged` in the render process (`render.rs`) reports all.
- Chromium on Ozone Wayland waits forever without `wl_compositor` and a
  `wl_output` whose `done` came, and paints nothing without DMA-BUF feedback.
- Without `disable-chrome-login-prompt`, Chrome's own prompt takes HTTP auth.

## Decisions
- 2026-12-03: headless is `--ozone-platform=headless --use-angle=swiftshader`;
  without the second the GPU process fails, retried, on a missing X display.
- 2026-12-04: popups are real pages linked to their opener (`popups.rs`), ids
  past each helper's own `PopupIds` base; widgets: `crates/romacs-display-runtime/src/external_frames/popup.rs`.
- 2026-12-03: `WAYLAND_DISPLAY` is set before any thread runs: it alone
  points Chromium at the endpoint. `DISPLAY` and the session bus stay.
