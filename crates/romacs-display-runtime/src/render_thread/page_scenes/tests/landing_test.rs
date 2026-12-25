use super::*;
use romacs_display_protocol::text_animation::letters;
use romacs_renderer_wgpu::shader_surface::{SurfaceContract, validate_surface_wgsl};

fn view() -> romacs_logo::View {
    romacs_logo::View { cols: 110, rows: 36, cell_aspect: 0.45 }
}

fn cell() -> Size {
    Size::new(9.0, 20.0)
}

fn geometry_of() -> Geometry {
    geometry(view(), cell(), false).expect("a landing fits")
}

/// The mark's yaw, pitch, light and assembly AGE seconds into the motion.
fn pose_at(turn: Turn, age: Option<f64>) -> [f32; 4] {
    let values = uniforms(&geometry_of(), LogoColours::default(), turn, age);
    std::array::from_fn(|i| values[i][0])
}

#[test]
fn the_landing_sits_where_the_braille_logo_does() {
    let g = geometry_of();
    let placed = romacs_logo::placement(view());
    let mark = Rect::new(placed.mark.0, placed.mark.1, placed.mark.0 + placed.mark.2, placed.mark.1 + placed.mark.3)
        .scale_from_origin(cell().height);
    let block = Rect::new(0.0, 0.0, 110.0 * 9.0, 36.0 * 20.0);
    assert!(block.contains_rect(g.placement), "{:?} in {block:?}", g.placement);
    // The shader box is the mark grown by its margin.
    assert!((g.mark.inflate(-g.margin, -g.margin).x0 - mark.x0).abs() < 1e-6);
    assert!((g.mark.inflate(-g.margin, -g.margin).height() - mark.height()).abs() < 1e-6);
    assert!(g.word.y0 > g.mark.y1 - g.margin, "the wordmark is under the mark");
    assert_eq!(g.dot, Size::new(4.5, 5.0));
    let ribbons = geometry(view(), cell(), true).expect("a landing fits");
    assert!((ribbons.mark.center() - g.mark.center()).hypot() < 1e-6, "ribbons leave the mark where it was");
    assert!(ribbons.mark.width() > g.mark.width());
}

#[test]
fn a_view_too_small_has_no_landing() {
    assert_eq!(geometry(romacs_logo::View { cols: 4, rows: 2, cell_aspect: 0.5 }, cell(), false), None);
    assert_eq!(geometry(view(), Size::new(0.0, 20.0), false), None);
}

/// Its frames at a few ages, as they have been since the mark was drawn.
#[test]
fn the_mark_assembles_as_it_turns_into_its_pose_under_one_pass_of_light() {
    let near = |age, want: [f32; 4]| {
        let pose = pose_at(Turn::Once, Some(age));
        assert!(pose.iter().zip(want).all(|(a, b)| (a - b).abs() < 1e-4), "at {age}: {pose:?}, not {want:?}");
    };
    near(0.0, [12.0, -6.0, 0.0, 0.0]);
    near(1.4, [11.713_93, -5.950_04, 0.2, 0.5]);
    near(4.5, [2.5, -4.340_92, 0.642_857, 1.0]);
    near(9.0, [-7.0, 2.834_774, 1.0, 1.0]);
}

