#include <tree_sitter/api.h>
#include <regex.h>

// translate-c makes regex_t opaque (it has bitfields), so Zig cannot
// size it; clang evaluates the enum constant instead.
enum { SIF_REGEX_SIZE = sizeof(regex_t), SIF_REGEX_ALIGN = _Alignof(regex_t) };
