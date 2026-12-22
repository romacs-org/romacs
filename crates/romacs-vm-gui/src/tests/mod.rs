//! Command journeys which use the library's restored loadup image.
mod editing_commands;
mod find_file;
mod install_command;
mod terminal_loadup;
mod terminal_mode;

use romacs_vm::Vm;

fn printed(vm: &mut Vm, source: &str) -> String {
    match vm.eval_source(source) {
        Ok(value) => value.display().unwrap(),
        Err(error) => format!("VM-ERROR {error}"),
    }
}
