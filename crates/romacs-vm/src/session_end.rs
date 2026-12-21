//! The end of a session whose process ends with it.
use crate::Vm;
use std::mem::{forget, take};

/// The VM of a session whose process ends once this drops. Every field
/// drops as an ordinary VM's does, which ends what outlives the process or
/// is seen outside it: children, terminals, the browser, connections,
/// temporary files. Only the heap, its names and its code stay, for the
/// kernel to take in one piece: destroying them one by one takes longer
/// the longer the session ran.
pub struct SessionVm(Vm);

impl SessionVm {
    #[must_use]
    pub fn new(vm: Vm) -> Self {
        Self(vm)
    }
}

impl std::ops::Deref for SessionVm {
    type Target = Vm;
    fn deref(&self) -> &Vm {
        &self.0
    }
}

impl std::ops::DerefMut for SessionVm {
    fn deref_mut(&mut self) -> &mut Vm {
        &mut self.0
    }
}

impl Drop for SessionVm {
    fn drop(&mut self) {
        self.0.leave_heap();
    }
}

impl Vm {
    /// Take the heap out of the VM without destroying what it holds. An
    /// object that holds a resource of the process (`Object::foreign_resource`)
    /// keeps it inside, but for a database, which is closed here.
    fn leave_heap(&mut self) {
        self.sqlite_open.close();
        forget((take(&mut self.objects), take(&mut self.conses), take(&mut self.closures), take(&mut self.cells)));
        // What grows with the code and names loaded: neither reaches outside.
        forget((take(&mut self.functions), take(&mut self.names), take(&mut self.symbol_names)));
        forget((take(&mut self.mutator_rest.execution), take(&mut self.mutator_rest.spare_programs)));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{data::Object, sqlite::State};
    use std::sync::Arc;

    /// The owners of a heap object left once the VM in END has dropped.
    fn owners_left<T>(end: impl FnOnce(Vm) -> T) -> usize {
        let mut vm = Vm::new();
        let handle = vm.sqlite_open.handle("closed".into(), State::Database(None));
        let object = Arc::downgrade(&handle);
        vm.allocate_object(Object::Sqlite(handle));
        drop(end(vm));
        object.strong_count()
    }

    #[test]
    fn a_session_s_end_destroys_no_heap_object() {
        assert_eq!(owners_left(|vm| vm), 0, "an ordinary VM destroys its heap");
        assert_eq!(owners_left(SessionVm::new), 1);
    }
}
