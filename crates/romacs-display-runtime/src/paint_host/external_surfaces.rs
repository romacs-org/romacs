//! The session's side of other processes' pictures
//! (`crate::external_frames`): streams attached and detached, and their
//! producers bound to surfaces, here and now, so a paint that comes next
//! finds its binding.

use std::os::unix::net::UnixStream;

use super::PaintSender;
use crate::external_frames::{Key, StreamId};
use crate::thread_comm::AssetCommand;

impl PaintSender {
    /// The browser helper's frame socket: the display reads its paints on
    /// the browser's stream from now on, and the last helper's thread
    /// ends. False while the channel is full.
    ///
    /// # Errors
    /// The render thread is gone.
    pub fn attach_browser_frames(&self, stream: UnixStream) -> Result<bool, String> {
        romacs_display_protocol::call_count::count("sender.attach_browser_frames");
        self.attach_stream(self.browser_stream, stream)
    }

    /// A new stream on STREAM, another process's frame socket: its id. The
    /// display reads it from now on.
    ///
    /// # Errors
    /// The channel is full, or the render thread is gone; nothing is
    /// attached.
    pub fn attach_external_frames(&self, stream: UnixStream) -> Result<u64, String> {
        romacs_display_protocol::call_count::count("sender.attach_external_frames");
        let id = self.external_bindings.new_stream();
        match self.attach_stream(id, stream) {
            Ok(true) => Ok(id.0),
            Ok(false) => {
                self.external_bindings.close_stream(id);
                Err("the display's channel is full".to_owned())
            }
            Err(error) => {
                self.external_bindings.close_stream(id);
                Err(error)
            }
        }
    }

    fn attach_stream(&self, id: StreamId, stream: UnixStream) -> Result<bool, String> {
        self.external_bindings.open_stream(id);
        self.send_asset(AssetCommand::ExternalFramesAttach { stream_id: id.0, stream })
    }

    /// Stream STREAM_ID is detached: its producers' paints are dropped at
    /// once, and its socket closed. Whether it was attached; a command
    /// the full channel refused still ends the stream's thread when the
    /// peer hangs up.
    ///
    /// # Errors
    /// The render thread is gone.
    pub fn detach_external_frames(&self, stream_id: u64) -> Result<bool, String> {
        romacs_display_protocol::call_count::count("sender.detach_external_frames");
        if !self.external_bindings.close_stream(StreamId(stream_id)) {
            return Ok(false);
        }
        self.send_asset(AssetCommand::ExternalFramesDetach { stream_id }).map(|_| true)
    }

    /// Paints of PRODUCER on stream STREAM_ID draw as SURFACE, from the
    /// next one on: bound here and now, so the producer, shown next,
    /// paints into it. A surface it showed as before goes to the render
    /// thread to be freed; false when the full channel refused it.
    ///
    /// # Errors
    /// The render thread is gone.
    pub fn bind_external_surface(&self, stream_id: u64, producer: u64, surface: u32) -> Result<bool, String> {
        romacs_display_protocol::call_count::count("sender.bind_external_surface");
        let key = Key { stream: StreamId(stream_id), producer };
        match self.external_bindings.bind(key, surface).filter(|old| *old != surface) {
            Some(old) => self.send_asset(AssetCommand::ModelFree { id: old }),
            None => Ok(true),
        }
    }

    /// Paints of browser PAGE draw as SURFACE, as
    /// [`Self::bind_external_surface`] binds them on the browser's stream.
    ///
    /// # Errors
    /// The render thread is gone.
    pub fn bind_browser_surface(&self, page: u64, surface: u32) -> Result<bool, String> {
        self.bind_external_surface(self.browser_stream.0, page, surface)
    }

    /// PRODUCER's paints on stream STREAM_ID are dropped from now on; the
    /// surface keeps its last picture until it is freed. The surface it
    /// was bound to.
    pub fn unbind_external_surface(&self, stream_id: u64, producer: u64) -> Option<u32> {
        romacs_display_protocol::call_count::count("sender.unbind_external_surface");
        self.external_bindings.unbind(Key { stream: StreamId(stream_id), producer })
    }
}
