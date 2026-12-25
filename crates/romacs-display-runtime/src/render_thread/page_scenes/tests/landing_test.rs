use super::*;
use romacs_renderer_wgpu::shader_surface::{SurfaceContract, validate_surface_wgsl};
use romacs_scene::draw::Paint;
use romacs_scene::layout;
use romacs_scene::lower;
use romacs_scene::motion::Policy;
use romacs_scene::node::SceneId;
use super::super::{Marks, NoImages};
use romacs_scene::scene::Scene;

fn view() -> romacs_logo::View {
    romacs_logo::View { cols: 110, rows: 36, cell_aspect: 0.45 }
}

fn cell() -> Size {
    Size::new(9.0, 20.0)
}

fn geometry_of() -> Geometry {
    geometry(view(), cell(), false).expect("a landing fits")
}

/// The scene after SECONDS of motion under POLICY.
fn scene_at(g: &Geometry, policy: Policy, seconds: f64) -> Scene {
    scene_with(g, policy, seconds, LogoColours::default())
}

fn scene_with(g: &Geometry, policy: Policy, seconds: f64, colours: LogoColours) -> Scene {
    Scene::new(SceneId(1), 1)
        .tick(Duration::ZERO, true)
        .apply(&scene(g, colours, policy, Turn::Once), policy)
        .expect("the landing scene applies")
        .tick(Duration::from_secs_f64(seconds), true)
}

fn uniform(scene: &Scene, i: u8) -> f32 {
    match scene.value(MARK, Prop::Uniform(i)) {
        Some(Value::Num(v)) => v,
        other => panic!("uniform {i}: {other:?}"),
    }
}

fn opacity(scene: &Scene, id: NodeId) -> f32 {
    match scene.value(id, Prop::Opacity) {
        Some(Value::Num(v)) => v,
        other => panic!("opacity: {other:?}"),
    }
}

const MARK_SURFACE: u32 = 70;

fn list_at(g: &Geometry, scene: &Scene) -> romacs_scene::draw::DrawList {
    let solved = layout::solve(scene, g.placement.size(), &std::collections::BTreeMap::new(), &mut NoImages);
    lower::lower(scene, &solved, &mut Marks(MARK_SURFACE))
}

#[test]
fn the_landing_sits_where_the_braille_logo_does() {
    let g = geometry_of();
    let placed = romacs_logo::placement(view());
    let mark = Rect::new(placed.mark.0, placed.mark.1, placed.mark.0 + placed.mark.2, placed.mark.1 + placed.mark.3)
        .scale_from_origin(cell().height);
    let block = Rect::new(0.0, 0.0, 110.0 * 9.0, 36.0 * 20.0);
    assert!(block.contains_rect(g.placement), "{:?} in {block:?}", g.placement);
    // The shader box is the mark grown by its margin, in placement terms.
    let shader = g.mark + g.placement.origin().to_vec2();
    assert!((shader.inflate(-g.margin, -g.margin).x0 - mark.x0).abs() < 1e-6);
    assert!((shader.inflate(-g.margin, -g.margin).height() - mark.height()).abs() < 1e-6);
    assert!(g.word.y0 > g.mark.y1 - g.margin, "the wordmark is under the mark");
    assert_eq!(g.dot, Size::new(4.5, 5.0));
}

#[test]
fn ribbons_extend_the_sides_and_recolour_without_restarting_the_mark() {
    let g = geometry(view(), cell(), true).expect("a landing fits");
    let plain = geometry_of();
    let centre = |g: Geometry| g.mark.center() + g.placement.origin().to_vec2();
    assert_eq!(centre(g), centre(plain));
    assert!(g.mark.width() > plain.mark.width());
    let before = scene_at(&g, Policy::On, 1.0);
    assert_eq!(surface_values(&before)[7][1].to_bits(), (-1.0_f32).to_bits());
    let colours = LogoColours { ribbon: Some([0x12, 0x34, 0x56]), ..Default::default() };
    let after = before.apply(&recolour(colours, before.rev()), Policy::On).expect("recolour");
    assert_eq!(surface_values(&after)[7][1].to_bits(), 1_193_046_f32.to_bits());
    assert_eq!(uniform(&before, 3).to_bits(), uniform(&after, 3).to_bits());
}

