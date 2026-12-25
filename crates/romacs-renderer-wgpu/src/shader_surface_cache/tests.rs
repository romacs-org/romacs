//! Tests for `ShaderSurfaceCache`, focused on DPI rescale on monitor change.

use super::ShaderSurfaceCache;
use crate::image_cache::ImageCache;

#[test]
fn clamp_size_is_a_pure_function_of_logical_size_and_scale() {
    // Physical size is round(logical * scale), clamped to [1, MAX].
    assert_eq!(ShaderSurfaceCache::clamp_size(100, 50, 1.0), (100, 50));
    assert_eq!(ShaderSurfaceCache::clamp_size(100, 50, 2.0), (200, 100));
    assert_eq!(ShaderSurfaceCache::clamp_size(100, 50, 1.25), (125, 63)); // 62.5 rounds to 63
    // Non-finite / non-positive scale falls back to 1.0.
    assert_eq!(ShaderSurfaceCache::clamp_size(100, 50, 0.0), (100, 50));
    assert_eq!(ShaderSurfaceCache::clamp_size(100, 50, f32::NAN), (100, 50));
    // Floor is 1px, never 0.
    assert_eq!(ShaderSurfaceCache::clamp_size(1, 1, 0.0001), (1, 1));

    // Drift-freedom: because physical size is a pure function of the RETAINED
    // logical size (never of the previous physical size), visiting scale 2.0
    // and returning to 1.0 lands back on the exact original — which a
    // physical/old_scale round-trip (rounding twice) would not guarantee.
    let (lw, lh) = (137u32, 89u32);
    let at_1 = ShaderSurfaceCache::clamp_size(lw, lh, 1.0);
    let _at_2 = ShaderSurfaceCache::clamp_size(lw, lh, 2.0);
    let back_to_1 = ShaderSurfaceCache::clamp_size(lw, lh, 1.0);
    assert_eq!(at_1, back_to_1);
    assert_eq!(at_1, (137, 89));
}

fn try_device() -> Option<(wgpu::Device, wgpu::Queue)> {
    crate::gpu_policy::test_gpu::device(&wgpu::DeviceDescriptor {
        label: Some("shader-surface-rescale-test"),
        ..Default::default()
    })
}

const TRIVIAL_WGSL: &str =
    "fn mainImage(fragCoord: vec2<f32>) -> vec4<f32> { return vec4<f32>(1.0); }";

#[test]
fn rescale_resamples_shader_surfaces_and_round_trips_without_drift() {
    let Some((device, _queue)) = try_device() else {
        eprintln!("skipping: no headless wgpu adapter");
        return;
    };
    let image = ImageCache::new(&device);
    let mut cache = ShaderSurfaceCache::new(&device);
    let format = wgpu::TextureFormat::Rgba8UnormSrgb;

    // A 200x120 logical shader surface created at scale 1.0.
    let created = cache.create_shader(
        &device,
        image.bind_group_layout(),
        image.sampler(),
        format,
        1,
        TRIVIAL_WGSL,
        &[],
        200,
        120,
        1.0,
        None, // channel0
    );
    let Ok((w0, h0)) = created else {
        eprintln!("skipping: device rejected the trivial pipeline: {created:?}");
        return;
    };
    assert_eq!((w0, h0), (200, 120));

    // Scale 2.0: physical dims double; the changed surface is reported once.
    let up = cache.rescale(
        &device,
        image.bind_group_layout(),
        image.sampler(),
        format,
        2.0,
    );
    assert_eq!(up, vec![(1, 400, 240)]);

    // Re-applying the same scale is a no-op (nothing reported).
    let again = cache.rescale(
        &device,
        image.bind_group_layout(),
        image.sampler(),
        format,
        2.0,
    );
    assert!(again.is_empty(), "same-scale rescale should report nothing");

    // Back to 1.0 lands EXACTLY on the original physical size (drift-free).
    let down = cache.rescale(
        &device,
        image.bind_group_layout(),
        image.sampler(),
        format,
        1.0,
    );
    assert_eq!(down, vec![(1, 200, 120)]);
}

/// Install surface ID over a texture rendered elsewhere, without a shader.
fn install_rendered(cache: &mut ShaderSurfaceCache, device: &wgpu::Device, image: &ImageCache, id: u32) {
    let format = wgpu::TextureFormat::Rgba8UnormSrgb;
    let (texture, view) = ShaderSurfaceCache::make_texture(device, 4, 4, format, false);
    let (layout, sampler) = (image.bind_group_layout(), image.sampler());
    let prepared = ShaderSurfaceCache::prepare_rendered(device, layout, sampler, texture, view, (4, 4), (4, 4))
        .expect("a rendered surface");
    cache.install_prepared(id, prepared);
}

#[test]
fn rescale_leaves_rendered_textures_untouched() {
    let Some((device, _queue)) = try_device() else {
        eprintln!("skipping: no headless wgpu adapter");
        return;
    };
    let image = ImageCache::new(&device);
    let mut cache = ShaderSurfaceCache::new(&device);
    let format = wgpu::TextureFormat::Rgba8UnormSrgb;

    // Whoever rendered the texture chose its size, so a DPI rescale must not
    // touch it (nothing reported).
    install_rendered(&mut cache, &device, &image, 7);
    let rescaled = cache.rescale(
        &device,
        image.bind_group_layout(),
        image.sampler(),
        format,
        2.0,
    );
    assert!(
        rescaled.is_empty(),
        "surfaces without a shader must be skipped by DPI rescale, got {rescaled:?}"
    );
}

/// SOL-REVIEW-3 SHOULD 1: a full-render-only workload (no retained build
/// ever takes the references) that creates, displays and frees surfaces
/// one after another keeps no history of their references.
#[test]
fn references_do_not_accumulate_without_a_retained_build() {
    let Some((device, _queue)) = try_device() else {
        eprintln!("skipping: no headless wgpu adapter");
        return;
    };
    let image = ImageCache::new(&device);
    let mut cache = ShaderSurfaceCache::new(&device);
    for id in 1..=200 {
        install_rendered(&mut cache, &device, &image, id);
        // A full frame composites the glyph: referenced and drawn.
        cache.note_composite();
        cache.note_referenced(id);
        cache.mark_drawn(id);
        assert_eq!(
            cache.take_drawn(),
            Some(std::collections::HashSet::from([id]))
        );
        cache.free(id);
        assert!(
            cache.referenced_len() <= 1,
            "{} references held after {id} frames",
            cache.referenced_len()
        );
    }
    // A retained build still sees exactly what its own passes reached.
    cache.collect_referenced();
    cache.note_referenced(7);
    cache.note_referenced(9);
    assert_eq!(
        cache.take_referenced(),
        std::collections::HashSet::from([7, 9])
    );
    cache.note_referenced(11);
    assert_eq!(cache.referenced_len(), 0, "collection ended with the build");
}
