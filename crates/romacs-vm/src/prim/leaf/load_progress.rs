//! `romacs--loads-in-progress`: the loader's steps still under way.
use super::{Fault, Leaf, Value};
use crate::prim::Out;

impl Leaf<'_> {
    /// Each step the loader has entered and not finished, in entry order across turns,
    /// as (FILE LINE ORDINAL BYTE).
    pub(crate) fn loads_in_progress(&mut self) -> Out {
        let entered: Vec<(String, usize, usize, usize)> = self.vm.loads_entered()
            .map(|(file, line, ordinal, byte)| (file.to_string_lossy().into_owned(), line, ordinal, byte))
            .collect();
        let mut loads = Vec::with_capacity(entered.len());
        for (file, line, ordinal, byte) in entered {
            let file = self.string(&file);
            let int = |n: usize| Value::integer(n).map_err(Fault::Error);
            let fields = [file, int(line)?, int(ordinal)?, int(byte)?];
            loads.push(self.list(&fields));
        }
        Ok(self.list(&loads))
    }

    /// `lread.c` `build_load_history`: update `load-history` for FILENAME from
    /// `current-load-list`, replacing an old entry when ENTIRE else merging.
    /// Returns the values to write through `set` when `load-history` is watched.
    pub(crate) fn build_load_history(
        &mut self,
        filename: Value,
        entire: bool,
    ) -> std::result::Result<Vec<Value>, Fault> {
        self.quittable(|cx| {
            cx.vm.build_load_history(filename, entire).map_err(|err| cx.load_fault(err))
        })
    }

    fn load_fault(&self, err: String) -> Fault {
        if self.vm.mutator.propagated_escape.is_some() {
            Fault::Escape
        } else {
            Fault::Error(err)
        }
    }

    /// Use the same name and read path as a load, without evaluating the file.
    pub(crate) fn load_source_stamp(&mut self, file: Value) -> Out {
        const LIMIT: u64 = 1 << 20;
        let name = self.vm.source_string(file).map_err(Fault::Error)?.to_owned();
        let Some((path, _)) = self.quittable(|cx| {
            cx.vm.source_path(&name, false).map_err(|err| cx.load_fault(err))
        })? else {
            return Ok(Value::NIL);
        };
        let (named, path) = crate::Vm::load_paths(&path).map_err(Fault::Error)?;
        let failure = |e: std::io::Error| Fault::Error(format!("Cannot inspect {}: {e}", path.display()));
        let mut input = crate::host::open_input(&path, libc::O_NONBLOCK).map_err(failure)?;
        // HOST(Path::is_file, pure): inspect metadata returned by the host input.
        if !input.stat().map_err(failure)?.is_file() {
            return Err(Fault::Error("Expected regular Lisp source".into()));
        }
        let bytes = input.read_range(0, LIMIT + 1).map_err(failure)?;
        if bytes.len() as u64 > LIMIT {
            return Err(Fault::Error("Lisp source exceeds 1 MiB".into()));
        }
        let source = self.string(&named);
        let hash = self.string(&crate::digest::sha256_hex(&bytes));
        Ok(self.cons(source, hash))
    }
}