#[test]
fn a_view_too_small_has_no_landing() {
    assert_eq!(geometry(romacs_logo::View { cols: 4, rows: 2, cell_aspect: 0.5 }, cell(), false), None);
    assert_eq!(geometry(view(), Size::new(0.0, 20.0), false), None);
}

#[test]
fn the_mark_assembles_then_turns_and_the_wordmark_rises_in() {
    let g = geometry_of();
    let open = scene_at(&g, Policy::On, 0.0);
    assert_eq!(uniform(&open, 3).to_bits(), 0.0_f32.to_bits(), "assembly starts at nothing");
    assert_eq!(opacity(&open, WORDMARK).to_bits(), 0.0_f32.to_bits());
    assert_eq!((uniform(&open, 4), uniform(&open, 5)), (4.5, 5.0), "the braille dot pitch");
    let settled = scene_at(&g, Policy::On, 3.2);
    assert_eq!(uniform(&settled, 3).to_bits(), 1.0_f32.to_bits(), "assembled within 3 s");
    assert_eq!(opacity(&settled, WORDMARK).to_bits(), 1.0_f32.to_bits());
    let (a, b) = (scene_at(&g, Policy::On, 4.0), scene_at(&g, Policy::On, 5.0));
    assert_ne!(Value::Num(uniform(&a, 0)), Value::Num(uniform(&b, 0)), "the mark turns on");
    assert!(uniform(&a, 0).abs() <= 17.0 && uniform(&b, 1).abs() <= 9.0);
}

/// The clock stops asking for frames at the end of `MOTION_MS`: nothing may
/// move after it, and what stands is the still frame.
#[test]
fn the_landing_ends_on_its_still_frame_and_the_loading_logo_goes_on() {
    let g = geometry_of();
    let end = f64::from(u32::try_from(romacs_logo::landing::MOTION_MS).unwrap()) / 1000.0;
    assert!(scene_at(&g, Policy::On, end - 0.1).animating());
    let (last, still) = (scene_at(&g, Policy::On, end), scene_at(&g, Policy::Reduced, 0.0));
    assert!(!last.animating());
    assert_eq!(surface_values(&last), surface_values(&still));
    assert_eq!(list_at(&g, &last), list_at(&g, &still));
    let loading = Scene::new(SceneId(1), 1).tick(Duration::ZERO, true)
        .apply(&scene(&g, LogoColours::default(), Policy::On, Turn::Forever), Policy::On).expect("applies")
        .tick(Duration::from_mins(10), true);
    assert!(loading.animating(), "work goes on");
}

#[test]
fn the_six_letters_arrive_in_order_and_snap_together_under_reduced_motion() {
    let g = geometry_of();
    assert!(opacity(&scene_at(&g, Policy::On, 1.0), WORDMARK) < 0.03);
    let ringing = scene_at(&g, Policy::On, 1.72);
    let still = scene_at(&g, Policy::Reduced, 0.0);
    let end = scene_at(&g, Policy::On, 3.0);
    let alpha: Vec<_> = letters().map(|id| opacity(&ringing, id)).collect();
    assert!(alpha.windows(2).all(|pair| pair[0] > pair[1]), "{alpha:?}");
    for id in letters() {
        assert_eq!(opacity(&still, id).to_bits(), 1.0_f32.to_bits());
        assert_eq!(opacity(&end, id).to_bits(), 1.0_f32.to_bits());
        assert_eq!(end.value(id, Prop::Y), still.value(id, Prop::Y));
    }
}

