## String helpers and callbacks

| # | Mechanism | GNU | Romacs | Why |
|---|---|---|---|---|
| TRIM-MATCH-DATA | `string-trim`, `string-trim-left`, `url-unhex-string`, `gnus-url-unhex-string` | They match, so the caller's match data is lost. | The match data is kept. | Parsers clean one group and then read the next: an invite with a quoted attendee name never finished importing. Test: `test/romacs/lisp/match-data-kept-tests.el`. | <!-- symbols: string-trim, string-trim-left, url-unhex-string, gnus-url-unhex-string -->
