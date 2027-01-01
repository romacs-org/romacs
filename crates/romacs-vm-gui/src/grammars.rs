//! The tree-sitter grammars this executable ships (crates/romacs-grammars,
//! ledger/divergences VM2-TREESIT-BUNDLED), registered for every VM it runs,
//! and where what their queries were found to be is kept.

/// Register the bundled grammars with the VM's grammar loader, once per
/// process, before the first VM loads a language.
pub fn register() {
    let grammars = romacs_grammars::BUNDLED.iter().map(|g| romacs_vm::BundledGrammar {
        name: g.name, language: g.language, url: g.url, commit: g.commit,
    }).collect();
    romacs_vm::register_bundled_grammars(grammars);
    // Any session reads and adds to what the user's sessions keep, but one
    // in a fresh HOME makes no cache there.
    if let Some(cache) = crate::startup::cache_dir(|name| std::env::var_os(name)).filter(|cache| cache.is_dir()) {
        romacs_vm::keep_query_decisions(cache.join("queries"));
    }
}
