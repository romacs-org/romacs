//! Union-find: which of the nodes numbered from 0 are linked.

pub(crate) struct DisjointSet {
    /// Each node's parent, a root being its own, and its rank.
    nodes: Vec<(usize, u8)>,
}

impl DisjointSet {
    pub(crate) fn new(len: usize) -> Self {
        Self { nodes: (0..len).map(|i| (i, 0)).collect() }
    }

    /// Add a node linked to no other.
    pub(crate) fn push(&mut self) -> usize {
        let id = self.nodes.len();
        self.nodes.push((id, 0));
        id
    }

    /// The root of `x`, the same for all linked to it until the next union.
    pub(crate) fn find(&mut self, mut x: usize) -> usize {
        while self.nodes[x].0 != x {
            let grand = self.nodes[self.nodes[x].0].0;
            self.nodes[x].0 = grand;
            x = grand;
        }
        x
    }

    /// Link `a` and `b`.  Returns whether they were not.
    pub(crate) fn union(&mut self, a: usize, b: usize) -> bool {
        let (ra, rb) = (self.find(a), self.find(b));
        if ra == rb {
            return false;
        }
        match self.nodes[ra].1.cmp(&self.nodes[rb].1) {
            std::cmp::Ordering::Less => self.nodes[ra].0 = rb,
            std::cmp::Ordering::Greater => self.nodes[rb].0 = ra,
            std::cmp::Ordering::Equal => {
                self.nodes[rb].0 = ra;
                self.nodes[ra].1 += 1;
            }
        }
        true
    }
}
