## Observable by a package

| # | mechanism | GNU | romacs | why |
|---|---|---|---|---|
| VM2-CODING-DOS-LOOKAHEAD | UTF-8 DOS decoding after a carriage return | Pinned GNU saves the input position after the lookahead byte. Decoding `(unibyte-string 13 13)` with `utf-8-dos` returns one CR and malformed UTF-8 after CR can lose its lead byte | `coding_decode_utf8` retries or flushes from the lookahead byte itself, keeping both CRs and the malformed bytes for the line-end pass after it | Visiting and saving a DOS file must preserve those bytes, including at the end of a partial read | <!-- symbols: decode-coding-region, decode-coding-string, insert-file-contents -->
