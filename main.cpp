/*
 * ps3recomp game project -- entry point template.
 *
 * This is the runner. It boots a lifted title through the toolkit's PPU
 * scaffold: allocate the flat guest VM, load the PPU ELF named on the command
 * line, register the lifted function table and the HLE NID handlers, start a
 * frame clock, and dispatch the entry OPD.
 *
 * The scaffold does the work; nothing below reimplements it. ppu_load_elf,
 * ppu_recomp_register, ppu_hle_init, ppu_sysprx_register, ppu_fs_register,
 * lv2_init_syscalls and ppu_run all come from the toolkit, compiled into this
 * project from PS3RECOMP_DIR (see CMakeLists.txt). What is left here is the
 * part a port owns: which backend to present through, how the frame clock is
 * paced, and whatever diagnostics the title turns out to need.
 *
 * runtime/ppu/tests/boot_main.cpp in the toolkit is the same boot in its
 * fully-instrumented form -- crash filter, hang watchdog, guest-PC sampling
 * profiler. Read it when a boot goes wrong; copy from it what the title
 * needs. It is deliberately not what a fresh project starts with.
 *
 * The one part that IS duplicated from it is the frame clock below, because a
 * port is expected to change its pacing and a shared one would be the wrong
 * shape for that. It was copied faithfully, comments and all. If a pacing bug
 * is fixed in one of the two, look at the other.
 *
 * This builds on Windows, macOS and Linux. CI builds and runs it against the
 * boot smoke title on the last two, and compile-checks it against clang-cl on
 * the first (tools/check_ppu_scaffold.py).
 */

/* The lifter's generated header, which declares ppu_context and the function
 * table. It comes first: everything below is written against that struct. */
#include "ppu_recomp.h"

/* The Win32 names -- Sleep, GetTickCount64, CreateThread, InterlockedIncrement,
 * VirtualAlloc, the scalar typedefs -- from one place. On Windows this is a
 * passthrough to <windows.h>; off Windows the toolkit's shim supplies the same
 * names over pthreads and mmap, so the call sites below are written once. */
#include "settings/settings.h"
#include "unlock_trainer.h"
#include "save_art.h"
#include "pose_pin.h"
#include "sim_steps.h"
#include "win32_compat.h"

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <atomic>
#include <chrono>
#include <cstring>
#include <thread>
#include "ps3emu/thread_name.h"   /* ps3_thread_name: every platform; a no-op where there is no API */
#include "ps3emu/ps3_ftrace.h"    /* PS3_FTRACE: the frame-pacing spans below */
#include "rsx_frame_lock.h"       /* the vblank clock in step with the screen */
#include <cmath>

#ifndef _WIN32
#include "posix_mmap.h"   /* mmap: the guest arena, see alloc_guest_vm */
#endif

#if defined(__APPLE__)
#include <CoreFoundation/CoreFoundation.h>   /* the main thread's run loop, see run_guest */
#include <condition_variable>
#if defined(__APPLE__)
#include <pthread/qos.h>
#endif
#include <atomic>
#include <mutex>
#include <pthread.h>
#include <TargetConditionals.h>
#endif

#ifdef _WIN32
/* timeBeginPeriod: <windows.h> arrives with WIN32_LEAN_AND_MEAN set, which
 * excludes the multimedia timer API, so it is asked for by name -- and after
 * windows.h, since timeapi.h uses UINT. No shim exists off Windows because
 * there is nothing to shim: the 15.6 ms default timer granularity this works
 * around is a Windows problem. */
#include <timeapi.h>
#endif

/* ---------------------------------------------------------------------------
 * What the scaffold gives this file
 * -----------------------------------------------------------------------*/
extern "C" {
uint32_t ppu_load_elf(const char* path);      /* ELF -> guest RAM, returns entry OPD */
void     ppu_recomp_register(void);           /* generated: lifted table -> address map */
void     ppu_hle_init(void);                  /* firmware import NID -> HLE handler */
extern "C" void cellGame_init_from_paramsfo(const char* sfo_path); /* libs/system/cellGame.c */
void     ppu_sysprx_register(void);           /* boot-critical CRT (sys_initialize_tls, ...) */
void     ppu_fs_register(void);               /* cellFs over the real game directory */
void     lv2_init_syscalls(void);             /* the lv2 syscall table */
int      ppu_run(uint32_t entry_opd, uint32_t stack_top);

/* This project's own: load whatever real system PRX modules the title needs
 * into guest RAM and register their exports. stubs.cpp has the empty version
 * a game with no lifted PRX wants. */
void     ps3_load_prx_modules(void);

extern const char* ppu_vfs_root;              /* host dir the PS3 mount points map into */
void     ps3_host_quit(const char* why);      /* cellSysutil.c: REQUEST_EXITGAME, then exit 0 */

/* sys_ppu_thread.c: the main thread's stack, as sys_ppu_thread_get_stack_information
 * reports it. Left at 0 it names VM_STACK_BASE, the first created thread's stack. */
extern uint32_t g_ppu_main_stack_addr;
extern uint32_t g_ppu_main_stack_size;

/* The status the guest handed to sys_process_exit. A title that exits that way
 * never returns through ppu_run, so this is only read on the path where the
 * entry function unwound instead. */
extern int     g_sys_process_exit_called;
extern int32_t g_sys_process_exit_code;

/* Host-provided symbols the runtime and the HLE libraries link against. */
uint8_t* vm_base = nullptr;
extern uint32_t ppu_vm_size;                  /* ppu_loader.cpp: the OOB guard */

/* Guest-callback dispatch. g_ps3_guest_caller is the hook the HLE runtime
 * calls back into recompiled code through -- cellSysutil events and the GCM
 * vblank/flip handlers. ppu_guest_call does the OPD -> dispatch. */
typedef void (*ps3_guest_caller_fn)(uint32_t, uint64_t, uint64_t, uint64_t, uint64_t,
                                    uint64_t, uint64_t, uint64_t, uint64_t);
extern ps3_guest_caller_fn g_ps3_guest_caller;
uint64_t ppu_guest_call(uint32_t, uint64_t, uint64_t, uint64_t, uint64_t,
                        uint64_t, uint64_t, uint64_t, uint64_t);

/* The GCM half of the frame clock. */
void     cellGcmTickVBlank(void);
void     cellGcmTickFlip(void);
int      cellGcm_take_flip_pending(void);
void     cellGcm_rsx_process_fifo(void);      /* drain get -> put */
void     cellGcm_fifo_kick_wait(unsigned ms); /* wake early for a pending fence */
unsigned cellGcm_flip_request_count(void);
void     cellGcm_set_vblank_observer(void (*)(uint32_t opd, uint32_t count,
                                          uint32_t burst_index, uint32_t age_us));
void     ppu_register_function(uint64_t addr, void (*fn)(ppu_context*));
void     cellGcm_pace_counters(uint64_t* out, unsigned n);
}

