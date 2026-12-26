//! Romacs's libraries a launch loads around the GNU-loadup chain.
use super::{bundled_load_path, load_lisp, mark_phase};
use romacs_vm::Vm;

/// Romacs's Lisp a `--loadup` launch takes from its runtime tree before the
/// chain, on the VM's own `defun`: the session's startup steps. Every library
/// here and below is named as `load` names it on the runtime tree's load path.
pub(super) const CHAIN_LISP: [&str; 1] = ["romacs-startup"];

/// Romacs's layers after the chain that only define, in order, each group
/// where its Lisp test holds (None: always): icomplete, which its completion
/// defaults build on, and the session's command libraries.
const SESSION_DEFINITIONS: [(Option<&str>, &[&str]); 7] = [
    // GNU's icomplete, which lisp/completion/romacs-completion-defaults.el
    // requires and whose own require signals when a runtime lacks it. The
    // orderless and fzf completion styles, matched natively; styles any
    // init can name in `completion-styles', where the runtime has GNU's
    // completion.
    (Some("(require 'icomplete nil t)"), &["romacs-completion-candidates", "romacs-orderless", "romacs-fzf"]),
    // The session's command log is one each interactive process starts
    // itself (`romacs-usage-log-start').
    (None, &["romacs-buffer-switch", "romacs-key-hint", "romacs-quantity", "vm/process", "romacs-usage-log"]),
    // The terminal, over the chain's subr.el and custom.el. Compiled Lisp
    // made ahead while the session is idle, so a first `require' finds its
    // artifact (`romacs-precompile-start').
    (Some("(fboundp 'add-hook)"), &["romacs-term", "romacs-term-events", "romacs-precompile"]),
    // Layers are child frames, which GNU's frame.el makes. Pane chrome,
    // applied to the frame once the session is on its display
    // (romacs-gui-loadup.el), and the chrome colours layers use; the
    // renderer's options (cursor appearance); a bar where
    // text goes in, a block where it does not; Romacs's menus over layers
    // (one look, motion and keyboard model); its icons, in dired and
    // ibuffer too, and each pane's header, off until
    // `romacs-pane-header-mode' is enabled.
    (Some("(fboundp 'make-frame)"), &["romacs-chrome", "romacs-effects", "romacs-cursor", "romacs-layer",
                                      "romacs-popup", "romacs-icons", "romacs-icons-surfaces", "romacs-pane-header"]),
    // Vertical completion with the minibuffer in a layer, off until
    // `romacs-complete-mode' is enabled; evaluation results in a chip after
    // the sexp, off until `romacs-eval-chip-mode' is enabled.
    (Some("(and (fboundp 'make-frame) (featurep 'minibuffer))"), &["romacs-complete", "romacs-eval-chip"]),
    // The scheduler for animations drawn in buffer text, and the startup
    // screen's logo, its first client, where the chain gave them the GNU
    // Lisp they use (simple.el, nadvice.el, timer.el).
    (Some("(and (fboundp 'buffer-disable-undo) (fboundp 'add-function) (fboundp 'run-at-time) (fboundp 'make-composed-keymap))"),
     &["romacs-animate", "romacs-landing"]),
    // Romacs's interactive defaults and the GNU libraries they set, which
    // [`super::before_init`] turns on, where the chain's tree has those libraries
    // (elec-pair, the first, standing for them; a test's scratch tree may not).
    (Some("(require 'elec-pair nil t)"), &["romacs-defaults"]),
];

/// Romacs's editing commands and the libraries they visit and fontify
/// with, among the session's definitions, so a world holds them as its
/// own: the command loop's native dispatch asks that of
/// `romacs-delete-selection-before-command` (`command_loop/dispatch.rs`).
const EDITING_LISP: [&str; 3] = ["romacs-editing", "romacs-project", "romacs-treesit"];

const FONTIFY_LISP: [&str; 3] = ["romacs-fontify-setup", "romacs-fontify-worker", "romacs-fontify"];

/// Libraries a launch's world holds ahead of their first use, which a source
/// boot loads when something asks: the agent sessions, which most sessions
/// load in their first second. They and what they require read nothing of
/// the process as they load.
const PRELOADED_LISP: [&str; 1] = ["romacs-agent"];

/// Every file of Romacs's Lisp a `--loadup` launch loads from its tree but
/// the session's own (`start_session`), which a test's scratch tree stands
/// in for.
#[cfg(test)]
pub(super) fn launch_lisp() -> impl Iterator<Item = &'static str> {
    CHAIN_LISP.into_iter().chain(SESSION_DEFINITIONS.into_iter().flat_map(|(_, paths)| paths.iter().copied()))
        .chain(EDITING_LISP).chain(FONTIFY_LISP)
}

/// Romacs's layers after the chain that only define
/// ([`SESSION_DEFINITIONS`]), and its editing commands ([`EDITING_LISP`]).
/// They read and set nothing of the process, so a world holds them with
/// the chain (world.rs); a source boot takes them after it.
///
/// # Errors
/// Returns an error if a library predicate signals or the VM cannot record
/// a library error.
pub fn install_session_definitions(vm: &mut Vm, dir: &std::path::Path) -> Result<(), String> {
    let own = bundled_load_path(dir)?;
    for (test, names) in SESSION_DEFINITIONS {
        let held = match test { None => true, Some(test) => vm.eval_source(test)? != romacs_vm::Fixed::NIL };
        if held {
            for name in names { load_lisp(vm, &own, name)?; }
        }
    }
    for name in EDITING_LISP.into_iter().chain(FONTIFY_LISP) { load_lisp(vm, &own, name)?; }
    // Preload GUI startup definitions into the world (`romacs--dumping' skips
    // running `romacs-gui-loadup-start') so restored launches skip parsing them.
    if vm.eval_source("(and (fboundp 'romacs--dumping) (romacs--dumping) (fboundp 'normal-top-level))")? != romacs_vm::Fixed::NIL {
        load_lisp(vm, &own, "romacs-gui-loadup")?;
    }
    mark_phase("session-definitions");
    Ok(())
}

/// Load [`PRELOADED_LISP`] into a launch's world, after
/// [`install_session_definitions`].
///
/// # Errors
/// Returns an error if the VM cannot record a library error.
pub fn preload_libraries(vm: &mut Vm, dir: &std::path::Path) -> Result<(), String> {
    let own = bundled_load_path(dir)?;
    for name in PRELOADED_LISP { load_lisp(vm, &own, name)?; }
    Ok(())
}
