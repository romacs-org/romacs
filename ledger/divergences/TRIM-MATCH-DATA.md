## String helpers and callbacks

| # | Mechanism | GNU | Romacs | Why |
|---|---|---|---|---|
| TRIM-MATCH-DATA | `string-trim`, `string-trim-left`, `url-unhex-string`, `gnus-url-unhex-string` | They match, so the caller's match data is lost. | The match data is kept. | Parsers clean one group and then read the next: an invite with a quoted attendee name never finished importing. Test: `test/romacs/lisp/match-data-kept-tests.el`. | <!-- symbols: string-trim, string-trim-left, url-unhex-string, gnus-url-unhex-string -->
| SYNTAX-PPSS-MATCH-DATA | `syntax-propertize`, and so `syntax-ppss` | The mode's rules match, so the caller's match data is lost the first time new text is scanned. | The match data is kept. | `reftex-toc` failed on any document with a section that had not been displayed. Test: `test/romacs/lisp/read-only-kept-tests.el`. | <!-- symbols: syntax-propertize, syntax-ppss -->
