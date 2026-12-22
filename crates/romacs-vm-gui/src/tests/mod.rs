//! Command journeys which use the library's restored loadup image.
mod editing_commands;

use romacs_vm::Vm;

fn printed(vm: &mut Vm, source: &str) -> String {
    match vm.eval_source(source) {
        Ok(value) => value.display().unwrap(),
        Err(error) => format!("VM-ERROR {error}"),
    }
}
