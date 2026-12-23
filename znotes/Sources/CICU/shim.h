// The system ICU (libicucore) that NSRegularExpression runs on. Only the regex C API is used, for diagnostics:
// uregex_open reports why and where a pattern is invalid, which NSRegularExpression does not.
#include <unicode/uregex.h>
