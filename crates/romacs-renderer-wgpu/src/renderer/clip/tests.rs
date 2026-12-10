use super::{clip_new_rect_vertices, clip_new_rounded_vertices};
use crate::vertex::{RectVertex, RoundedRectVertex};

#[test]
fn partial_box_clip_contains_sharp_and_rounded_vertices() {
    let clip = romacs_display_protocol::Rect::new(12.0, 7.0, 6.0, 5.0);
    let color = [1.0; 4];
    let mut sharp = vec![
        RectVertex {
            position: [10.0, 5.0],
            color,
        },
        RectVertex {
            position: [20.0, 5.0],
            color,
        },
        RectVertex {
            position: [20.0, 15.0],
            color,
        },
        RectVertex {
            position: [10.0, 5.0],
            color,
        },
        RectVertex {
            position: [20.0, 15.0],
            color,
        },
        RectVertex {
            position: [10.0, 15.0],
            color,
        },
    ];
    clip_new_rect_vertices(&mut sharp, 0, Some(&clip));
    assert!(sharp.iter().all(|v| (12.0..=18.0).contains(&v.position[0])));
    assert!(sharp.iter().all(|v| (7.0..=12.0).contains(&v.position[1])));

    let template = RoundedRectVertex {
        position: [0.0, 0.0],
        color,
        rect_min: [10.0, 5.0],
        rect_max: [20.0, 15.0],
        params: [1.0, 3.0],
        style_params: [0.0; 4],
        color2: color,
    };
    let mut rounded = [
        [10.0, 5.0],
        [20.0, 5.0],
        [20.0, 15.0],
        [10.0, 5.0],
        [20.0, 15.0],
        [10.0, 15.0],
    ]
    .map(|position| RoundedRectVertex {
        position,
        ..template
    })
    .to_vec();
    clip_new_rounded_vertices(&mut rounded, 0, Some(&clip));
    assert!(
        rounded
            .iter()
            .all(|v| (12.0..=18.0).contains(&v.position[0]))
    );
    assert!(
        rounded
            .iter()
            .all(|v| (7.0..=12.0).contains(&v.position[1]))
    );
    assert!(
        rounded
            .iter()
            .all(|v| v.rect_min == [10.0, 5.0] && v.rect_max == [20.0, 15.0])
    );
}