#[test]
fn reduced_motion_is_the_still_frame_at_once() {
    let g = geometry_of();
    let still = scene_at(&g, Policy::Reduced, 0.0);
    assert_eq!(uniform(&still, 3).to_bits(), 1.0_f32.to_bits(), "assembled");
    assert_eq!((uniform(&still, 0), uniform(&still, 1)), (YAW.1, PITCH.1), "posed");
    assert_eq!(uniform(&still, 2).to_bits(), 1.0_f32.to_bits(), "no band of light");
    let later = scene_at(&g, Policy::Reduced, 30.0);
    assert!(!later.animating(), "nothing moves under reduced motion");
    assert_eq!(list_at(&g, &still).targets.len(), 1);
    let list = list_at(&g, &still);
    let items = &list.targets[0].items;
    assert!(matches!(items.last().map(|i| &i.paint), Some(Paint::Path(_))), "the wordmark is drawn");
    assert_eq!(items.last().map(|i| i.opacity), Some(1.0));
}

#[test]
fn the_placement_draws_the_mark_then_the_wordmark_over_nothing() {
    let g = geometry_of();
    let list = list_at(&g, &scene_at(&g, Policy::On, 3.0));
    let root = list.targets.last().expect("a root target");
    assert_eq!(root.size, g.placement.size());
    let kinds: Vec<_> = root.items.iter().map(|i| match &i.paint {
        Paint::Rect(r) => format!("rect {:?}", r.fill.map(|c| c.a)),
        Paint::Sample(s) => format!("sample {:?}", s.source),
        Paint::Path(_) => "path".to_owned(),
    }).collect();
    assert_eq!(kinds, [
        format!("sample {:?}", romacs_scene::draw::Source::Surface(MARK_SURFACE)),
        "path".to_owned(), "path".to_owned(), "path".to_owned(),
        "path".to_owned(), "path".to_owned(), "path".to_owned(),
    ]);
    assert_eq!(root.clear, Color::TRANSPARENT, "no backdrop: the frame shows through");
    let drawn = root.items[0].transform.transform_rect_bbox(Rect::from_origin_size((0.0, 0.0), g.mark.size()));
    assert!((drawn.x0 - g.mark.x0).abs() < 1e-3 && (drawn.y1 - g.mark.y1).abs() < 1e-3, "{drawn:?} at {:?}", g.mark);
}

/// The mark's key light and the wordmark take the theme's colours, and new
/// colours refit the scene in place: its motion runs on.
#[test]
fn the_landing_takes_the_themes_colours_and_keeps_its_motion() {
    let g = geometry_of();
    let stock = scene_at(&g, Policy::On, 1.0);
    let key = |s: &Scene| {
        let k = uniform(s, 7);
        [k.div_euclid(65_536.0), k.div_euclid(256.0) % 256.0, k % 256.0].map(|c| c / 255.0)
    };
    assert_eq!(uniform(&stock, 7).to_bits(), packed(key_light(LogoColours::default().mark)).to_bits());
    let blue = LogoColours { mark: [0x7a, 0xa2, 0xf7], word: [0x10, 0x20, 0x30], ribbon: None };
    let after = stock.apply(&recolour(blue, stock.rev()), Policy::On).expect("the recolour applies");
    let [r, g_, b] = key(&after);
    assert!(b.to_bits() == 1.0_f32.to_bits() && r < g_ && g_ < b, "a blue mark lights the mark blue: {:?}", key(&after));
    assert!(matches!(after.value(WORDMARK, Prop::Fill), Some(Value::Color(c)) if c == Color::rgb8(0x10, 0x20, 0x30)));
    assert_eq!(uniform(&after, 3).to_bits(), uniform(&stock, 3).to_bits(), "the assembly runs on from where it was");
    assert!(after.tracks_of(MARK).count() >= 4, "turn, light and assembly keep their motions");
    // Mid-entrance, the wordmark keeps rising and fading in as an untouched
    // scene does.
    let later = |s: &Scene| s.tick(Duration::from_secs_f64(1.6), true);
    let (control, recoloured) = (later(&stock), later(&after));
    for prop in [Prop::Y, Prop::Opacity] {
        assert_eq!(recoloured.value(WORDMARK, prop), control.value(WORDMARK, prop), "{prop:?} mid-rise");
    }
    assert_eq!(after.tracks_of(WORDMARK).count(), stock.tracks_of(WORDMARK).count(), "the rise keeps its tracks");
    assert!(stock.tracks_of(WORDMARK).count() > 0, "the wordmark is still rising at 1 s");
    // The stock accent gives the warm light the mark was drawn in.
    let [r, g_, b] = key_light(LogoColours::default().mark);
    assert!(r.to_bits() == 1.0_f32.to_bits() && (g_ - 0.86).abs() < 0.02 && (b - 0.62).abs() < 0.02, "{:?}", [r, g_, b]);
}

