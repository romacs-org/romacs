//! A value shared by its copies until one edits it, as `FrameRows` shares
//! rows: a frame's font tables pass from layout to the renderer this way.

use std::ops::{Deref, DerefMut};
use std::sync::Arc;

/// A `T` whose clones share it. Reading borrows it. Writing copies it
/// first when another clone still holds it. It serializes as its `T`.
#[derive(Clone, Debug, Default, PartialEq, serde::Serialize, serde::Deserialize)]
#[serde(transparent)]
pub struct Shared<T>(Arc<T>);

impl<T> Shared<T> {
    /// Whether SELF and OTHER hold the same value, neither edited since
    /// one was cloned from the other.
    #[must_use]
    pub fn shares(&self, other: &Self) -> bool {
        Arc::ptr_eq(&self.0, &other.0)
    }
}

impl<T> Deref for Shared<T> {
    type Target = T;
    fn deref(&self) -> &T {
        &self.0
    }
}

impl<T: Clone> DerefMut for Shared<T> {
    fn deref_mut(&mut self) -> &mut T {
        Arc::make_mut(&mut self.0)
    }
}

impl<A, T: FromIterator<A>> FromIterator<A> for Shared<T> {
    fn from_iter<I: IntoIterator<Item = A>>(items: I) -> Self {
        Self(Arc::new(items.into_iter().collect()))
    }
}

#[test]
fn a_copy_is_shared_until_one_side_is_edited() {
    let mut kept: Shared<Vec<u8>> = [1, 2].into_iter().collect();
    let sent = kept.clone();
    assert!(kept.shares(&sent));
    kept.push(3);
    assert!(!kept.shares(&sent));
    assert_eq!((&*kept, &*sent), (&vec![1, 2, 3], &vec![1, 2]));
    let held: *const Vec<u8> = &raw const *kept;
    kept.push(4);
    assert!(std::ptr::eq(held, &raw const *kept), "an unshared value is edited in place");
}
