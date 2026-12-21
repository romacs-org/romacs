//! Select the frame transport before CEF starts. Only accelerated
//! presentation needs a private Wayland display.

use std::os::unix::net::UnixStream;
#[cfg(target_os = "linux")]
use std::path::Path;

use romacs_browser::args::Mode;
#[cfg(target_os = "linux")]
use romacs_browser::display::{self, DisplayEndpoint};
use romacs_browser::frames::Frames;
use romacs_browser_proto::Presentation;

use crate::ffi;

/// What a framed helper runs with.
pub struct Gui {
    /// Kept serving until the helper ends.
    #[cfg(target_os = "linux")]
    pub _endpoint: Option<DisplayEndpoint>,
    pub frames: Frames,
    /// Chromium's switches for the endpoint and the GPU.
    pub switches: Vec<String>,
}

/// Keep the endpoint alive until the browser and all its pages shut down.
pub fn start(mode: Mode, receiver: &mut romacs_browser::control::Receiver) -> Result<Option<Gui>, String> {
    let Mode::Frames(fd) = mode else { return Ok(None) };
    let target = receiver.presentation()?;
    let stream = ffi::adopt(fd).map(UnixStream::from).map_err(|error| format!("no frame socket at {fd}: {error}"))?;
    match target {
        Presentation::Shm => {
            let frames = Frames::software(stream).map_err(|e| format!("greeting the display runtime: {e}"))?;
            Ok(Gui {
                #[cfg(target_os = "linux")]
                _endpoint: None,
                frames,
                switches: romacs_browser::args::HEADLESS.into_iter().map(String::from).collect(),
            })
        }
        #[cfg(target_os = "linux")]
        Presentation::Dmabuf(display) => accelerated(stream, display.render_node(), &display.raw_formats()),
        #[cfg(target_os = "macos")]
        Presentation::Dmabuf(_) => Err("DMA-BUF requires a Linux display".into()),
        Presentation::Headless => Err("a headless helper cannot accept a frame socket".into()),
    }.map(Some).map_err(|error: String| format!("display-failed: {error}"))
}

#[cfg(target_os = "linux")]
fn accelerated(stream: UnixStream, render_node: u64, formats: &[(u32, u64)]) -> Result<Gui, String> {
    let node = display::render_node(render_node)?;
    let bound = display::bind(render_node, formats)?;
    point_chromium_at(bound.socket());
    let endpoint = bound.serve()?;
    let frames = Frames::new(stream).map_err(|error| format!("greeting the display runtime: {error}"))?;
    Ok(Gui { _endpoint: Some(endpoint), frames, switches: display::switches(&node) })
}

/// Have Chromium, and the processes it starts, connect to SOCKET and no
/// other Wayland display. The user's `XDG_RUNTIME_DIR`, session bus and
/// X display stay: Chromium's Ozone platform is Wayland, so it opens no
/// X connection to draw.
#[cfg(target_os = "linux")]
fn point_chromium_at(socket: &Path) {
    // SAFETY: UNSAFE(no crate sets the environment safely; it alone names Chromium's display)
    // The helper calls this before CEF starts and before it spawns any
    // thread that reads the environment: the endpoint's is not yet serving.
    unsafe {
        std::env::set_var("WAYLAND_DISPLAY", socket);
        std::env::remove_var("WAYLAND_SOCKET");
    }
}