#[test]
fn a_refit_moves_the_scene_to_new_geometry_and_keeps_its_motion() {
    let g = geometry_of();
    let small = geometry(romacs_logo::View { cols: 80, rows: 18, cell_aspect: 0.45 }, cell(), false).expect("fits");
    let before = scene_at(&g, Policy::On, 1.0);
    let after = before.apply(&refit(&small, LogoColours::default(), before.rev()), Policy::On).expect("the refit applies");
    let revision = |s: &Scene| s.node(WORDMARK).map(|n| n.revision);
    assert!(revision(&after) > revision(&before), "the wordmark's tessellation input changed");
    assert_eq!(uniform(&after, 3).to_bits(), uniform(&before, 3).to_bits(), "the assembly runs on from where it was");
    assert!(after.tracks_of(MARK).count() >= 4, "turn, light and assembly keep their motions");
    let list = list_at(&small, &after.tick(Duration::from_secs(5), true));
    assert_eq!(list.targets[0].size, small.placement.size());
}

#[test]
fn the_shaders_compile_against_the_surface_contract() {
    validate_surface_wgsl(field_wgsl(), &[], SurfaceContract::V1).expect("field WGSL");
    let uniforms: Vec<_> = surface_layout().into_iter().map(|u| (u.name, u.components)).collect();
    validate_surface_wgsl(mark_wgsl(), &uniforms, SurfaceContract::V1).expect("mark WGSL");
    assert!(field_wgsl().contains("R_SEGMENTS"));
    let (width, height) = field_size();
    assert!(width > height && height == 640, "{width}x{height}");
}

#[path = "landing_page.rs"]
mod page;

/// The landing as a window shows it on the software Vulkan adapter (lavapipe).
mod gpu {
    use super::*;
    use super::page::{Look, Page, Picture, device};
    use romacs_renderer_wgpu::{WgpuGlyphAtlas, WgpuRenderer};
    use std::path::PathBuf;

    /// The share of pixels that are far from a black page and red-dominant:
    /// the lit R.
    fn red(picture: &Picture) -> f64 {
        picture.share(|p| p[0] > 90 && p[0] > p[1].saturating_add(40))
    }

    /// The share of pixels lit well above a black page.
    fn ink(picture: &Picture) -> f64 {
        picture.share(|p| p[..3].iter().any(|&c| c > 60))
    }

    #[test]
    fn the_ribbons_follow_the_preview_and_stop_with_the_mark() {
        let Some(device) = device(true) else {
            eprintln!("SKIP: no software (lavapipe) Vulkan adapter");
            return;
        };
        let look = |rgb| Look { colours: LogoColours { ribbon: Some(rgb), ..Default::default() }, ..Look::default() };
        let (teal, amber) = (look([0, 184, 173]), look([240, 150, 0]));
        let still = Page::still(device.clone(), teal).landing(0.0);
        assert_eq!(still.differs(&Page::still(device.clone(), teal).landing(30.0)), 0);
        assert!(still.differs(&Page::still(device.clone(), amber).landing(0.0)) > 1000);
        let (mut teal, mut amber) = (Page::new(device.clone(), teal), Page::new(device, amber));
        // The themed wings already feed the spiral before the bell rings.
        assert!(teal.landing(0.6).differs(&amber.landing(0.6)) > 1000);
        assert!(teal.landing(5.0).differs(&teal.landing(6.0)) > 1000);
        assert_eq!(still.at(0, 0), [0, 0, 0, 255], "no backdrop: the page shows through");
    }

