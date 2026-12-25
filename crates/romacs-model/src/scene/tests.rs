use super::*;
use crate::obj::parse_obj;

#[track_caller]
fn assert_xyz<T: Copy + PartialEq + std::fmt::Debug>(actual: [T; 3], expected: [T; 3]) {
    assert_eq!(actual, expected);
}

fn mesh(text: &str) -> ObjMesh {
    parse_obj(text.as_bytes(), remaining_limits(&[])).unwrap()
}

#[test]
fn frame_is_bbox_midpoint_and_max_distance_over_all_vertices() {
    // The unused vertex (10,0,0) still shapes the frame, as in canvas-3d.
    let scene =
        ModelScene::new(vec![mesh("v 0 0 0\nv 2 0 0\nv 0 2 0\nv 10 0 0\nf 1 2 3\n")]).unwrap();
    assert_xyz(scene.centre(), [5.0, 1.0, 0.0]);
    let expected = (25.0f64 + 1.0).sqrt();
    assert!((scene.radius() - expected).abs() < 1e-12);
    assert_xyz(scene.normalise([5.0, 1.0, 0.0]), [0.0, 0.0, 0.0]);
}

#[test]
fn frame_spans_every_mesh() {
    let scene = ModelScene::new(vec![
        mesh("v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n"),
        mesh("v 3 0 0\nv 4 0 0\nv 3 1 0\nf 1 2 3\n"),
    ])
    .unwrap();
    assert_xyz(scene.centre(), [2.0, 0.5, 0.0]);
    assert_eq!(scene.triangle_count(), 2);
}

#[test]
fn degenerate_triangles_and_scenes_are_rejected() {
    assert_eq!(
        ModelScene::new(vec![mesh(
            "v 0 0 0\nv 1 0 0\nv 2 0 0\nv 0 1 0\nf 1 2 4\nf 1 2 3\n"
        )])
        .unwrap_err(),
        SceneError::DegenerateTriangle { mesh: 0, face: 1 }
    );
    assert_eq!(ModelScene::new(vec![]).unwrap_err(), SceneError::MeshCount);
}

#[test]
fn tiny_triangles_keep_their_normal() {
    // Products of 1e-200 edges underflow without the power-of-two scaling.
    let n = face_normal([[0.0; 3], [1e-200, 0.0, 0.0], [0.0, 1e-200, 0.0]]).unwrap();
    assert_xyz(n, [0.0, 0.0, 1.0]);
    let n = face_normal([[0.0; 3], [5e-324, 0.0, 0.0], [0.0, 5e-324, 0.0]]).unwrap();
    assert_xyz(n, [0.0, 0.0, 1.0]);
    assert!(face_normal([[1.0; 3], [1.0; 3], [1.0; 3]]).is_none());
}

#[test]
fn remaining_limits_shrink_across_meshes() {
    let first = mesh("v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n");
    let left = remaining_limits(&[first]);
    assert_eq!(left.max_vertices, MAX_MODEL_VERTICES - 3);
    assert_eq!(left.max_triangles, MAX_MODEL_TRIANGLES - 1);
}

/// Review MUST 2: validation and framing poll the cancel flag at bounded
/// intervals, so a flag raised mid-scene stops it within one step.
#[test]
fn scene_validation_and_framing_poll_cancellation() {
    let calls = std::cell::Cell::new(0usize);
    let counting = || {
        calls.set(calls.get() + 1);
        false
    };
    // Many triangles: polled through validation.
    let triangles = ObjMesh {
        vertices: vec![[0.0, 0.0, 0.0], [1.0, 0.0, 0.0], [0.0, 1.0, 0.0]],
        triangles: vec![[0, 1, 2]; 1_000_000],
    };
    ModelScene::new_cancellable(vec![triangles.clone()], &counting).unwrap();
    assert!(
        calls.get() >= 1_000_000 / CHECK_EVERY,
        "{} polls",
        calls.get()
    );
    // Many vertices, one triangle: polled through framing.
    calls.set(0);
    let mut points = vec![[0.0, 0.0, 0.0], [1.0, 0.0, 0.0], [0.0, 1.0, 0.0]];
    points.extend((3..1_000_000).map(|i| [f64::from(i), 1.0, 0.0]));
    let vertices = ObjMesh {
        vertices: points,
        triangles: vec![[0, 1, 2]],
    };
    ModelScene::new_cancellable(vec![vertices.clone()], &counting).unwrap();
    assert!(
        calls.get() >= 2 * 1_000_000 / CHECK_EVERY,
        "{} polls",
        calls.get()
    );
    // A flag that rises at the second poll stops at once.
    for mesh in [triangles, vertices] {
        calls.set(0);
        let late = || {
            calls.set(calls.get() + 1);
            calls.get() >= 2
        };
        assert_eq!(
            ModelScene::new_cancellable(vec![mesh], &late),
            Err(SceneError::Cancelled)
        );
        assert_eq!(calls.get(), 2, "no work after the flag rose");
    }
}