/* ---------------------------------------------------------------------------
 * RSX present backend
 * -----------------------------------------------------------------------*/
/* D3D12 on Windows, Metal on Apple, and the null backend's headless software
 * path anywhere else -- the same selection runtime/host/host_posix.c and the
 * toolkit's boot harness make. All three expose the same three entry points,
 * so the frame clock below is backend-agnostic. */
#if defined(_WIN32)
extern "C" int  rsx_d3d12_backend_init(uint32_t w, uint32_t h, const char* title);
extern "C" void rsx_d3d12_backend_present(void);
extern "C" int  rsx_d3d12_backend_pump_messages(void);
#  define rsx_backend_init    rsx_d3d12_backend_init
#  define rsx_backend_present rsx_d3d12_backend_present
#  define rsx_backend_pump    rsx_d3d12_backend_pump_messages
#  define RSX_BACKEND_NAME    "D3D12"
#elif defined(__APPLE__)
extern "C" int  rsx_metal_backend_init(uint32_t w, uint32_t h, const char* title);
extern "C" void rsx_metal_backend_present(void);
extern "C" int  rsx_metal_backend_pump_messages(void);
extern "C" int  rsx_metal_backend_refresh_phase(double* since_shown_s, double* refresh_s);
#  define rsx_backend_refresh_phase rsx_metal_backend_refresh_phase
#  define rsx_backend_init    rsx_metal_backend_init
#  define rsx_backend_present rsx_metal_backend_present
#  define rsx_backend_pump    rsx_metal_backend_pump_messages
#  define RSX_BACKEND_NAME    "Metal"
#elif defined(PS3RECOMP_RSX_VULKAN)
extern "C" int  rsx_vulkan_backend_init(uint32_t w, uint32_t h, const char* title);
extern "C" void rsx_vulkan_backend_present(void);
extern "C" int  rsx_vulkan_backend_pump_messages(void);
#  define rsx_backend_init    rsx_vulkan_backend_init
#  define rsx_backend_present rsx_vulkan_backend_present
#  define rsx_backend_pump    rsx_vulkan_backend_pump_messages
#  define RSX_BACKEND_NAME    "Vulkan"
#else
extern "C" int  rsx_null_backend_init(uint32_t w, uint32_t h, const char* title);
extern "C" void rsx_null_backend_present(void);
extern "C" int  rsx_null_backend_pump_messages(void);
#  define rsx_backend_init    rsx_null_backend_init
#  define rsx_backend_present rsx_null_backend_present
#  define rsx_backend_pump    rsx_null_backend_pump_messages
#  define RSX_BACKEND_NAME    "null (headless software)"
#endif
/* When the screen last showed a frame and its refresh period, for the vblank
 * clock. Only the Metal backend reports it; elsewhere the clock runs free. */
#ifndef rsx_backend_refresh_phase
static inline int rsx_backend_refresh_phase(double*, double*) { return 0; }
#endif

/* ---------------------------------------------------------------------------
 * Configuration
 * -----------------------------------------------------------------------*/
/* The flat VM must span every region the PS3 memory map uses, not just the
 * game image: sys_ppu_thread_create puts thread stacks at 0xD0000000, so a
 * smaller arena makes every spawned thread's stack access out of bounds. */
#define VM_SIZE       0x100010000ull   /* the full 32-bit guest space + a 64K guard */
#define STACK_TOP     0x0FF00000u      /* main-thread stack, below the 0x10000000 segment */
#define STACK_SIZE    0x00100000u      /* what the main thread is told it has */
#define WINDOW_WIDTH  1280
#define WINDOW_HEIGHT 720

/* ---------------------------------------------------------------------------
 * Frame clock
 * -----------------------------------------------------------------------*/
/* On real hardware the RSX raises a vblank interrupt about 60 times a second
 * and that is what drives the game's frame loop. With no RSX it is synthesized
 * here: a host thread calls cellGcmTickVBlank/TickFlip, which invoke the
 * handlers the guest registered, and drains the GCM FIFO. Without this the
 * title initialises, registers its handlers and then waits forever.
 *
 * The ticks are driven off real elapsed time rather than off how long present()
 * took. A hidden or occluded window makes present block hard, and pacing the
 * ticks behind it paces the whole game behind it. */
static volatile LONG g_frames_presented = 0;

/* Frames handed to the backend at a guest FLIP boundary -- one per frame the
 * guest actually finished. The presents made before the guest's first flip, so
 * a fresh window is not left blank through a long boot, carry no guest frame
 * and are deliberately not counted. */
extern "C" unsigned ppu_boot_frames_presented(void)
{
    return (unsigned)g_frames_presented;
}