    /// The strike gilds the R. With no ribbons the only amber in the
    /// scene is the setting, so the count is independent of the theme.
    #[test]
    fn the_gold_follows_the_sapphire_strike() {
        let Some(device) = device(true) else {
            eprintln!("SKIP: no software (lavapipe) Vulkan adapter");
            return;
        };
        let mut page = Page::new(device, Look::default());
        let mut gold = |seconds| {
            page.landing(seconds).rgba.chunks_exact(4).filter(|p| {
                p[0] > 145 && p[1] > 95 && p[1] > p[2].saturating_add(32) && p[0] > p[1]
            }).count()
        };
        let (before, during, after) = (gold(1.2), gold(1.6), gold(2.4));
        assert!(before < during && during < after && after > 1000, "{before} -> {during} -> {after}");
    }

    /// Software frames at moments of the open and the loop: the dots, the
    /// solid, the turned object, and the still frame of reduced motion
    /// against its reference.  `ROMACS_SCENE_BLESS=1` rewrites it.
    #[test]
    fn the_landing_draws_on_the_software_adapter() {
        let Some(device) = device(true) else {
            eprintln!("SKIP: no software (lavapipe) Vulkan adapter");
            return;
        };
        let look = Look { page: [0x0a; 3], ..Look::default() };
        let still = Page::still(device.clone(), look).landing(0.0);
        assert!(red(&still) > 0.08, "the lit R fills its place: {:.3}", red(&still));
        let mut moving = Page::new(device, look);
        let [dots, solid, turned, later] = [0.38, 1.8, 6.0, 6.5].map(|t| moving.landing(t));
        assert!(ink(&dots) > 0.01 && red(&dots) < red(&solid),
                "dots before the solid: ink {:.3}, red {:.3} then {:.3}", ink(&dots), red(&dots), red(&solid));
        assert!(turned.differs(&later) > 2000, "the loop moves");
        let path = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("src/render_thread/page_scenes/tests/fixtures/landing-still.png");
        if std::env::var_os("ROMACS_SCENE_BLESS").is_some() {
            still.write(&path);
        }
        let blessed = Picture::read(&path).unwrap_or_else(|| panic!("no reference at {}", path.display()));
        assert_eq!((blessed.width, blessed.height), (still.width, still.height));
        let changed = still.differs(&blessed);
        assert!(still.fraction(changed) < 0.002, "{changed} pixels differ from {}", path.display());
    }

    fn decode(c: u8) -> f64 {
        let c = f64::from(c) / 255.0;
        if c <= 0.04045 { c / 12.92 } else { ((c + 0.055) / 1.055).powf(2.4) }
    }

    fn encode(linear: f64) -> f64 {
        let l = linear.clamp(0.0, 1.0);
        255.0 * if l <= 0.003_130_8 { l * 12.92 } else { 1.055 * l.powf(1.0 / 2.4) - 0.055 }
    }

    /// The landing over a translucent page far from black is the landing
    /// over that page: where it draws nothing the page shows at its
    /// opacity, to the landing's edges, and what it draws covers the page
    /// as far as the same landing covers a black and a white one (no
    /// backdrop, no dark halo round the glow, no holes).
    #[test]
    fn the_landing_composites_over_a_translucent_frame() {
        const ALPHA: f32 = 0.7;
        let Some(device) = device(true) else {
            eprintln!("SKIP: no software (lavapipe) Vulkan adapter");
            return;
        };
        let over = |page, alpha| Page::still(device.clone(), Look { page, alpha, ..Look::default() }).landing(0.0);
        let (black, white) = (over([0; 3], 1.0), over([255; 3], 1.0));
        let shown = over([124, 195, 178], ALPHA);
        let page = shown.at(0, 0);
        assert!(page[3].abs_diff(romacs_display_protocol::Color::channel(ALPHA)) <= 1, "the page is translucent: {page:?}");
        assert!(page[1] > 60, "the page is far from black: {page:?}");
        for (x, y) in [(shown.width - 1, 0), (0, shown.height - 1), (shown.width - 1, shown.height - 1), (0, 4)] {
            assert_eq!(shown.at(x, y), page, "({x}, {y}) at the landing's edge shows the page");
        }
        let (mut off, mut solid) = (0, 0);
        for ((got, black), white) in shown.rgba.chunks(4).zip(black.rgba.chunks(4)).zip(white.rgba.chunks(4)) {
            let clear = |c: usize| (decode(white[c]) - decode(black[c])).clamp(0.0, 1.0);
            let near = |got: u8, want: f64| (f64::from(got) - want).abs() <= 4.0;
            let lit = (0..3).all(|c| near(got[c], encode(decode(black[c]) + decode(page[c]) * clear(c))));
            off += usize::from(!lit || !near(got[3], 255.0 - (255.0 - f64::from(page[3])) * clear(1)));
            solid += usize::from(got[3] == 255);
        }
        assert!(shown.fraction(off) < 0.002, "{off} pixels are not the landing over the page");
        assert!(shown.fraction(solid) > 0.05, "the R is opaque over the translucent page: {solid}");
    }

