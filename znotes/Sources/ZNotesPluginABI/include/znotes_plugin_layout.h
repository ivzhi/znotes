/* Host-only: struct sizes and offsets as the C compiler sees them (layout tests). Not part of the plugin ABI. */
#ifndef ZNOTES_PLUGIN_LAYOUT_H
#define ZNOTES_PLUGIN_LAYOUT_H
#include <stddef.h>
size_t zn_abi_layout_count(void);
const char *zn_abi_layout_name(size_t i);
size_t zn_abi_layout_value(size_t i);
#endif
