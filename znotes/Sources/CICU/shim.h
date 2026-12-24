// The system ICU (libicucore) that NSRegularExpression runs on. The regex C API is used for diagnostics:
// uregex_open reports why and where a pattern is invalid, which NSRegularExpression does not.
#include <unicode/uregex.h>

// Plural rules (CLDR): exported by libicucore, but the SDK has no header for them. A stable ICU C API since 4.8.
typedef struct UPluralRules UPluralRules;
UPluralRules *uplrules_open(const char *locale, UErrorCode *status);
void uplrules_close(UPluralRules *rules);
int32_t uplrules_select(const UPluralRules *rules, double number, UChar *keyword, int32_t capacity, UErrorCode *status);