    /// A window scrolls the landing out of view and back (M-> then M-<),
    /// and part way (one line up), through the render thread's own
    /// animation path on the software adapter: out of view the frame
    /// draws nothing of it and its scene and surfaces stay; back in view
    /// the same placement shows at the block, where it was, never cells;
    /// part way, it moves with the block's rows.  The scene is never
    /// retired, so its motion goes on where it was.
    #[test]
    fn the_landing_follows_its_block_out_of_view_and_back() {
        use crate::render_thread::text_animations::{Drawn, TextAnimations};
        use romacs_display_protocol::frame_glyphs::FrameGlyph;
        use romacs_display_protocol::text_animation::{TextAnimation, TextAnimationKind};
        let Some((device, queue)) = device(true) else {
            eprintln!("SKIP: no software (lavapipe) Vulkan adapter");
            return;
        };
        let (cols, rows) = (110_u16, 36_u32);
        let frame = std::sync::Arc::new(super::super::super::tests::frame(1, rows, cols));
        let animation = |top: i32| TextAnimation { window: 1, top, cols: cols.into(), rows, anchor: None, rise: None, row_byte: None, fps: 25, moving: top > -rows.cast_signed(),
                                                   still: true, kind: TextAnimationKind::Logo { cell_aspect: 9.0 / 22.0, epoch: 0, colours: LogoColours::default() } };
        let mut renderer = WgpuRenderer::with_device(std::sync::Arc::new(device.clone()),
                                                     std::sync::Arc::new(queue.clone()), wgpu::TextureFormat::Rgba8UnormSrgb, 1.0);
        let mut atlas = WgpuGlyphAtlas::new(&device);
        let mut animations = TextAnimations::default();
        // One frame of the render thread: the evaluator's animations, the
        // scenes brought up to date and drawn, the frame painted.
        let mut show = |top: i32| {
            let retired = animations.replace(vec![(1, animation(top))]);
            animations.prepare_scenes(&frame, true, None, 1.0, &mut renderer);
            renderer.process_shader_surfaces();
            animations.draw_scenes(&mut renderer, &mut atlas);
            let mut painted = std::sync::Arc::clone(&frame);
            animations.paint(&mut painted);
            assert!(retired.is_empty(), "the scene is never retired (top {top})");
            let placements: Vec<u32> = painted.glyph_list().iter().filter_map(|g| match g {
                FrameGlyph::Surface { surface_id, .. } => Some(surface_id.get()),
                _ => None,
            }).collect();
            (animations.drawn(1), placements)
        };
        let (first, placement) = show(0);
        let Some(Drawn::Scene(at)) = first else { panic!("the landing draws as a scene: {first:?}") };
        assert!(at.x0 >= 5.0 && at.y0 >= 20.0, "the placement sits in the block: {at:?}");
        assert_eq!(placement.len(), 1);
        assert_eq!(show(-rows.cast_signed()), (Some(Drawn::Hidden), vec![]), "out of view nothing of it is drawn");
        assert_eq!(show(0), (Some(Drawn::Scene(at)), placement.clone()), "back in view, the same placement where it was");
        let up = at - kurbo::Vec2::new(0.0, 22.0);
        assert_eq!(show(-1), (Some(Drawn::Scene(up)), placement.clone()), "one line up, it moves with the block");
        assert_eq!(show(0), (Some(Drawn::Scene(at)), placement));
    }
}