/* PS3_FTRACE kinds of the port's own, past the toolkit's (cellGcmSys.c uses
 * 20-26): the host present of a guest flip, and two BCES00548 functions the
 * frame loop calls through its vtables -- the frame semaphore wait
 * (0x001988B0) and the render half of the frame driver (0x0019199C). */
enum { pain_ft_sema_wait = 27, pain_ft_render = 28, pain_ft_present = 30 };

/* PS3_VBLANK_STATS=1: where each frame's time went, from the main thread at
 * its frame boundary (the return of the frame semaphore wait). A frame whose
 * wait returned at once (under 0.5 ms) found its vblank token already posted:
 * it overran. "Late" frames are the ones longer than two vblanks plus 1.5 ms.
 * Per frame, from the toolkit's counters: time the frame spun on the RSX
 * reference, and how much of that the walker was idle (and idle at a park);
 * time the walker sat at a park it had not yet seen patched; the frame
 * clock's present. One [frame-pace] line every 10 s. */
namespace frame_pace {
bool on;
thread_local bool in_render;
uint64_t vblank_ns;
std::atomic<uint64_t> present_ns{0};
struct Sum {
    uint64_t frames = 0, waited = 0, sem_ns = 0, interval_ns = 0, max_interval_ns = 0;
    uint64_t spin_ns = 0, spin_idle_ns = 0, spin_parked_ns = 0, park_late_ns = 0, present_ns = 0;
};
struct Window { Sum all, late; uint64_t start_ns = 0; } window;
uint64_t last_return_ns, last_counters[10], last_present_ns;

uint64_t now_ns()
{
    return (uint64_t)std::chrono::duration_cast<std::chrono::nanoseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count();
}

void add(Sum& s, uint64_t sem, uint64_t interval, const uint64_t* d, uint64_t present)
{
    s.frames++;
    s.waited += sem >= 500000;
    s.sem_ns += sem;
    s.interval_ns += interval;
    if (interval > s.max_interval_ns) s.max_interval_ns = interval;
    s.spin_ns += d[1]; s.spin_idle_ns += d[2]; s.spin_parked_ns += d[3]; s.park_late_ns += d[6];
    s.present_ns += present;
}

void print(uint64_t now)
{
    const auto& a = window.all;
    const auto& l = window.late;
    const double f = a.frames ? double(a.frames) : 1, lf = l.frames ? double(l.frames) : 1;
    const double secs = double(now - window.start_ns) / 1e9;
    std::fprintf(stderr,
        "[frame-pace] frames=%llu fps=%.2f waited=%llu sem_wait_ms=%.2f frame_ms=%.2f max=%.1f | per frame: "
        "ref_spin_ms=%.2f (walker idle %.2f, at a park %.2f) park_unseen_ms=%.2f present_ms=%.2f | late=%llu: "
        "frame_ms=%.2f ref_spin_ms=%.2f (walker idle %.2f, at a park %.2f) park_unseen_ms=%.2f present_ms=%.2f\n",
        (unsigned long long)a.frames, a.frames / (secs > 0 ? secs : 1), (unsigned long long)a.waited,
        a.sem_ns / f / 1e6, a.interval_ns / f / 1e6, a.max_interval_ns / 1e6,
        a.spin_ns / f / 1e6, a.spin_idle_ns / f / 1e6, a.spin_parked_ns / f / 1e6, a.park_late_ns / f / 1e6,
        a.present_ns / f / 1e6, (unsigned long long)l.frames, l.interval_ns / lf / 1e6, l.spin_ns / lf / 1e6,
        l.spin_idle_ns / lf / 1e6, l.spin_parked_ns / lf / 1e6, l.park_late_ns / lf / 1e6, l.present_ns / lf / 1e6);
}

void frame_boundary(uint64_t entered, uint64_t returned)
{
    uint64_t c[10];
    cellGcm_pace_counters(c, 10);
    const uint64_t present = present_ns.load(std::memory_order_relaxed);
    if (last_return_ns) {
        uint64_t d[10];
        for (int i = 0; i < 10; ++i) d[i] = c[i] - last_counters[i];
        const uint64_t interval = returned - last_return_ns, sem = returned - entered;
        add(window.all, sem, interval, d, present - last_present_ns);
        if (interval > 2 * vblank_ns + 1500000) add(window.late, sem, interval, d, present - last_present_ns);
    }
    if (!window.start_ns) window.start_ns = returned;
    if (returned - window.start_ns >= 10000000000ull) {
        print(returned);
        window = {};
        window.start_ns = returned;
    }
    last_return_ns = returned;
    last_present_ns = present;
    std::memcpy(last_counters, c, sizeof c);
}
} // namespace frame_pace

static void pain_frame_sema_wait_hook(ppu_context* ctx)
{
    const uint64_t t0 = frame_pace::now_ns(), ft0 = PS3_FT_ON() ? ps3_ft_now() : 0;
    func_001988B0(ctx);
    if (ft0) ps3_ft_span(pain_ft_sema_wait, (uint32_t)GetCurrentThreadId() & 0xFFu, 0, 0, ft0, ps3_ft_now());
    /* Only the wait the render half of the frame makes (at 0x00191BDC) is
     * the frame boundary; boot calls the same function on another thread. */
    if (frame_pace::on && frame_pace::in_render) frame_pace::frame_boundary(t0, frame_pace::now_ns());
}

static void pain_render_hook(ppu_context* ctx)
{
    const uint64_t t0 = PS3_FT_ON() ? ps3_ft_now() : 0;
    const bool outer = !frame_pace::in_render;
    frame_pace::in_render = true;
    func_0019199C(ctx);
    if (outer) frame_pace::in_render = false;
    if (t0) ps3_ft_span(pain_ft_render, (uint32_t)GetCurrentThreadId() & 0xFFu, 0, 0, t0, ps3_ft_now());
}

