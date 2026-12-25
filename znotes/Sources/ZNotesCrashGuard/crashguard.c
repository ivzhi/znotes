#include "znotes_crashguard.h"

#include <dlfcn.h>
#include <fcntl.h>
#include <mach-o/loader.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#define ZCG_MAGIC 0x3147435Au /* "ZCG1" */
#define ZCG_VERSION 2u /* 2: `caller` and `suspect` */
#define ZCG_FILE_SIZE 16384u
#define ZCG_MAX_RANGES 256u

typedef struct {
    uint32_t magic;
    uint32_t version;
    _Atomic uint32_t current; /* main thread's mark: NONE, HOST or a slot */
    _Atomic uint32_t blamed;  /* written by the signal handler: a slot, or HOST for "not a plugin" */
    _Atomic uint32_t caller;  /* while `current` is HOST: slot of the plugin whose call the host is running (0: unknown) */
    uint32_t reserved;
    /* Plugin id (slots differ between runs) the previous run crashed under HOST in a call from; kept by zcg_reset. */
    char suspect[ZCG_ID_LEN];
    char ids[ZCG_MAX_SLOTS][ZCG_ID_LEN];
} zcg_state;

_Static_assert(sizeof(zcg_state) <= ZCG_FILE_SIZE, "state must fit the file");

/* This run's marks and slot ids. Until the file is live (zcg_open + zcg_reset), marks go here only: calls stay
 * cheap and nothing survives a crash. Afterwards `state` points to the mapped file. */
static zcg_state memory_state = { .magic = ZCG_MAGIC, .version = ZCG_VERSION };
static zcg_state *state = &memory_state;
static zcg_state *file; /* mapped, still holding the previous run's data until zcg_reset */
static uint32_t slots_used;
/* What zcg_reset writes to `suspect` (decided by zcg_previous_culprit from the previous run's data). */
static char next_suspect[ZCG_ID_LEN];

typedef struct { uintptr_t start, end; uint32_t slot; } zcg_range;
static zcg_range ranges[ZCG_MAX_RANGES];
static _Atomic uint32_t range_count;

static const int signals[] = { SIGSEGV, SIGBUS, SIGILL, SIGABRT, SIGTRAP, SIGFPE };
#define ZCG_NSIG (sizeof signals / sizeof signals[0])
static struct sigaction previous[ZCG_NSIG];
static int installed;

int zcg_open(const char *path) {
    if (file) return 0;
    int fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0644);
    if (fd < 0) return -1;
    struct stat st;
    if (fstat(fd, &st) != 0 || (st.st_size < (off_t)ZCG_FILE_SIZE && ftruncate(fd, ZCG_FILE_SIZE) != 0)) {
        close(fd);
        return -1;
    }
    void *p = mmap(NULL, ZCG_FILE_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (p == MAP_FAILED) return -1;
    file = p;
    return 0;
}

/* The id of `slot` in `st` into `out`; 0 when the slot or its id is not valid. */
static int slot_id(const zcg_state *st, uint32_t slot, char *out, size_t cap) {
    if (slot < 1 || slot > ZCG_MAX_SLOTS) return 0;
    const char *id = st->ids[slot - 1];
    size_t n = strnlen(id, ZCG_ID_LEN);
    if (n == 0 || n >= ZCG_ID_LEN || n >= cap) return 0;
    memcpy(out, id, n);
    out[n] = 0;
    return 1;
}

int zcg_previous_culprit(char *out, size_t cap) {
    next_suspect[0] = 0;
    if (!out || cap == 0) return ZCG_CULPRIT_NONE;
    out[0] = 0;
    /* Another version (or not our file): nobody is guilty, the file starts over at zcg_reset. */
    if (!file || state == file || file->magic != ZCG_MAGIC || file->version != ZCG_VERSION) return ZCG_CULPRIT_NONE;
    uint32_t blamed = atomic_load(&file->blamed);
    uint32_t current = atomic_load(&file->current);
    uint32_t slot = 0;
    if (blamed == ZCG_HOST) slot = 0;                    /* a crash outside plugin code on another thread */
    else if (blamed != ZCG_NONE) slot = blamed;          /* attributed by the signal handler */
    else if (current != ZCG_HOST) slot = current;        /* the main thread was inside this plugin's code */
    if (slot_id(file, slot, out, cap)) return ZCG_CULPRIT_PLUGIN;
    out[0] = 0;
    /* The host crashed on the main thread inside a call from a plugin: the plugin is a suspect. The same suspect
     * twice in a row is disabled; a single host crash disables nobody. Any other end of the run clears it. */
    uint32_t caller = atomic_load(&file->caller);
    char id[ZCG_ID_LEN];
    if (blamed != ZCG_NONE || current != ZCG_HOST || caller == 0 || !slot_id(file, caller, id, sizeof id)) return ZCG_CULPRIT_NONE;
    size_t n = strnlen(file->suspect, ZCG_ID_LEN);
    if (n < ZCG_ID_LEN && !strncmp(file->suspect, id, ZCG_ID_LEN)) {
        size_t k = strlen(id);
        if (k >= cap) return ZCG_CULPRIT_NONE;
        memcpy(out, id, k + 1);
        return ZCG_CULPRIT_HOST_TWICE;
    }
    memcpy(next_suspect, id, strlen(id) + 1);
    return ZCG_CULPRIT_NONE;
}

