## Observable by a package

| # | mechanism | GNU | romacs | why |
|---|---|---|---|---|
| LISP-BROWSE-URL-MAIL-SAFE | what a `mailto:` URL may put in a draft | `browse-url-mail` hands every header the URL names to `compose-mail` as decoded, line breaks included, and inserts the body raw, so a link can add `Fcc` or an MML `<#part filename=...>` tag that attaches a file when the user sends. | `browse-url-mail` keeps the headers `browse-url--mail-headers` names, each on one line, and quotes MML tags in the body in Message mode. Recipients, subject and plain text are as GNU's. `test/romacs/lisp/browse-url-mail-tests.el` | A click in a web page in Romacs's browser composes, so any site writes the URL. RFC 6068, sections 4 and 7, asks clients to leave out unsafe headers. | <!-- symbols: browse-url-mail, browse-url--mail-headers, browse-url--mail-fields -->