/* Only with PS3_FTRACE or PS3_VBLANK_STATS set: the wrappers call the lifted
 * functions unchanged and only read the clock around them. */
static void install_frame_trace_hooks()
{
    const char* ft = getenv("PS3_FTRACE");
    const char* st = getenv("PS3_VBLANK_STATS");
    const bool trace = ft && *ft;
    frame_pace::on = st && *st && *st != '0';
    if (frame_pace::on) {
        const char* v = getenv("PAIN_VBLANK_MS");
        const double ms = v ? strtod(v, NULL) : 16.667;
        frame_pace::vblank_ns = (uint64_t)((ms >= 4.0 ? ms : 4.0) * 1e6);
    }
    if (trace || frame_pace::on) ppu_register_function(0x001988B0, pain_frame_sema_wait_hook);
    if (trace || frame_pace::on) ppu_register_function(0x0019199C, pain_render_hook);
    if (frame_pace::on) std::fprintf(stderr, "[frame-pace] on, vblank %.3f ms\n", frame_pace::vblank_ns / 1e6);
}

static void present_guest_frame(void)
{
    using clock = std::chrono::steady_clock;
    static int previous_cap;
    static clock::time_point next_present{};
    const int cap = pain_settings::frame_cap();
    if (cap != previous_cap) {
        next_present = {};
        previous_cap = cap;
    }
    if (cap) {
        std::this_thread::sleep_until(next_present);
        next_present = clock::now() + std::chrono::nanoseconds(1'000'000'000 / cap);
    }
    const uint64_t ft0 = PS3_FT_ON() ? ps3_ft_now() : 0;
    const uint64_t pace0 = frame_pace::on ? frame_pace::now_ns() : 0;
    rsx_backend_present();
    if (pace0) frame_pace::present_ns.fetch_add(frame_pace::now_ns() - pace0, std::memory_order_relaxed);
    if (ft0) ps3_ft_span(pain_ft_present, 0, 0, 0, ft0, ps3_ft_now());
    /* This thread increments and guest threads read, so interlocked rather
     * than a volatile ++, which on arm64 is neither atomic nor a fence. */
    InterlockedIncrement(&g_frames_presented);
}

#if defined(__APPLE__)
static std::mutex render_start_mutex;
static std::condition_variable render_start_changed;
static bool render_started;
/* AppKit events are pumped by the main thread itself (run_guest). The frame
 * clock used to do it with a dispatch_sync onto the main queue every pass:
 * a blocking round trip in the loop that drains the RSX FIFO, and AppKit can
 * trap in _DPSNextEvent when its event queue is first touched from inside a
 * main-queue block (seen as a SIGTRAP three seconds into a launch). */
static std::atomic<bool> window_live{false};
static std::atomic<bool> window_closed{false};

static bool preparing_shader_recipes()
{
    const char* recipes = getenv("PS3RECOMP_SHADER_RECIPES");
    return recipes && *recipes;
}
#endif

static DWORD WINAPI frame_clock(LPVOID)
{
    const char* title = getenv("PS3_TITLE");
    if (!title || !*title) title = "ps3recomp";
    ps3_thread_name("rsx");

#if defined(__APPLE__)
    /* thread_qos: the RSX thread, like the guest's main thread and the SPURS
     * lanes (cellSpurs.c), gates every frame. */
    { const char* e = getenv("PS3_THREAD_QOS");
      if (e && *e == '1') pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0); }
#endif
    int rsx_ok = (rsx_backend_init(WINDOW_WIDTH, WINDOW_HEIGHT, title) == 0);
    fprintf(stderr, "[rsx] %s backend init %s\n", RSX_BACKEND_NAME,
            rsx_ok ? "OK -- window open" : "FAILED");
#if defined(__APPLE__)
    {
        std::lock_guard lock(render_start_mutex);
        render_started = true;
    }
    render_start_changed.notify_one();
    window_live.store(rsx_ok != 0, std::memory_order_release);
#endif

    unsigned  last_flip = 0;
    /* The beat clock runs in microseconds so the period can be fractional. */
    const auto tick_us = [] {
        return (ULONGLONG)std::chrono::duration_cast<std::chrono::microseconds>(
            std::chrono::steady_clock::now().time_since_epoch()).count();
    };
    ULONGLONG next_tick = tick_us();
    /* PAIN paces itself on the vblank: it waits two of them per frame, which
     * is 30 FPS on a 60 Hz console. PAIN_VBLANK_MS sets the synthesized
     * period (16.667 is the console's; 8.333 is 120 Hz and 60 FPS). The
     * settings layer always publishes it, from vblank_ms or frame_rate.
     * Fractional milliseconds are honoured. */
    const char* vblank_env = getenv("PAIN_VBLANK_MS");
    double vblank_req = vblank_env ? strtod(vblank_env, NULL) : 16.667;
    if (!(vblank_req >= 4.0)) vblank_req = 4.0;
    if (vblank_req > 33.0) vblank_req = 33.0;
    const ULONGLONG vblank_us = (ULONGLONG)(vblank_req * 1000.0 + 0.5);
    /* How long the drain loop sleeps when the FIFO is empty and nobody kicks
     * it. The guest appends commands by storing `put`, which wakes nothing,
     * so each hand-off of a frame built in pieces can cost this whole wait. */
    const char* fifo_env = getenv("PAIN_FIFO_WAIT_MS");
    const int fifo_req = fifo_env ? atoi(fifo_env) : 4;
    const unsigned fifo_wait_ms = (unsigned)(fifo_req < 0 ? 0 : fifo_req > 16 ? 16 : fifo_req);

    /* The guest vblank is published by a clock of its own, on the same
     * deadlines this loop ticks. Published here, a beat waited for whatever
     * drain or present was in progress -- most of a heavy frame -- and the
     * game, which paces itself on its vblank callbacks, saw them late and in
     * bunches. The flip tick, the drain and presentation stay on this thread
     * in their existing order; delivery stays with the callback pump.
     * PS3_VBLANK_TIMER=0 publishes from this loop again. */
    const char* timer_env = getenv("PS3_VBLANK_TIMER");
    const bool vblank_timer = !(timer_env && *timer_env == '0');

    /* PS3_VBLANK_STATS=1 (diagnostics): did the game count each vblank into a
     * live frame? PAIN's handler (descriptor 0x00BC1DD8 -> 0x00198A50) adds
     * one to the game's vblank counter (the word at TOC 0x00BFD2C8 - 0x1910
     * points to it) and posts the frame semaphore once it passes 1; the frame
     * resets it to 0 when its wait returns. A count of 3 or more after a
     * callback is a vblank the game threw away -- it came after the post and
     * before the frame took it -- and some frame ran a whole vblank long. By
     * cause: delivered in the same pump right behind the post ("in_burst"),
     * delivered more than a vblank late ("late"), or neither: the frame itself
     * was still busy ("frame_late"). Above 8 the game is not pacing on it
     * (loading). The toolkit prints its own [vblank] line beside this one. */
    static volatile LONG pain_cb, pain_wasted, pain_burst, pain_late, pain_idle;   /* interlocked */
    static uint32_t pain_late_us;
    const char* stats_env = getenv("PS3_VBLANK_STATS");
    const bool pain_stats = stats_env && *stats_env && *stats_env != '0';
    if (pain_stats) {
        pain_late_us = (uint32_t)vblank_us;
        cellGcm_set_vblank_observer([](uint32_t opd, uint32_t, uint32_t burst, uint32_t age_us) {
            if (opd != 0x00BC1DD8u || !vm_base) return;
            const uint32_t counter = vm_read32(0x00BFD2C8u - 0x1910u);
            if (!counter) return;
            const uint32_t c = vm_read32(counter);
            InterlockedIncrement(&pain_cb);
            if (c > 8) { InterlockedIncrement(&pain_idle); return; }
            if (c < 3) return;
            InterlockedIncrement(&pain_wasted);
            if (burst) InterlockedIncrement(&pain_burst);
            else if (age_us > pain_late_us) InterlockedIncrement(&pain_late);
        });
    }

    /* With frame_pacing on, on a screen whose refresh the vblank divides
     * evenly, the vblank clock keeps in step with the screen: each deadline is
     * nudged toward the moments the screen actually refreshed, as reported by
     * the frames it showed (rsx_frame_lock.h). Two free-running clocks drift,
     * and the frames then slide across the refresh boundary and back. With
     * nothing shown lately (hidden window, locked screen) or no such screen,
     * the clock runs on its own period exactly as before, from where it is.
     * PAIN_VBLANK_LOCK=0 never locks; =2 also logs the lock every 10 s. */
    const char* lock_env = getenv("PAIN_VBLANK_LOCK");
    const int vblank_lock = lock_env && *lock_env ? atoi(lock_env) : 1;

    if (vblank_timer) {
        std::thread([deadline = next_tick, vblank_us, tick_us, pain_stats, vblank_lock]() mutable {
            ps3_thread_name("vblank");
            const unsigned stats_every = (unsigned)(10000000ull / vblank_us);
            unsigned stats_beats = 0;
            /* The lock as last logged, how long the other state has lasted, and
             * the distance from the screen's grid since the last line. */
            int logged = 0;
            unsigned changed_for = 0, lock_beats = 0, locked_beats = 0;
            double error_sum = 0, error_max = 0, refresh_ms = 0;
            for (;;) {
                const ULONGLONG now = tick_us();
                if ((long long)(now - deadline) < 0) {
                    std::this_thread::sleep_for(std::chrono::microseconds(deadline - now));
                    continue;
                }
                /* One vblank per beat passed, as the loop below counts them. */
                unsigned beats = 0;
                while ((long long)(now - deadline) >= 0 && beats < 240) {
                    cellGcmTickVBlank();
                    int locked = 0;
                    double since_s = 0, refresh_s = 0, error_us = 0;
                    if (vblank_lock && rsx_backend_refresh_phase(&since_s, &refresh_s)) {
                        const double next = rsx_frame_lock_next((double)deadline, (double)vblank_us,
                            (double)tick_us() - since_s * 1e6, refresh_s * 1e6, &locked, &error_us);
                        deadline = (ULONGLONG)llround(next);
                    } else {
                        deadline += vblank_us;
                    }
                    if (locked) {
                        refresh_ms = refresh_s * 1e3;
                        locked_beats++;
                        error_sum += std::fabs(error_us);
                        if (std::fabs(error_us) > error_max) error_max = std::fabs(error_us);
                    }
                    /* Say so when the lock is gained or lost, once it has
                     * lasted half a second (a window dragged across screens,
                     * or covered for a moment, is not worth a line each way). */
                    changed_for = locked != logged ? changed_for + 1 : 0;
                    if (changed_for * vblank_us >= 500000) {
                        logged = locked;
                        changed_for = 0;
                        if (locked)
                            fprintf(stderr, "[vblank] in step with the screen: %.3f ms vblank, %.3f ms refresh\n",
                                    vblank_us / 1e3, refresh_ms);
                        else
                            fprintf(stderr, "[vblank] on its own timer: no frame shown on a matching screen lately\n");
                    }
                    if (vblank_lock >= 2 && ++lock_beats % stats_every == 0) {
                        fprintf(stderr, "[vblank-lock] locked=%u of %u beats, off the screen's grid by avg %.0f us max %.0f us\n",
                                locked_beats, stats_every, locked_beats ? error_sum / locked_beats : 0.0, error_max);
                        locked_beats = 0;
                        error_sum = error_max = 0;
                    }
                    beats++;
                    if (pain_stats && ++stats_beats % stats_every == 0) {
                        const unsigned w = (unsigned)pain_wasted, b = (unsigned)pain_burst,
                                       l = (unsigned)pain_late;
                        fprintf(stderr, "[vblank-pain] callbacks=%u wasted=%u in_burst=%u late=%u "
                                "frame_late=%u not_pacing=%u\n", (unsigned)pain_cb, w, b, l,
                                w - b - l, (unsigned)pain_idle);
                    }
                }
                if (beats >= 240) deadline = now;   /* fell too far behind -- resync */
            }
        }).detach();
    }

    /* A hitch explains itself: when the time between two shown frames is more
     * than two and a half frames (and under two seconds, so not a loading
     * screen), one line says where this thread spent it -- working through the
     * guest's commands (shader or texture work lands there), presenting
     * (waiting for the screen, encoding), or neither, which means the guest
     * itself was late with the frame. At most one line a second.
     * PAIN_HITCH_LOG=0 turns it off. */
    const char* hitch_env = getenv("PAIN_HITCH_LOG");
    const bool hitch_log = !(hitch_env && *hitch_env == '0');
    const auto now_ns = [] {
        return (uint64_t)std::chrono::duration_cast<std::chrono::nanoseconds>(
            std::chrono::steady_clock::now().time_since_epoch()).count();
    };
    const uint64_t hitch_ns = (uint64_t)vblank_us * 1000ull * 5;   /* a frame is two vblanks */
    uint64_t hitch_last_present = 0, hitch_last_line = 0, hitch_drain = 0, hitch_drain_max = 0;
    unsigned hitch_frames = 0;
    const auto drain_fifo = [&] {
        if (!hitch_log) { cellGcm_rsx_process_fifo(); return; }
        const uint64_t t0 = now_ns();
        cellGcm_rsx_process_fifo();
        const uint64_t took = now_ns() - t0;
        hitch_drain += took;
        if (took > hitch_drain_max) hitch_drain_max = took;
    };
    const auto present_frame = [&] {
        if (!hitch_log) { present_guest_frame(); return; }
        const uint64_t t0 = now_ns();
        present_guest_frame();
        const uint64_t t1 = now_ns();
        const uint64_t gap = hitch_last_present ? t1 - hitch_last_present : 0;
        /* The first second of frames after a start or a load is not judged. */
        if (gap > 2000000000ull) hitch_frames = 0;
        else if (++hitch_frames > 30 && gap > hitch_ns && t1 - hitch_last_line > 1000000000ull) {
            hitch_last_line = t1;
            const uint64_t spent = hitch_drain + (t1 - t0);
            fprintf(stderr, "[hitch] %.1f ms between frames (%.1f expected): guest commands %.1f ms (longest step %.1f), "
                    "presenting %.1f ms, the rest %.1f ms waiting for the guest's frame\n",
                    gap / 1e6, vblank_us * 2 / 1e3, hitch_drain / 1e6, hitch_drain_max / 1e6,
                    (t1 - t0) / 1e6, gap > spent ? (gap - spent) / 1e6 : 0.0);
        }
        hitch_last_present = t1;
        hitch_drain = hitch_drain_max = 0;
    };

    for (;;) {
        if (rsx_ok) cellGcm_fifo_kick_wait(fifo_wait_ms);
        else Sleep(4);
        ULONGLONG now = tick_us();

        int fired = 0;
        while ((long long)(now - next_tick) >= 0 && fired < 240) {
            if (!vblank_timer) cellGcmTickVBlank();
            cellGcmTickFlip();
            /* Present a pending flip BEFORE draining any further. The flip
             * fires at a get==put frame boundary on the guest thread, so the
             * batch held right now is exactly the completed frame; presenting
             * after the drain races the guest's next-frame writes and shows a
             * mixed one. */
            if (rsx_ok && cellGcm_take_flip_pending()) {
                present_frame();
                last_flip = cellGcm_flip_request_count();
            }
            /* Drain the FIFO every tick. This is what writes the RSX sync-fence
             * labels the game's per-frame logic blocks on, so it has to keep
             * advancing at 60 Hz even while present() throttles. */
            if (rsx_ok) drain_fifo();
            next_tick += vblank_us;      /* ~60 Hz by default */
            fired++;
        }
        if (fired >= 240) next_tick = now;   /* fell too far behind -- resync */

        /* Drain at the outer cadence too, not only on the 16 ms tick: titles
         * fence every render pass on a label the drain writes, and one wave of
         * those at 16 ms apiece paces the guest into single-figure frame rates.
         * The real RSX writes them in microseconds. */
        if (rsx_ok) {
            if (cellGcm_take_flip_pending()) {
                present_frame();
                last_flip = cellGcm_flip_request_count();
            }
            drain_fifo();

#if defined(__APPLE__)
            if (window_closed.load(std::memory_order_acquire)) {
#else
            if (rsx_backend_pump() != 0) {
#endif
                rsx_ok = 0;              /* window closed */
                /* ...so quit, as the console's Quit Game does, instead of
                 * leaving the game running with no window. */
                ps3_host_quit("window closed");
                continue;
            }
            /* Present on a guest flip. A present on a fixed clock can catch the
             * drain mid-frame and flash a partial one. Before the first flip
             * present freely, so the window is not blank during boot. */
            unsigned fc = cellGcm_flip_request_count();
            if (fc != last_flip) {
                /* This present is that flip's: take its pending mark too, or
                 * the next pass presents the same frame a second time. About
                 * six frames in ten were presented twice, each a second
                 * encode and drawable, and the FPS title counted both. */
                (void)cellGcm_take_flip_pending();
                present_frame();
                last_flip = fc;
            } else if (fc == 0) {
                rsx_backend_present();
            }
        }
    }
    return 0;
}

/* ---------------------------------------------------------------------------
 * VFS root
 * -----------------------------------------------------------------------*/
/* Derive the directory holding PS3_GAME from the EBOOT path
 * <root>/PS3_GAME/USRDIR/EBOOT.elf -> <root>. $PS3_VFS_ROOT overrides. */
static char s_vfs_root[1024];

static void derive_vfs_root(const char* eboot)
{
    const char* env = getenv("PS3_VFS_ROOT");
    if (env && *env) { ppu_vfs_root = env; return; }

    strncpy(s_vfs_root, eboot, sizeof s_vfs_root - 1);
    for (char* p = s_vfs_root; *p; p++) if (*p == '\\') *p = '/';
    /* strip EBOOT.elf, USRDIR and PS3_GAME */
    for (int i = 0; i < 3; i++) { char* s = strrchr(s_vfs_root, '/'); if (s) *s = 0; }
    if (!s_vfs_root[0]) strcpy(s_vfs_root, ".");
    ppu_vfs_root = s_vfs_root;
}

/* ---------------------------------------------------------------------------
 * Guest VM
 * -----------------------------------------------------------------------*/
#ifdef _WIN32
/* Demand-paging for the flat VM: reserve the whole 4 GB guest space, which
 * costs no commit, and commit each 64 KB page on first access. Every 32-bit
 * guest offset is then valid, so a garbage guest pointer reads zero instead of
 * killing the process. Faults outside the arena fall through untouched. */
static LONG WINAPI vm_commit_veh(EXCEPTION_POINTERS* ep)
{
    if (ep->ExceptionRecord->ExceptionCode == EXCEPTION_ACCESS_VIOLATION) {
        ULONG_PTR fault = ep->ExceptionRecord->ExceptionInformation[1];
        uintptr_t base  = (uintptr_t)vm_base;
        if (vm_base && fault >= base && fault < base + VM_SIZE) {
            void* page = (void*)(fault & ~(uintptr_t)0xFFFF);
            if (VirtualAlloc(page, 0x10000, MEM_COMMIT, PAGE_READWRITE))
                return EXCEPTION_CONTINUE_EXECUTION;
        }
    }
    return EXCEPTION_CONTINUE_SEARCH;
}
#endif

static bool alloc_guest_vm(void)
{
#ifdef _WIN32
    AddVectoredExceptionHandler(1, vm_commit_veh);
    vm_base = (uint8_t*)VirtualAlloc(NULL, VM_SIZE, MEM_RESERVE, PAGE_READWRITE);
    ppu_vm_size = 0;              /* the whole space is backed; no OOB guard needed */
#else
    /* No vectored exception handlers off Windows, so the arena is mapped up
     * front and lazily backed by the OS: only pages the title touches cost
     * anything. It spans the whole 32-bit space plus the guard, as on Windows.
     * It used to stop below 0xE0000000, but the raw SPU windows (local store
     * and problem-state registers, runtime/spu/spu_raw.c) live from there up.
     * Every load and store a title made into one was reported as an
     * out-of-bounds access and dropped, so a raw SPU was never loaded or
     * started, and sys_raw_spu_create, which clears the registers through
     * vm_base directly, wrote past the end of the mapping. With the whole
     * space backed, ppu_vm_size 0 also gives the loader's bounds check the
     * one-compare fast path Windows already has.
     *
     * mmap, not calloc: vm_commit() hands vm_base + addr to mprotect, which
     * takes page-aligned addresses only. glibc serves an allocation this big
     * from its own mmap chunk and returns a pointer 16 bytes past the page
     * start, so every commit failed with EINVAL and sys_memory_allocate
     * answered ENOMEM to every call. mmap's base is page-aligned and zeroed. */
    void* p = mmap(NULL, VM_SIZE, PROT_READ | PROT_WRITE,
                   PS3_MAP_PRIVATE_ANON, -1, 0);
    vm_base = (p == MAP_FAILED) ? nullptr : (uint8_t*)p;
    ppu_vm_size = 0;              /* the whole space is backed; no OOB guard needed */
#endif
    return vm_base != nullptr;
}

/* ---------------------------------------------------------------------------
 * Main
 * -----------------------------------------------------------------------*/
static void harness_guest_caller(uint32_t opd, uint64_t a0, uint64_t a1,
                                 uint64_t a2, uint64_t a3, uint64_t a4,
                                 uint64_t a5, uint64_t a6, uint64_t a7)
{
    ppu_guest_call(opd, a0, a1, a2, a3, a4, a5, a6, a7);
    pain_save_art::supply_missing(opd, static_cast<uint32_t>(a0), static_cast<uint32_t>(a2));
}

/* ---------------------------------------------------------------------------
 * Running the guest
 * -----------------------------------------------------------------------*/
#if defined(__APPLE__)
/* AppKit only runs on the process's main thread. The Metal backend creates
 * its window and pumps its events with dispatch_sync onto the main queue
 * when it is called from any other thread, as it is from the frame clock.
 * With the guest on the main thread nothing ever serviced that queue: the
 * frame clock blocked in its first rsx_backend_init, no vblank or flip was
 * ever delivered and the FIFO never drained. A title that waits for a flip
 * hangs there. So the guest runs on a thread of its own, with the same
 * 256 MB host stack every guest thread gets (sys_ppu_thread.c), and the
 * main thread turns the run loop until ppu_run returns. Headless runs never
 * touch the main queue, which is why CI does not see the difference. */
struct guest_run { uint32_t entry, stack_top; int rc; volatile int done; };

static void* guest_thread(void* arg)
{
    if (preparing_shader_recipes()) {
        std::unique_lock lock(render_start_mutex);
        render_start_changed.wait(lock, [] { return render_started; });
    }
    guest_run* g = (guest_run*)arg;
    { const char* e = getenv("PS3_THREAD_QOS");
      if (e && *e == '1') pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0); }
    g->rc = ppu_run(g->entry, g->stack_top);
    __atomic_store_n(&g->done, 1, __ATOMIC_RELEASE);
    CFRunLoopStop(CFRunLoopGetMain());
    return nullptr;
}