void zcg_reset(void) {
    if (!file || state == file) return;
    memset(file, 0, sizeof *file);
    file->magic = ZCG_MAGIC;
    file->version = ZCG_VERSION;
    memcpy(file->suspect, next_suspect, sizeof file->suspect);
    memcpy(file->ids, memory_state.ids, sizeof file->ids);
    atomic_store(&file->current, atomic_load(&memory_state.current));
    atomic_store(&file->caller, atomic_load(&memory_state.caller));
    state = file; /* from now on marks survive a crash */
}

void zcg_close(void) {
    if (!file) return;
    if (state == file) {
        atomic_store(&memory_state.current, atomic_load(&file->current));
        atomic_store(&memory_state.caller, atomic_load(&file->caller));
        state = &memory_state;
    }
    munmap(file, ZCG_FILE_SIZE);
    file = NULL;
    next_suspect[0] = 0;
}

uint32_t zcg_slot(const char *plugin_id) {
    if (!plugin_id || !plugin_id[0]) return 0;
    size_t n = strnlen(plugin_id, ZCG_ID_LEN);
    if (n >= ZCG_ID_LEN) return 0;
    for (uint32_t i = 0; i < slots_used; i++) {
        if (!strncmp(memory_state.ids[i], plugin_id, ZCG_ID_LEN)) return i + 1;
    }
    if (slots_used >= ZCG_MAX_SLOTS) return 0;
    uint32_t i = slots_used++;
    memcpy(memory_state.ids[i], plugin_id, n + 1);
    if (state == file) memcpy(file->ids[i], plugin_id, n + 1);
    return i + 1;
}

uint32_t zcg_enter(uint32_t mark) {
    uint32_t prev = atomic_load_explicit(&state->current, memory_order_relaxed);
    atomic_store_explicit(&state->current, mark, memory_order_relaxed);
    return prev;
}

void zcg_leave(uint32_t previous_mark) { atomic_store_explicit(&state->current, previous_mark, memory_order_relaxed); }

uint32_t zcg_current(void) { return atomic_load_explicit(&state->current, memory_order_relaxed); }

uint32_t zcg_set_caller(uint32_t slot) {
    uint32_t prev = atomic_load_explicit(&state->caller, memory_order_relaxed);
    atomic_store_explicit(&state->caller, slot, memory_order_relaxed);
    return prev;
}

uint32_t zcg_caller(void) { return atomic_load_explicit(&state->caller, memory_order_relaxed); }

int zcg_add_image(uint32_t slot, const void *address_in_image) {
    if (slot == 0 || !address_in_image) return -1;
    Dl_info info;
    if (!dladdr(address_in_image, &info) || !info.dli_fbase) return -1;
    const struct mach_header_64 *mh = info.dli_fbase;
    if (mh->magic != MH_MAGIC_64) return -1;
    const uint8_t *cmd = (const uint8_t *)(mh + 1);
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)cmd;
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            if (!strncmp(seg->segname, "__TEXT", sizeof seg->segname)) {
                uintptr_t start = (uintptr_t)mh;
                uintptr_t end = start + (uintptr_t)seg->vmsize;
                uint32_t n = atomic_load(&range_count);
                for (uint32_t k = 0; k < n; k++) if (ranges[k].start == start) return 0; /* same image again */
                if (n >= ZCG_MAX_RANGES) return -1;
                ranges[n].start = start;
                ranges[n].end = end;
                ranges[n].slot = slot;
                atomic_store(&range_count, n + 1); /* published after the entry is complete */
                return 0;
            }
        }
        cmd += lc->cmdsize;
    }
    return -1;
}

