## Observable by a package

| # | mechanism | GNU | romacs | why |
|---|---|---|---|---|
| VM2-FRAME-SCROLL-BARS | `frame-scroll-bar-width`, `frame-scroll-bar-height` | GNU reports the pixel area reserved for enabled scroll bars in `src/frame.c` | Both queries return zero, including on frames with scroll bar parameters | Romacs draws no scroll bars. Side windows need the same geometry as the window queries in VM2-WIN3. | <!-- symbols: frame-scroll-bar-width, frame-scroll-bar-height -->
