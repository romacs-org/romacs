## Observable by a package

| # | mechanism | GNU | romacs | why |
|---|---|---|---|---|
| VM2-BLOCK | the `romacs-block` text and overlay property | An unknown property: nothing reads it | A rounded box behind the text it covers: `(romacs-block . PLIST)`, or a list of these with the outermost first, four deep. The VM reads it for the text a window shows (`crates/romacs-vm/src/display/blocks.rs`), layout places it over the laid out rows (`crates/romacs-layout/src/blocks.rs`) and the renderer paints it over the window's background and under the text's own (`crates/romacs-renderer-wgpu/src/renderer/blocks.rs`). It changes no width, wrap, motion, hit test or measure. A malformed value draws nothing and signals nothing. `--batch` ignores it | GNU has no way to draw a box round lines of text; `:box` faces outline runs of characters. The name is Romacs's own, so a package written for GNU cannot meet it | <!-- symbols: romacs-block -->