static uintptr_t strip(uintptr_t a) { return a & 0x0000FFFFFFFFFFFFull; }

uint32_t zcg_slot_of_address(uintptr_t address) {
    uintptr_t a = strip(address);
    uint32_t n = atomic_load(&range_count);
    for (uint32_t k = 0; k < n; k++) if (a >= ranges[k].start && a < ranges[k].end) return ranges[k].slot;
    return 0;
}

uint32_t zcg_attribute(uintptr_t pc, uintptr_t lr, uintptr_t fp, uintptr_t stack_lo, uintptr_t stack_hi) {
    uint32_t s;
    if ((s = zcg_slot_of_address(pc))) return s;
    if ((s = zcg_slot_of_address(lr))) return s;
    for (uint32_t i = 0; i < ZCG_MAX_FRAMES; i++) {
        if (fp < stack_lo || fp > stack_hi - 2 * sizeof(uintptr_t) || (fp & 7)) break;
        const uintptr_t *frame = (const uintptr_t *)fp;
        uintptr_t next = frame[0], ret = frame[1];
        if ((s = zcg_slot_of_address(ret))) return s;
        if (next <= fp) break; /* the chain must go up the stack */
        fp = next;
    }
    return 0;
}

static void handler(int sig, siginfo_t *info, void *uc_) {
    (void)info;
    ucontext_t *uc = uc_;
    int on_main = pthread_main_np();
    uint32_t cur = atomic_load(&state->current);
    /* On the main thread a mark decides: a plugin's slot (already written) or HOST (nobody). */
    if (!(on_main && cur != ZCG_NONE) && atomic_load(&state->blamed) == ZCG_NONE && uc && uc->uc_mcontext) {
        pthread_t t = pthread_self();
        uintptr_t hi = (uintptr_t)pthread_get_stackaddr_np(t);
        uintptr_t lo = hi - (uintptr_t)pthread_get_stacksize_np(t);
#if defined(__arm64__)
        uintptr_t pc = (uintptr_t)arm_thread_state64_get_pc(uc->uc_mcontext->__ss);
        uintptr_t lr = (uintptr_t)arm_thread_state64_get_lr(uc->uc_mcontext->__ss);
        uintptr_t fp = (uintptr_t)arm_thread_state64_get_fp(uc->uc_mcontext->__ss);
#elif defined(__x86_64__) /* only for CI on Intel runners: the app is arm64 */
        uintptr_t pc = (uintptr_t)uc->uc_mcontext->__ss.__rip;
        uintptr_t fp = (uintptr_t)uc->uc_mcontext->__ss.__rbp;
        /* No LR: in a function without a frame, or after a call to a bad address, the return address is on top of the stack. */
        uintptr_t sp = (uintptr_t)uc->uc_mcontext->__ss.__rsp;
        uintptr_t lr = sp >= lo && sp <= hi - sizeof(uintptr_t) && !(sp & 7) ? *(const uintptr_t *)sp : 0;
#else
#error "CrashGuard: read the registers of this architecture"
#endif
        uint32_t slot = zcg_attribute(pc, lr, fp, lo, hi);
        /* Another thread crashed outside plugin code: the main thread's mark does not apply. */
        if (slot || !on_main) atomic_store(&state->blamed, slot ? slot : ZCG_HOST);
    }
    for (size_t i = 0; i < ZCG_NSIG; i++) {
        if (signals[i] == sig) { sigaction(sig, &previous[i], NULL); break; }
    }
    /* Pending until this handler returns; then the previous handler or the default action (crash report) runs. */
    raise(sig);
}

int zcg_install(void) {
    if (installed) return 0;
    stack_t current_stack;
    if (sigaltstack(NULL, &current_stack) == 0 && (current_stack.ss_flags & SS_DISABLE)) {
        stack_t ss;
        ss.ss_size = 64 * 1024;
        ss.ss_sp = malloc(ss.ss_size);
        ss.ss_flags = 0;
        if (ss.ss_sp) sigaltstack(&ss, NULL);
    }
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_sigaction = handler;
    sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sigemptyset(&sa.sa_mask);
    for (size_t i = 0; i < ZCG_NSIG; i++) {
        if (sigaction(signals[i], &sa, &previous[i]) != 0) return -1;
    }
    installed = 1;
    return 0;
}