static int run_guest(uint32_t entry, uint32_t stack_top)
{
    static guest_run g;
    g.entry = entry; g.stack_top = stack_top; g.rc = 0; g.done = 0;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setstacksize(&attr, (TARGET_OS_IPHONE ? 64u : 256u) * 1024u * 1024u);
    pthread_t th;
    int err = pthread_create(&th, &attr, guest_thread, &g);
    pthread_attr_destroy(&attr);
    if (err != 0) {
        fprintf(stderr, "[boot] could not start the guest thread (%d)\n", err);
        return -1;
    }
#if !TARGET_OS_IPHONE   /* there the app owns the run loop and this is not its main thread */
    /* Short slices: CFRunLoopStop only ends a run that is already going, and
     * each slice ends with this thread pumping the window's events. */
    while (!__atomic_load_n(&g.done, __ATOMIC_ACQUIRE)) {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.008, false);
        if (window_live.load(std::memory_order_acquire) &&
            !window_closed.load(std::memory_order_relaxed) && rsx_backend_pump() != 0)
            window_closed.store(true, std::memory_order_release);
    }
#endif
    pthread_join(th, nullptr);
    return g.rc;
}
#else
static int run_guest(uint32_t entry, uint32_t stack_top) { return ppu_run(entry, stack_top); }
#endif

