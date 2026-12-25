/* The crate's Kotlin grammar with the scanner of scanner.c. */
#include "tree_sitter/parser.h"

const TSLanguage *tree_sitter_kotlin(void);

void *romacs_kotlin_scanner_create(void);
void romacs_kotlin_scanner_destroy(void *);
bool romacs_kotlin_scanner_scan(void *, TSLexer *, const bool *);
unsigned romacs_kotlin_scanner_serialize(void *, char *);
void romacs_kotlin_scanner_deserialize(void *, const char *, unsigned);

/* Call it once: it writes what it returns. */
const TSLanguage *romacs_kotlin_language(void) {
    static TSLanguage language;
    language = *tree_sitter_kotlin();
    language.external_scanner.create = romacs_kotlin_scanner_create;
    language.external_scanner.destroy = romacs_kotlin_scanner_destroy;
    language.external_scanner.scan = romacs_kotlin_scanner_scan;
    language.external_scanner.serialize = romacs_kotlin_scanner_serialize;
    language.external_scanner.deserialize = romacs_kotlin_scanner_deserialize;
    return &language;
}