/// The clock stops asking for frames at the end of `MOTION_MS`: nothing may
/// move after it, and what stands is the still frame.
#[test]
fn the_landing_ends_on_its_still_frame_and_the_loading_logo_goes_on() {
    let end = f64::from(u32::try_from(MOTION_MS).unwrap()) / 1000.0;
    let still = pose_at(Turn::Once, None);
    assert_eq!(still.map(f32::to_bits), [YAW.1, PITCH.1, 1.0, 1.0].map(f32::to_bits), "posed, lit and assembled");
    assert_ne!(pose_at(Turn::Once, Some(end - 0.1)).map(f32::to_bits), still.map(f32::to_bits));
    assert_eq!(pose_at(Turn::Once, Some(end)).map(f32::to_bits), still.map(f32::to_bits));
    assert_eq!(letters(end).map(f32::to_bits), [1.0_f32; 6].map(f32::to_bits));
    let loading = |age| pose_at(Turn::Forever, Some(age));
    assert!((loading(9.0 - 0.5)[0] - loading(9.0 + 0.5)[0]).abs() < 1e-4, "it turns back the way it came");
    assert!(loading(600.0)[..2] != loading(600.1)[..2] && loading(7.1)[2] < 0.1, "work goes on");
    assert_eq!(loading(600.0)[3].to_bits(), 1.0_f32.to_bits(), "it is assembled once");
}

/// The mark's key light and the wordmark take the theme's colours.
#[test]
fn the_landing_takes_the_themes_colours() {
    let lit = |colours| uniforms(&geometry_of(), colours, Turn::Once, None)[7];
    let stock = LogoColours::default();
    assert_eq!(lit(stock)[1].to_bits(), (-1.0_f32).to_bits(), "no ribbons");
    let ribbon = lit(LogoColours { ribbon: Some([0x12, 0x34, 0x56]), ..stock })[1];
    assert_eq!(ribbon.to_bits(), 1_193_046_f32.to_bits());
    let blue = lit(LogoColours { mark: [0x7a, 0xa2, 0xf7], ..stock })[0];
    let [r, g, b] = [blue.div_euclid(65_536.0), blue.div_euclid(256.0) % 256.0, blue % 256.0];
    assert!(b.to_bits() == 255.0_f32.to_bits() && r < g && g < b, "a blue mark lights the mark blue: {:?}", [r, g, b]);
    // The stock accent gives the warm light the mark was drawn in.
    let [r, g, b] = key_light(stock.mark);
    assert!(r.to_bits() == 1.0_f32.to_bits() && (g - 0.86).abs() < 0.02 && (b - 0.62).abs() < 0.02, "{:?}", [r, g, b]);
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

/// The wordmark's letters rise in one after the other, each to its place.
#[test]
fn the_letters_come_in_one_after_the_other() {
    let near = |age, want: [f32; 6]| {
        let arrived = letters(age);
        assert!(arrived.iter().zip(want).all(|(a, b)| (a - b).abs() < 1e-4), "at {age}: {arrived:?}, not {want:?}");
    };
    near(0.0, [0.0; 6]);
    near(1.0, [0.018_884, 0.013_401, 0.009_903, 0.007_549, 0.005_898, 0.004_703]);
    near(2.0, [1.0, 0.977_962, 0.765_79, 0.551_964, 0.346_195, 0.198_052]);
    near(3.0, [1.0; 6]);
}

#[path = "landing_page.rs"]
mod page;

/// The landing as a window shows it on the software Vulkan adapter (lavapipe).
mod gpu {
    use super::*;
    use super::page::{Look, Page, Picture, device};
    use romacs_renderer_wgpu::WgpuRenderer;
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

    /// A lost device takes the mark's surfaces and the letters' mask with
    /// it: the next frame draws both again, as they were.
    #[test]
    fn the_landing_comes_back_whole_after_a_lost_device() {
        let Some(device) = device(true) else {
            eprintln!("SKIP: no software (lavapipe) Vulkan adapter");
            return;
        };
        let mut page = Page::still(device, Look::default());
        let before = page.landing(0.0);
        page.lose_device();
        assert!(page.landing(0.0).rgba == before.rgba, "the landing is not what it was");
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
        let mut animations = TextAnimations::default();
        // One frame of the render thread: the evaluator's animations, the
        // scenes brought up to date, the frame painted.
        let mut show = |top: i32| {
            let retired = animations.replace(vec![(1, animation(top))]);
            animations.prepare_scenes(&frame, true, None, 1.0, &mut renderer);
            renderer.process_shader_surfaces();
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
