#include "tree_sitter/parser.h"

#include <string.h>

// Comments and string contents, which the generated lexer can't do alone:
// #- and -# only open and close a block comment when alone on their line,
// and a # inside a string is not a comment.

enum TokenType { COMMENT, BLOCK_COMMENT, STRING_CONTENT, STRING_END, REF_START, ERROR_SENTINEL };

void *tree_sitter_scx_external_scanner_create(void) { return NULL; }
void tree_sitter_scx_external_scanner_destroy(void *payload) { (void)payload; }
unsigned tree_sitter_scx_external_scanner_serialize(void *payload, char *buffer) {
    (void)payload;
    (void)buffer;
    return 0;
}
void tree_sitter_scx_external_scanner_deserialize(void *payload, const char *buffer, unsigned length) {
    (void)payload;
    (void)buffer;
    (void)length;
}

static bool is_blank(int32_t c) { return c == ' ' || c == '\t'; }
static bool is_line_end(TSLexer *lexer) {
    return lexer->lookahead == '\n' || lexer->lookahead == '\r' || lexer->eof(lexer);
}
static void skip_blanks(TSLexer *lexer) {
    while (is_blank(lexer->lookahead)) lexer->advance(lexer, false);
}
static void to_line_end(TSLexer *lexer) {
    while (!is_line_end(lexer)) lexer->advance(lexer, false);
}

// Stops before a `$` that starts a variable name; any other `$` is content,
// so a stray one doesn't break the string.
static bool scan_string_content(TSLexer *lexer) {
    bool has_content = false;
    lexer->result_symbol = STRING_CONTENT;
    for (;;) {
        int32_t c = lexer->lookahead;
        if (c == '"' || c == '\\' || c == '\n' || c == '\r' || lexer->eof(lexer)) break;
        if (c == '$') {
            lexer->mark_end(lexer);
            lexer->advance(lexer, false);
            c = lexer->lookahead;
            if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || c == '_') return has_content;
            has_content = true;
            continue;
        }
        lexer->advance(lexer, false);
        has_content = true;
    }
    lexer->mark_end(lexer);
    return has_content;
}

// After the `#-` line: runs to the next line holding only `-#`, or to the end
// of the file.
static bool scan_block_comment_body(TSLexer *lexer) {
    lexer->result_symbol = BLOCK_COMMENT;
    for (;;) {
        if (lexer->eof(lexer)) {
            lexer->mark_end(lexer);
            return true;
        }
        lexer->advance(lexer, false);
        skip_blanks(lexer);
        if (lexer->lookahead == '-') {
            lexer->advance(lexer, false);
            if (lexer->lookahead == '#') {
                lexer->advance(lexer, false);
                skip_blanks(lexer);
                if (is_line_end(lexer)) {
                    lexer->mark_end(lexer);
                    return true;
                }
            }
        }
        to_line_end(lexer);
    }
}

static bool is_name_start(int32_t c) { return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || c == '_'; }
static bool is_name_char(int32_t c) { return is_name_start(c) || (c >= '0' && c <= '9') || c == '-'; }
static void skip_space(TSLexer *lexer) {
    while (is_blank(lexer->lookahead) || lexer->lookahead == '\n' || lexer->lookahead == '\r') lexer->advance(lexer, false);
}

// At a name that may start a reference. The token is zero-width; the name
// is only read ahead to refuse a keyword, or a path followed by `=`.
static bool scan_ref_start(TSLexer *lexer) {
    lexer->mark_end(lexer);
    lexer->result_symbol = REF_START;
    char first[6];
    unsigned len = 0;
    while (is_name_char(lexer->lookahead)) {
        if (len < sizeof first) first[len] = (char)lexer->lookahead;
        len++;
        lexer->advance(lexer, false);
    }
    if ((len == 3 && memcmp(first, "use", 3) == 0) || (len == 4 && memcmp(first, "true", 4) == 0) ||
        (len == 5 && memcmp(first, "false", 5) == 0))
        return false;
    for (;;) {
        skip_space(lexer);
        if (lexer->lookahead != '.') break;
        lexer->advance(lexer, false);
        skip_space(lexer);
        if (lexer->lookahead == '"') {
            do lexer->advance(lexer, false);
            while (lexer->lookahead != '"' && !is_line_end(lexer));
            if (lexer->lookahead == '"') lexer->advance(lexer, false);
        } else {
            if (lexer->lookahead == '$') lexer->advance(lexer, false);
            while (is_name_char(lexer->lookahead)) lexer->advance(lexer, false);
        }
    }
    return lexer->lookahead != '=';
}

bool tree_sitter_scx_external_scanner_scan(void *payload, TSLexer *lexer, const bool *valid_symbols) {
    (void)payload;
    bool recovering = valid_symbols[ERROR_SENTINEL];
    if (valid_symbols[STRING_CONTENT] && !recovering) {
        if (scan_string_content(lexer)) return true;
        if (lexer->lookahead == '"') {
            lexer->advance(lexer, false);
            lexer->mark_end(lexer);
            lexer->result_symbol = STRING_END;
            return true;
        }
        // An unterminated string ends at the end of its line.
        if (is_line_end(lexer)) {
            lexer->result_symbol = STRING_END;
            return true;
        }
        return false;
    }
    if (!valid_symbols[COMMENT] && !valid_symbols[BLOCK_COMMENT] && !valid_symbols[REF_START]) return false;

    bool line_start = lexer->get_column(lexer) == 0;
    while (is_blank(lexer->lookahead) || lexer->lookahead == '\n' || lexer->lookahead == '\r') {
        if (lexer->lookahead == '\n') line_start = true;
        lexer->advance(lexer, true);
    }
    if (valid_symbols[REF_START] && !recovering && is_name_start(lexer->lookahead)) return scan_ref_start(lexer);
    if (lexer->lookahead != '#') return false;
    lexer->advance(lexer, false);

    if (line_start && lexer->lookahead == '-') {
        lexer->advance(lexer, false);
        skip_blanks(lexer);
        if (is_line_end(lexer)) {
            to_line_end(lexer);
            return scan_block_comment_body(lexer);
        }
    }
    to_line_end(lexer);
    lexer->mark_end(lexer);
    lexer->result_symbol = COMMENT;
    return true;
}