#if defined(__APPLE__) && TARGET_OS_IPHONE
extern "C" int pain_main(int argc, char** argv)   /* ios/main.m, on a thread of its own */
#else
int main(int argc, char** argv)
#endif
{
    if (argc < 2) {
        printf("usage: %s <PPU ELF>\n", argv[0]);
        return 2;
    }

#ifdef _WIN32
#pragma comment(lib, "winmm.lib")
    /* 1 ms timer resolution. The default granularity is about 15.6 ms, which
     * inflates every shorter wait the title makes and throttles the whole
     * thing. POSIX timers are already fine-grained. */
    timeBeginPeriod(1);
    setvbuf(stdout, NULL, _IONBF, 0);   /* unbuffered: do not lose prints on a kill */
#endif

    if (!pain_settings::load()) return 1;
    if (!install_pose_pin()) return 1;
    printf("=== ps3recomp game runner ===\n");
    { const char* build = getenv("PAIN_BUILD"); if (build && *build) fprintf(stderr, "[build] PAIN %s\n", build); }
    printf("[settings] Sync Rate is in Audio, under Extras or the pause menu.\n");

    if (!alloc_guest_vm()) {
        fprintf(stderr, "ERROR: could not allocate the guest address space\n");
        return 1;
    }

    uint32_t entry = ppu_load_elf(argv[1]);
    if (!entry) {
        fprintf(stderr, "ERROR: could not load %s\n", argv[1]);
        return 1;
    }

    derive_vfs_root(argv[1]);
    printf("[boot] VFS root: %s\n", ppu_vfs_root);

    /* Read the disc's PARAM.SFO so cellGame answers with the real title ID and
     * category (BCES00548, disc) instead of the placeholder. Pain selects its
     * SKU, game-data paths and its "already installed?" gate off these answers;
     * with the placeholder it took a wrong path and spun in the installer. */
    { char sfo_path[1100];
      snprintf(sfo_path, sizeof sfo_path, "%s/PS3_GAME/PARAM.SFO", ppu_vfs_root);
      cellGame_init_from_paramsfo(sfo_path); }

    ppu_recomp_register();   /* lifted function table -> address map */
    pain_save_art::load(ppu_vfs_root);
    install_unlock_trainer();
    install_sim_steps();
    install_frame_trace_hooks();
    pain_settings::install_native_hooks();
    ps3_load_prx_modules();  /* this game's lifted system PRX, if it has any */
    ppu_hle_init();          /* firmware import NID -> HLE handlers */
    ppu_sysprx_register();   /* boot-critical CRT */
    ppu_fs_register();       /* cellFs over the game directory */
    lv2_init_syscalls();     /* the lv2 syscall table */

    /* Install the guest-callback hook, then start the frame clock. It no-ops
     * until the title registers its vblank and flip handlers during init. */
    g_ps3_guest_caller = harness_guest_caller;
    if (!CreateThread(NULL, 4u * 1024 * 1024, frame_clock, NULL, 0, NULL)) {
        fprintf(stderr, "[boot] could not start the renderer thread\n");
        return 1;
    }

    printf("\n[boot] dispatching entry OPD 0x%08X (stack top 0x%08X)\n\n",
           entry, STACK_TOP);

    /* A title that reads its own stack bounds (to find data its parent left
     * below the top, say) gets the stack it really runs on. */
    g_ppu_main_stack_addr = STACK_TOP - STACK_SIZE;
    g_ppu_main_stack_size = STACK_SIZE;

    int rc = run_guest(entry, STACK_TOP);
    printf("\n[boot] ppu_run returned %d (entry function unwound)\n", rc);

    /* A title that called sys_process_exit never reaches this line: that path
     * ends in the host exit(). Getting here means the entry function returned
     * instead, so hand back the status the guest published if it published
     * one. Returning a hardcoded 0 would report success for a run that never
     * got anywhere. */
    return g_sys_process_exit_called ? (int)g_sys_process_exit_code : 0;
}
