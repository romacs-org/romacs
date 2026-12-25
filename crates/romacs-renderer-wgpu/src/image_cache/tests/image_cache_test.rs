use super::*;

#[test]
fn lru_victim_prefers_least_recent_stamp_over_smallest_id() {
    // Insert order 1, 2, 3 (stamps 1, 2, 3), then id 1 is accessed again
    // (stamp 4). FIFO-by-smallest-id would evict 1; LRU must evict 2.
    let entries = [
        (ImageId::new(1), 4u64),
        (ImageId::new(2), 2),
        (ImageId::new(3), 3),
    ];
    assert_eq!(
        lru_unpresented_victim(entries.iter().copied(), &RetainedImageSet::default()),
        Some(ImageId::new(2))
    );
}

#[test]
fn lru_victim_repeated_touches_protect_hot_entries() {
    // 3 was inserted last but 1 and 3 were both re-read afterwards; the
    // coldest entry is 2 regardless of insertion order.
    let entries = [
        (ImageId::new(1), 5u64),
        (ImageId::new(2), 2),
        (ImageId::new(3), 6),
    ];
    assert_eq!(
        lru_unpresented_victim(entries.iter().copied(), &RetainedImageSet::default()),
        Some(ImageId::new(2))
    );
}

#[test]
fn lru_victim_matches_insert_order_when_never_touched() {
    let entries = [
        (ImageId::new(1), 1u64),
        (ImageId::new(2), 2),
        (ImageId::new(3), 3),
    ];
    assert_eq!(
        lru_unpresented_victim(entries.iter().copied(), &RetainedImageSet::default()),
        Some(ImageId::new(1))
    );
}

#[test]
fn lru_victim_of_no_entries_is_none() {
    assert_eq!(
        lru_unpresented_victim(std::iter::empty(), &RetainedImageSet::default()),
        None
    );
}

#[test]
fn retiring_image_is_released_only_after_its_presentation_stops_referencing_it() {
    let image = ImageId::new(41);
    let mut lifecycle = ImageResidencyLifecycle::default();
    lifecycle.request_retirement(image);

    let retained = [image].into_iter().collect::<RetainedImageSet>();
    assert!(lifecycle.take_releasable(&retained).is_empty());
    assert_eq!(lifecycle.take_releasable(&RetainedImageSet::default()), [image]);
}

#[test]
fn lru_never_selects_an_image_referenced_by_an_active_presentation() {
    let retained = [ImageId::new(1)].into_iter().collect::<RetainedImageSet>();
    let entries = [(ImageId::new(1), 1u64), (ImageId::new(2), 2)];

    assert_eq!(
        lru_unpresented_victim(entries.into_iter(), &retained),
        Some(ImageId::new(2))
    );
}
