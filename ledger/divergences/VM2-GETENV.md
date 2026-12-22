## Environment lookups

| # | mechanism | GNU | romacs | why |
|---|---|---|---|---|
| VM2-GETENV | `getenv` and `last-coding-system-used` | `getenv` encodes a multibyte name and decodes the value it found (`lisp/env.el`), which sets `last-coding-system-used` | the lookup leaves `last-coding-system-used` as it was | A hook or mode that reads a variable while a file is visited would change what the visit reports it was decoded by | <!-- symbols: getenv, last-coding-system-used --> |
