/*
 * CrashGuard: which plugin was running when znotes crashed (docs/plugins/api.md, "Защита от сбоев").
 *
 * The state lives in a small file mapped with MAP_SHARED (`plugins/inflight`): stores into it survive a crash of
 * the process, so the next launch reads who was guilty.
 *
 *  - Around every call into plugin code the main thread writes the plugin's slot into `current` (one store, no
 *    system call) and restores the previous value afterwards. While the host works inside such a call (a host
 *    function called by the plugin) `current` is ZCG_HOST and `caller` holds the calling plugin's slot: a crash there
 *    is not the plugin's fault. While the host reads the plugin's arguments or writes its out-pointers, `current` is
 *    the caller's slot again (CrashGuard.pluginMemory): a bad pointer from the plugin is the plugin's crash.
 *  - A crash under ZCG_HOST in a call from the same plugin in two runs in a row disables that plugin
 *    (ZCG_CULPRIT_HOST_TWICE): heap damage by the plugin, or a host bug the plugin triggers at every launch.
 *  - A signal handler (SIGSEGV, SIGBUS, SIGILL, SIGABRT, SIGTRAP, SIGFPE) on any thread where no mark applies checks
 *    the PC, LR and up to ZCG_MAX_FRAMES frame-pointer frames against the __TEXT ranges of loaded plugins and
 *    writes the matching slot into `blamed`. Then it restores the previous handler and re-raises the signal, so
 *    the system crash report is still written. Only async-signal-safe operations.
 *
 * Slots are 1-based; slot ids are stored in the file so the next launch can map a slot to a plugin id.
 */
#ifndef ZNOTES_CRASHGUARD_H
#define ZNOTES_CRASHGUARD_H

#include <stdint.h>
#include <stddef.h>

#define ZCG_NONE 0u
#define ZCG_HOST 0xFFFFFFFFu
#define ZCG_MAX_SLOTS 120u
#define ZCG_ID_LEN 128u
#define ZCG_MAX_FRAMES 32u

/* Maps (creating if needed) the state file. Returns 0 on success, -1 otherwise (then marks are kept in memory). */
int zcg_open(const char *path);

#define ZCG_CULPRIT_NONE 0
#define ZCG_CULPRIT_PLUGIN 1     /* the previous run crashed in the plugin's code or memory */
#define ZCG_CULPRIT_HOST_TWICE 2 /* the last two runs crashed in the host inside a call from the plugin */

/* What the previous run left: the guilty plugin id into `out` (NUL-terminated) and ZCG_CULPRIT_PLUGIN or
 * ZCG_CULPRIT_HOST_TWICE; ZCG_CULPRIT_NONE when nobody is guilty (clean exit, crash outside plugins, a single crash
 * in the host during a plugin call, a file of another version). Also decides what zcg_reset keeps as the suspect. */
int zcg_previous_culprit(char *out, size_t cap);

/* Clears the file for this run (after zcg_previous_culprit), keeping the new suspect. */
void zcg_reset(void);

/* For tests: unmaps the file (as if the process ended here, marks included); marks go back to memory. */
void zcg_close(void);

/* Slot of a plugin id in this run (assigned on first use, written to the file). 0 when the table is full. */
uint32_t zcg_slot(const char *plugin_id);

/* Sets `current` (main thread only) and returns the previous value. */
uint32_t zcg_enter(uint32_t mark);
void zcg_leave(uint32_t previous);
uint32_t zcg_current(void);

/* Sets `caller` (the plugin slot a host function works for; main thread only) and returns the previous value. */
uint32_t zcg_set_caller(uint32_t slot);
uint32_t zcg_caller(void);

/* Registers the __TEXT range of the image that contains `address_in_image` for `slot`. Returns 0 on success. */
int zcg_add_image(uint32_t slot, const void *address_in_image);

/* Installs the signal handlers and an alternate signal stack for the calling (main) thread. Idempotent. */
int zcg_install(void);

/* For tests: the slot whose code contains `pc`, `lr` or a frame of the frame-pointer chain starting at `fp`
 * within [stack_lo, stack_hi); 0 when none. */
uint32_t zcg_attribute(uintptr_t pc, uintptr_t lr, uintptr_t fp, uintptr_t stack_lo, uintptr_t stack_hi);

/* For tests: the slot whose __TEXT range contains `address`; 0 when none. */
uint32_t zcg_slot_of_address(uintptr_t address);

#endif
