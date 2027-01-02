use super::RenderApp;

impl RenderApp {
    pub(super) fn prepare_frame_state_for_render(&mut self, frame: u64) {
        self.render_dirty_models();
        self.draw_documents(frame);
        romacs_display_protocol::meter::spent(super::frame_cost::SCENES, || {
            self.prepare_logo(frame);
            self.process_shader_surfaces();
        });
        self.synchronize_image_residency();
        self.evict_images();
    }
}
