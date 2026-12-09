#include "core/hitch_prof.h"
#include "core/log.h"
#include "cpu/x86_context.h"
#include "cpu/x86_ops.h"
#include "kernel/memory.h"
#include "app/app.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <cstdlib>
#include <mutex>
#include <unordered_map>

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#endif

#include "core/input.h"
#include "debug_tools.h"
#include "mc2_career_test.h"
#include "mc2_career_bridge.h"

void Mc2ApplyDebugBootArgs();
bool Mc2CityFirstDrawReady();
namespace dsound {
void LogActiveVoices(const char* tag);
void LogDrivingSnapshot(const char* tag);
}

X86_EXTERN_FUNC(sub_0001D9B0);  // mcGame::ShouldRunPauseUpdateLoopOnly
X86_EXTERN_FUNC(__imp__sub_0026B8E0);  // mcRaceConfig::InitFromCityRace
#ifndef _WIN32
X86_EXTERN_FUNC(__imp__sub_00277EE0);  // mcProgressManager::ReportRaceResult
X86_EXTERN_FUNC(__imp__sub_00278270);  // mcPgCareer::SetupNextCareerEvent
X86_EXTERN_FUNC(__imp__sub_001CD73A);  // mcRaceManager::SetupCareerRace
#endif

namespace {
constexpr uint32_t kMcpxBase = 0xFE800000;
constexpr uint32_t kMcpxSize = 0x00800000;
std::chrono::steady_clock::time_point g_counter_start;
uint32_t g_active_flash_self = 0;

std::atomic<uint64_t> g_main_loop_tick{0};
std::atomic<bool> g_post_race_menu{false};
std::atomic<uint64_t> g_post_race_tick{0};
std::atomic<uint32_t> g_in_report_race_result{0};

uint64_t g_s2_menu_draw_tick = 0;
uint32_t g_s2_menu_draw_vt = 0;
bool g_s2_menu_draw_has_list = false;
uint32_t g_s2_baseline_vts[4] = {};
uint32_t g_s2_baseline_vt_count = 0;

bool g_s2_mgr_baseline_set = false;
uint32_t g_s2_mgr_baseline_holder = 0;
uint32_t g_s2_mgr_baseline_widget = 0;
bool g_s2_mgr_baseline_visible = false;

inline bool ValidGuestRange(uint32_t addr, uint32_t size) {
    if (addr < 0x80000000u || size == 0u) return false;
    const uint32_t end = addr + size;
    if (end < addr || end > mem::PhysicalEnd()) return false;
    return mem::IsCommitted(addr) && mem::IsCommitted(end - 1u);
}

bool HasVisibleListWidget(uint8_t* base, uint32_t screen, uint32_t* out_widget = nullptr) {
    if (!base || !ValidGuestRange(screen, 0x100u)) return false;
    for (uint32_t off : {0xFCu, 0xF8u}) {
        const uint32_t w = X86_MEM32(screen + off);
        if (!ValidGuestRange(w, 0x304u)) continue;
        const uint8_t f = X86_MEM8(w + 0x44u);
        if ((f & 1u) == 0u) continue;
        const uint32_t items = X86_MEM32(w + 0x258u);
        const int32_t cursor = static_cast<int32_t>(X86_MEM32(w + 0x25Cu));
        if (items < 64u && cursor >= 0 && static_cast<uint32_t>(cursor) <= items) {
            if (out_widget) *out_widget = w;
            return true;
        }
    }
    return false;
}

inline uint32_t CallGuestNoArgs(X86Context& ctx, uint8_t* base, void (*fn)(X86Context&, uint8_t*)) {
    const uint32_t eax = ctx.eax, ecx = ctx.ecx, edx = ctx.edx, esp = ctx.esp;
    const uint32_t cf = ctx.cf, zf = ctx.zf, sf = ctx.sf, of = ctx.of, pf = ctx.pf;
    X86_PUSH32(0);
    ctx.ecx = 0;
    fn(ctx, base);
    const uint32_t ret = ctx.eax;
    ctx.eax = eax;
    ctx.ecx = ecx;
    ctx.edx = edx;
    ctx.esp = esp;
    ctx.cf = cf;
    ctx.zf = zf;
    ctx.sf = sf;
    ctx.of = of;
    ctx.pf = pf;
    return ret;
}

uint32_t ApuGlobalSampleCounter() {
    // NV_PAPU_XGSCNT is a 10 MHz free-running counter in the existing
    // xboxrecomp APU model. The guest observes the low 32 bits.
    using namespace std::chrono;
    const auto elapsed = steady_clock::now() - g_counter_start;
    return static_cast<uint32_t>(duration_cast<nanoseconds>(elapsed).count() / 100);
}
}  // namespace

void InitLiveUiState();

void Mc3Init() {
    // Keep F3 diagnostics reproducible when the executable is launched directly.
    // It only chooses the destination; no capture work occurs until F3 is pressed.
#ifdef _WIN32
    _wputenv_s(L"XBE_CAPTURE_DIR", L"gpu_captures");
#endif
    Mc3DebugInit();
    if (Mc3DebugHasArg(L"--mc2-test-state")) {
        int rc = mc2::RunCareerStateMachineTests();
        std::exit(rc);
    }
}

void Mc3Loaded() {
    InitLiveUiState();
    Mc2ApplyDebugBootArgs();
    mc2::CareerBridgeInit();
    if (!mem::Commit(kMcpxBase, kMcpxSize)) {
        LOGE("MC3: could not map MCPX MMIO aperture");
        return;
    }
    g_counter_start = std::chrono::steady_clock::now();
    LOGI("MC3: mapped MCPX aperture; XGSCNT supplied by two instruction hooks");
}

bool Mc3ReadApuCounterEax(X86Context& ctx, uint8_t*) {
    hitch::AddApuRead();
    ctx.eax = ApuGlobalSampleCounter();
    return true;
}

bool Mc3ReadApuCounterEbx(X86Context& ctx, uint8_t*) {
    hitch::AddApuRead();
    ctx.ebx = ApuGlobalSampleCounter();
    return true;
}

#pragma pack(push, 1)
struct Mc3LiveUiState {
    uint32_t magic;          // 0x4D433353 ('MC3S')
    uint32_t version;        // 2
    uint32_t frame_counter;  // increments every frame
    uint32_t state;          // 4 = FMV, 7 = Frontend, 5 = Ingame
    uint32_t movie_ptr;      // != 0 if movie playing
    uint32_t is_fmv;         // 1 if FMV active, 0 otherwise
    uint32_t menu_active;    // 1 if menu widget active
    uint32_t cursor_ready;   // 1 if interactive and ready for selection
    int32_t  cursor_index;   // current selected row index (widget + 0x25C)
    uint32_t widget_state;   // 0 = idle, !=0 = animating/busy (widget + 0x300)
    uint32_t widget_flags;   // widget display flags (widget + 0x44)
    uint32_t active_widget;  // guest address of active widget
    uint32_t manager_ptr;    // guest address of frontend manager
    uint32_t active_menu_vt; // vtable of active menu
    uint32_t pad_buttons;    // current buttons pressed
    uint32_t total_items;    // final valid row index in active menu (widget + 0x258)
    // Host automation input. The controller writes a report and an absolute
    // frame deadline; both the early title/FMV path and XInput see it.
    uint32_t automation_buttons;
    uint32_t automation_a;
    uint32_t automation_b;
    uint32_t automation_rt;
    int32_t automation_lx;
    int32_t automation_ly;
    uint32_t automation_until_frame;
};
#pragma pack(pop)

static Mc3LiveUiState* g_live_ui_state = nullptr;

#ifdef _WIN32
void InitLiveUiState() {
    if (g_live_ui_state) return;
    HANDLE hMap = CreateFileMappingA(INVALID_HANDLE_VALUE, nullptr, PAGE_READWRITE, 0, sizeof(Mc3LiveUiState), "Local\\MC3_GAME_STATE");
    if (!hMap) {
        LOGE("MC3: CreateFileMappingA Local\\MC3_GAME_STATE failed err=%lu", GetLastError());
        return;
    }
    g_live_ui_state = static_cast<Mc3LiveUiState*>(MapViewOfFile(hMap, FILE_MAP_WRITE, 0, 0, sizeof(Mc3LiveUiState)));
    if (!g_live_ui_state) {
        LOGE("MC3: MapViewOfFile failed err=%lu", GetLastError());
        return;
    }
    std::memset(g_live_ui_state, 0, sizeof(Mc3LiveUiState));
    g_live_ui_state->magic = 0x4D433353;
    g_live_ui_state->version = 2;
    LOGE("MC3: Initialized live UI state shared memory Local\\MC3_GAME_STATE at %p", g_live_ui_state);
}

static void UpdateLiveUiState(uint32_t state, uint8_t* base, uint32_t current_pad) {
    InitLiveUiState();

    if (!base) base = mem::Base();
    if (!base) return;

    // Guard against uncommitted memory during early initialization
    if (!mem::IsCommitted(0x557ED0) || !mem::IsCommitted(0x50F148) || !mem::IsCommitted(0x50F19C)) {
        return;
    }

    __try {
        if (state == ~0u) {
            const uint32_t state_obj = X86_MEM32(0x557ED0);
            state = (state_obj >= 0x80000000u && state_obj < mem::PhysicalEnd()) ? X86_MEM32(state_obj + 4) : 0;
        }

        uint32_t movie = X86_MEM32(0x50F19C);
        uint16_t movie_flags = movie
            ? uint16_t(X86_MEM8(movie + 0x20)) | (uint16_t(X86_MEM8(movie + 0x21)) << 8)
            : 0;
        bool is_fmv = (state == 4) || (movie != 0 && (movie_flags & 1u) != 0);

        int32_t cursor = -1;
        uint32_t count = 0;
        uint32_t w_state = ~0u;
        uint32_t w_flags = 0;
        uint32_t active_widget_addr = 0;
        uint32_t active_menu_vt = 0;
        uint32_t dbg_widget[2] = {};
        uint32_t dbg_state[2] = {~0u, ~0u};
        uint32_t dbg_flags[2] = {};
        int32_t dbg_cursor[2] = {-1, -1};
        uint32_t dbg_items[2] = {};
        bool ready = false;
        bool menu_active = false;

        uint32_t manager = X86_MEM32(0x50F148);

        if (manager >= 0x80000000u && manager < mem::PhysicalEnd()) {
            uint32_t holder = X86_MEM32(manager + 12);
            if (holder >= 0x80000000u && holder < mem::PhysicalEnd()) {
                uint32_t active_menu = X86_MEM32(holder + 12);
                if (active_menu >= 0x80000000u && active_menu < mem::PhysicalEnd()) {
                    active_menu_vt = X86_MEM32(active_menu);
                }

                // Both slots can remain visible during frontend transitions. The
                // first visible one is often a three-row auxiliary panel while
                // the main menu lives in the other slot, so retain the visible
                // candidate with the largest valid row range.
                uint32_t widget_slot = 0;
                for (uint32_t off : {0xFCu, 0xF8u}) {
                    uint32_t widget = X86_MEM32(holder + off);
                    dbg_widget[widget_slot] = widget;
                    if (widget >= 0x80000000u && widget < mem::PhysicalEnd()) {
                        uint32_t s = X86_MEM32(widget + 0x300);
                        uint8_t f = X86_MEM8(widget + 0x44);
                        int32_t c = static_cast<int32_t>(X86_MEM32(widget + 0x25C)); // Cursor selected row index
                        uint32_t items = X86_MEM32(widget + 0x258);                  // Final valid row index
                        dbg_state[widget_slot] = s;
                        dbg_flags[widget_slot] = f;
                        dbg_cursor[widget_slot] = c;
                        dbg_items[widget_slot] = items;
                        if ((f & 1) && (!menu_active || items > count)) {
                            menu_active = true;
                            active_widget_addr = widget;
                            w_state = s;
                            w_flags = f;
                            cursor = c;
                            count = items;
                            // Ready when: not FMV, displayed (flags & 1), and transition state is 0 (idle)
                            if (!is_fmv && s == 0) {
                                ready = true;
                            }
                        }
                    }
                    widget_slot++;
                }
            }
        }

        if (g_live_ui_state) {
            g_live_ui_state->frame_counter++;
            g_live_ui_state->state = state;
            g_live_ui_state->pad_buttons = current_pad;
            g_live_ui_state->movie_ptr = movie;
            g_live_ui_state->is_fmv = is_fmv ? 1 : 0;
            g_live_ui_state->menu_active = menu_active ? 1 : 0;
            g_live_ui_state->cursor_ready = ready ? 1 : 0;
            g_live_ui_state->cursor_index = cursor;
            g_live_ui_state->total_items = count;
            g_live_ui_state->widget_state = w_state;
            g_live_ui_state->widget_flags = w_flags;
            g_live_ui_state->active_widget = active_widget_addr;
            g_live_ui_state->active_menu_vt = active_menu_vt;
            g_live_ui_state->manager_ptr = manager;
        }

    static int32_t last_log_cursor = -999;
    static uint32_t last_log_ready = ~0u;
    static uint32_t last_log_fmv = ~0u;
    static uint32_t last_log_state = ~0u;

        if (cursor != last_log_cursor || ready != last_log_ready || (is_fmv ? 1 : 0) != last_log_fmv || state != last_log_state) {
            LOGE("MC3_UI_STATE: state=%u fmv=%u cursor=%d last_row=%u ready=%u w_state=%08X w_flags=%02X menu_vt=%08X "
                 "FC=%08X/%d/%u/%08X/%02X F8=%08X/%d/%u/%08X/%02X",
                 state, is_fmv ? 1 : 0, cursor, count, ready ? 1 : 0, w_state, w_flags, active_menu_vt,
                 dbg_widget[0], dbg_cursor[0], dbg_items[0], dbg_state[0], dbg_flags[0],
                 dbg_widget[1], dbg_cursor[1], dbg_items[1], dbg_state[1], dbg_flags[1]);
            last_log_cursor = cursor;
            last_log_ready = ready;
            last_log_fmv = is_fmv ? 1 : 0;
            last_log_state = state;
        }
    } __except (EXCEPTION_EXECUTE_HANDLER) {
    }
}
#else
void InitLiveUiState() {}
static void UpdateLiveUiState(uint32_t, uint8_t*, uint32_t) {}
#endif

void Mc3Pad(int port, input::Pad& pad) {
    if (port == 0) {
        if (g_live_ui_state && g_live_ui_state->frame_counter <= g_live_ui_state->automation_until_frame) {
            pad.buttons |= uint16_t(g_live_ui_state->automation_buttons);
            pad.analog[0] = std::max<uint8_t>(pad.analog[0], uint8_t(g_live_ui_state->automation_a));
            pad.analog[1] = std::max<uint8_t>(pad.analog[1], uint8_t(g_live_ui_state->automation_b));
            pad.analog[7] = std::max<uint8_t>(pad.analog[7], uint8_t(g_live_ui_state->automation_rt));
            if (g_live_ui_state->automation_lx) pad.lx = int16_t(g_live_ui_state->automation_lx);
            if (g_live_ui_state->automation_ly) pad.ly = int16_t(g_live_ui_state->automation_ly);
        }
        UpdateLiveUiState(~0u, mem::Base(), pad.buttons);
    }
}

// The early state machine reads the game's already-translated controller words
// before this title starts calling the XInput HLE. Feed only A and Start into
// those words at the original state dispatch; later states can still use XInput.
void Mc3MainLoopPadProbe(X86Context& ctx, uint8_t* base) {
    static uint32_t previous = 0;
    static uint32_t last_state = ~0u;
    static uint32_t last_movie = ~0u;
    static uint32_t calls = 0;

    const bool career_movie_started =
        mc2::TryStartDeferredCityMovie(ctx, base, Mc2CityFirstDrawReady());
    uint32_t movie = X86_MEM32(0x50F19C);
    uint16_t movie_flags = movie
        ? uint16_t(X86_MEM8(movie + 0x20)) | (uint16_t(X86_MEM8(movie + 0x21)) << 8)
        : 0;
    // GuestCall preserves the probe's registers, so ctx.eax still contains the
    // previous state on the exact tick SetState(4) starts a deferred movie.
    // Let the next main-loop tick observe state 4 before testing for completion.
    if (!career_movie_started)
        mc2::HandleCareerMovieTick(ctx, base, ctx.eax, movie, movie_flags);
    if (calls++ < 3 || ctx.eax != last_state || movie != last_movie) {
        const bool state_changed = (last_state != ~0u && ctx.eax != last_state);
        LOGE("MC3: state=%u movie=%08X movie_flags=%04X", ctx.eax, movie, unsigned(movie_flags));
        if (state_changed) {
            char tag[32];
            std::snprintf(tag, sizeof(tag), "state %u->%u", last_state, ctx.eax);
            dsound::LogActiveVoices(tag);
        }
        last_state = ctx.eax;
        last_movie = movie;
    }

#ifdef _WIN32
    auto down = [](int key) { return (GetAsyncKeyState(key) & 0x8000) != 0; };
    uint32_t current = 0;
    if (down(VK_SPACE)) current |= 0x800;                // Start
    if (down(VK_RETURN) || down('Z')) current |= 0x40;  // A
#else
    uint32_t current = 0;
    {
        const input::Pad pad = input::Poll(0);
        if (pad.buttons & (1u << 4)) current |= 0x800;  // Start
        if (pad.analog[0] >= 128) current |= 0x40;      // A
    }
#endif
    if (g_live_ui_state && g_live_ui_state->frame_counter <= g_live_ui_state->automation_until_frame) {
        if (g_live_ui_state->automation_buttons & (1u << 4)) current |= 0x800;
        if (g_live_ui_state->automation_a) current |= 0x40;
    }

    // Maintain live UI state in shared memory & logs on every tick
    UpdateLiveUiState(ctx.eax, base, current);
    extern void Mc3EnhancedTrafficTick(X86Context&, uint8_t*);
    Mc3EnhancedTrafficTick(ctx, base);

    // Report UI mode to touch overlays (iOS native racing vs menu/garage/pause/post-race HUD).
    // State 2 remains set while Pause, GPS Map, or Post-Race Results/Menu overlays are open.
    // Combine MC3's native pause gate (gGameState+9, sub_0001D9B0 ShouldRunPauseUpdateLoopOnly,
    // scaled dt 0x4B2D48), active movie playback (0x50F19C), live mcUiScreen::Draw (0x154B20) /
    // mcUiManager (0x50F148) menu widgets, and mcProgressManager::ReportRaceResult (0x277EE0)
    // so winning/finishing a race switches automatically to Menu HUD and returning to driving
    // switches back cleanly.
    {
        static uint32_t zero_dt_ticks = 0;
        static uint32_t drive_ticks = 0;
        static uint32_t s2_drive_ticks = 0;
        static bool was_paused_overlay = false;
        static bool post_race_saw_ui = false;
        static uint32_t post_race_ui_gone_ticks = 0;
        static int last_ui_mode = -1;
        const uint64_t cur_tick = g_main_loop_tick.fetch_add(1, std::memory_order_relaxed) + 1u;
        const bool in_world = (ctx.eax == 2);
        const bool movie_playing = (movie != 0u && (movie_flags & 1u) != 0u);
        bool pause_flag = false;
        bool pause_loop = false;
        bool live_draw_menu = false;
        bool mgr_menu_active = false;
        bool post_race = false;

        if (!in_world) {
            g_post_race_menu.store(false, std::memory_order_release);
            s2_drive_ticks = 0;
            g_s2_menu_draw_tick = 0;
            g_s2_menu_draw_vt = 0;
            g_s2_menu_draw_has_list = false;
            g_s2_baseline_vt_count = 0;
            g_s2_mgr_baseline_set = false;
            g_s2_mgr_baseline_holder = 0;
            g_s2_mgr_baseline_widget = 0;
            g_s2_mgr_baseline_visible = false;
            was_paused_overlay = false;
            post_race_saw_ui = false;
            post_race_ui_gone_ticks = 0;
        }

        if (in_world && base) {
            if (mem::IsCommitted(0x557ED0u)) {
                const uint32_t state_obj = X86_MEM32(0x557ED0u);
                if (ValidGuestRange(state_obj, 16u)) {
                    pause_flag = (X86_MEM8(state_obj + 9u) != 0u);
                }
            }
            pause_loop = (CallGuestNoArgs(ctx, base, sub_0001D9B0) & 0xFFu) != 0u;
        }
        const bool paused_overlay = pause_flag || pause_loop || movie_playing;
        const float sim_dt = (in_world && mem::IsCommitted(0x4B2D48u)) ? X86_MEMF32(0x4B2D48u) : 0.0f;

        if (in_world && base) {
            if (was_paused_overlay && !paused_overlay) {
                if (g_post_race_menu.exchange(false, std::memory_order_acq_rel)) {
                    LOGR("MC3: unpause -> post_race_menu=0");
                }
                post_race_saw_ui = false;
                post_race_ui_gone_ticks = 0;
            }
            was_paused_overlay = paused_overlay;

            post_race = g_post_race_menu.load(std::memory_order_acquire);

            // 1) Live mcUiScreen::Draw (0x00154B20) in state 2.
            const bool draw_recent =
                (g_s2_menu_draw_tick != 0u && cur_tick >= g_s2_menu_draw_tick &&
                 (cur_tick - g_s2_menu_draw_tick) <= 2u);
            if (!paused_overlay && !post_race && sim_dt > 0.0f && s2_drive_ticks < 15u &&
                draw_recent && !g_s2_menu_draw_has_list && g_s2_menu_draw_vt != 0u) {
                bool known = false;
                for (uint32_t i = 0; i < g_s2_baseline_vt_count; ++i) {
                    if (g_s2_baseline_vts[i] == g_s2_menu_draw_vt) {
                        known = true;
                        break;
                    }
                }
                if (!known && g_s2_baseline_vt_count < 4u) {
                    g_s2_baseline_vts[g_s2_baseline_vt_count++] = g_s2_menu_draw_vt;
                }
            }
            bool draw_is_baseline = false;
            if (draw_recent && g_s2_menu_draw_vt != 0u) {
                for (uint32_t i = 0; i < g_s2_baseline_vt_count; ++i) {
                    if (g_s2_baseline_vts[i] == g_s2_menu_draw_vt) {
                        draw_is_baseline = true;
                        break;
                    }
                }
            }
            live_draw_menu = draw_recent && (g_s2_menu_draw_has_list || !draw_is_baseline);

            // 2) Live mcUiManager (0x50F148) visible list widget in state 2 (ignoring stale state-7 baseline).
            if (mem::IsCommitted(0x50F148u)) {
                const uint32_t manager = X86_MEM32(0x50F148u);
                const uint32_t holder = ValidGuestRange(manager, 16u) ? X86_MEM32(manager + 12u) : 0u;
                uint32_t mgr_widget = 0;
                const bool mgr_visible = HasVisibleListWidget(base, holder, &mgr_widget);
                if (!g_s2_mgr_baseline_set && !paused_overlay && !post_race && sim_dt > 0.0f) {
                    g_s2_mgr_baseline_set = true;
                    g_s2_mgr_baseline_holder = holder;
                    g_s2_mgr_baseline_widget = mgr_widget;
                    g_s2_mgr_baseline_visible = mgr_visible;
                }
                if (!mgr_visible) {
                    g_s2_mgr_baseline_visible = false;
                } else {
                    const bool is_stale = g_s2_mgr_baseline_visible &&
                                          holder == g_s2_mgr_baseline_holder &&
                                          mgr_widget == g_s2_mgr_baseline_widget;
                    if (!is_stale) {
                        mgr_menu_active = true;
                    }
                }
            }

            // 3) Reconcile post-race latch if a post-race UI screen appeared and then closed.
            const bool live_ui_menu = live_draw_menu || mgr_menu_active;
            if (post_race) {
                if (live_ui_menu || paused_overlay) {
                    post_race_saw_ui = true;
                    post_race_ui_gone_ticks = 0;
                } else if (post_race_saw_ui && sim_dt > 0.0f) {
                    if (++post_race_ui_gone_ticks >= 20u) {
                        g_post_race_menu.store(false, std::memory_order_release);
                        post_race = false;
                        post_race_saw_ui = false;
                        post_race_ui_gone_ticks = 0;
                        LOGR("MC3: post-race UI closed -> post_race_menu=0");
                    }
                }
            } else {
                post_race_saw_ui = false;
                post_race_ui_gone_ticks = 0;
            }
        }

        const bool menu_overlay = paused_overlay || live_draw_menu || mgr_menu_active || post_race;
        input::UiMode target_mode = input::GetUiMode();
        if (in_world && !menu_overlay && sim_dt > 0.0f) {
            zero_dt_ticks = 0;
            ++s2_drive_ticks;
            target_mode = input::UiMode::Driving;
            ++drive_ticks;
            if (drive_ticks == 300) dsound::LogDrivingSnapshot("drive+5s");
            else if (drive_ticks == 900) dsound::LogDrivingSnapshot("drive+15s");
        } else if (!in_world || menu_overlay || ++zero_dt_ticks >= 4) {
            target_mode = input::UiMode::Menu;
        }
        input::SetUiMode(target_mode);
        const int mode_int = static_cast<int>(target_mode);
        if (mode_int != last_ui_mode) {
            last_ui_mode = mode_int;
            LOGR("MC3: ui_mode -> %s (state=%u pause=%u/%u movie=%u draw=%u(list=%u,vt=%08X) mgr=%u post_race=%u dt=%.4f)",
                 target_mode == input::UiMode::Driving ? "Driving" : "Menu",
                 ctx.eax, unsigned(pause_flag), unsigned(pause_loop), unsigned(movie_playing),
                 unsigned(live_draw_menu), unsigned(g_s2_menu_draw_has_list), g_s2_menu_draw_vt,
                 unsigned(mgr_menu_active), unsigned(post_race), sim_dt);
        }
    }

    // Track changes to the active garage mcCarConfig (0x53F810 + slot*0x108) while in Garage
    // so neon/paint field offsets are recorded cleanly in the diagnostic log.
    if (ctx.eax == 5 && base && mem::IsCommitted(0x53F2FE) && mem::IsCommitted(0x53F810)) {
        static uint16_t last_slot = 0xFFFFu;
        static uint32_t last_cfg[0x108 / 4] = {};
        static uint32_t diff_logs = 0;
        const uint16_t slot = X86_MEM16(0x53F2FE);
        const uint32_t addr = 0x53F810u + uint32_t(slot) * 0x108u;
        if (slot < 32u && mem::IsCommitted(addr) && mem::IsCommitted(addr + 0x104u)) {
            uint32_t cur[0x108 / 4];
            std::memcpy(cur, base + addr, sizeof(cur));
            if (slot != last_slot) {
                last_slot = slot;
                std::memcpy(last_cfg, cur, sizeof(cur));
            } else if (diff_logs < 24u) {
                for (uint32_t i = 0; i < 0x108u / 4u; ++i) {
                    if (cur[i] != last_cfg[i]) {
                        if (diff_logs < 24u) {
                            ++diff_logs;
                            LOGR("MC3: carcfg[%u] +0x%02X: %08X -> %08X",
                                 unsigned(slot), unsigned(i * 4u), last_cfg[i], cur[i]);
                        }
                        last_cfg[i] = cur[i];
                    }
                }
            }
        }
    }

    // These raw pad buffers only bootstrap the pre-game screens. During
    // gameplay the normal pad poll owns both current and previous buttons;
    // rewriting them here can consume Start before the pause handler sees it.
    if (ctx.eax == 5 || ctx.eax == 2) {
        return;
    }

    constexpr uint32_t pads[][2] = {
        {0x4AFDB4, 0x4AFDC0}, {0x4AFDEC, 0x4AFDF8},
        {0x4AFE24, 0x4AFE30}, {0x4AFE5C, 0x4AFE68},
    };
    for (auto [now, old] : pads) {
        X86_MEM32(now) = current;
        X86_MEM32(old) = previous;
    }
    if (current != previous)
        LOGE("MC3: early-state pad current=%04X previous=%04X", current, previous);
    previous = current;
}

void Mc3TitleUpdateProbe(X86Context& ctx, uint8_t* base) {
    static uint32_t calls = 0;
    static uint8_t last_flags = 0xFF;
    const uint32_t self = ctx.ecx;
    const uint8_t flags = X86_MEM8(self + 0x44);
    if (calls++ < 3 || flags != last_flags) {
        const uint32_t game = X86_MEM32(0x50F15C);
        const uint32_t flash = game >= 0x80000000u && game < mem::PhysicalEnd() ? X86_MEM32(game + 0xFAC) : 0;
        const uint32_t root = flash >= 0x80000000u && flash < mem::PhysicalEnd() ? X86_MEM32(flash + 8) : 0;
        const uint32_t flash_flags = flash >= 0x80000000u && flash < mem::PhysicalEnd()
                                         ? uint32_t(X86_MEM8(flash + 12)) | uint32_t(X86_MEM8(flash + 13)) << 8
                                         : 0;
        LOGE("MC3 title: update self=%08X vtable=%08X flags=%02X timers=%g/%g ready=%u game=%08X flash=%08X root=%08X flash_flags=%04X manager=%08X",
             self, X86_MEM32(self), flags, X86_MEMF32(self + 0x1EC), X86_MEMF32(self + 0x1F0),
             uint32_t(X86_MEM8(self + 0x258)), game, flash, root, flash_flags, X86_MEM32(0x50F148));
        last_flags = flags;
    }
}

void Mc3TitleEventProbe(X86Context& ctx, uint8_t* base) {
    const uint32_t event = X86_MEM32(ctx.esp + 8);
    LOGE("MC3 title: event self=%08X event=%08X arg0=%08X arg2=%08X flags=%02X",
         ctx.ecx, event, X86_MEM32(ctx.esp + 4), X86_MEM32(ctx.esp + 12), X86_MEM8(ctx.ecx + 0x44));
}

void Mc3FlashDrawProbe(X86Context& ctx, uint8_t* base) {
    g_active_flash_self = ctx.ecx;
#ifdef _WIN32
    static uint32_t last_self = 0;
    static uint32_t state7_calls = 0;
    const uint32_t self = ctx.ecx;
    const bool valid_self = self >= 0x80000000u && self < mem::PhysicalEnd();
    const uint32_t root = valid_self ? X86_MEM32(self + 8) : 0;
    const uint32_t state_obj = X86_MEM32(0x557ED0);
    const uint32_t state = state_obj >= 0x80000000u && state_obj < mem::PhysicalEnd()
                               ? X86_MEM32(state_obj + 4)
                               : ~0u;
    const bool changed = self != last_self;
    if (changed || (state == 7 && state7_calls++ < 24))
        LOGE("MC3 flash: Draw state=%u self=%08X root=%08X arg=%u flags=%02X/%02X",
             state,
             self, root, X86_MEM32(ctx.esp + 4),
             valid_self ? X86_MEM8(self + 12) : 0,
             valid_self ? X86_MEM8(self + 13) : 0);
    last_self = self;
#else
    (void)base;
#endif
}

void Mc3NotifyReportRaceResult(uint32_t result_code, bool entering) {
    if (entering) {
        g_in_report_race_result.fetch_add(1, std::memory_order_acq_rel);
        // 0 = Win, 1 = Lost: MC3 opens Post-Race Results/Unlocks/Menu while state stays 2.
        // 2 = Cancelled, 3 = Retry: race exited/restarted immediately.
        if (result_code == 0u || result_code == 1u) {
            g_post_race_menu.store(true, std::memory_order_release);
            g_post_race_tick.store(g_main_loop_tick.load(std::memory_order_relaxed), std::memory_order_release);
            LOGR("MC3: ReportRaceResult code=%u -> post_race_menu=1", result_code);
        } else if (g_post_race_menu.exchange(false, std::memory_order_acq_rel)) {
            LOGR("MC3: ReportRaceResult code=%u -> post_race_menu=0", result_code);
        }
    } else {
        g_in_report_race_result.fetch_sub(1, std::memory_order_acq_rel);
    }
}

void Mc3NotifyRaceSessionStarting(const char* source) {
    if (g_in_report_race_result.load(std::memory_order_acquire) != 0u) return;
    if (!g_post_race_menu.load(std::memory_order_acquire)) return;
    const uint64_t now_tick = g_main_loop_tick.load(std::memory_order_relaxed);
    const uint64_t start_tick = g_post_race_tick.load(std::memory_order_acquire);
    if (now_tick >= start_tick && (now_tick - start_tick) >= 90u) {
        if (g_post_race_menu.exchange(false, std::memory_order_acq_rel)) {
            LOGR("MC3: %s -> post_race_menu=0", source ? source : "session");
        }
    }
}

// Track native race/cruise session starts so the post-race menu latch clears
// cleanly if the player selects Continue/Cruise or Restart without leaving state 2.
X86_FUNC(sub_0026B8E0) {
    Mc3NotifyRaceSessionStarting("InitFromCityRace");
    __imp__sub_0026B8E0(ctx, base);
}

#ifndef _WIN32
X86_FUNC(sub_00277EE0) {
    const uint32_t result_code = (base && mem::IsCommitted(ctx.esp + 4u)) ? X86_MEM32(ctx.esp + 4u) : 0xFFFFFFFFu;
    Mc3NotifyReportRaceResult(result_code, true);
    __imp__sub_00277EE0(ctx, base);
    Mc3NotifyReportRaceResult(result_code, false);
}

X86_FUNC(sub_00278270) {
    Mc3NotifyRaceSessionStarting("SetupNextCareerEvent");
    __imp__sub_00278270(ctx, base);
}

X86_FUNC(sub_001CD73A) {
    Mc3NotifyRaceSessionStarting("SetupCareerRace");
    __imp__sub_001CD73A(ctx, base);
}
#endif

void Mc3MenuDrawProbe(X86Context& ctx, uint8_t* base) {
    if (base && mem::IsCommitted(0x557ED0u)) {
        const uint32_t state_obj = X86_MEM32(0x557ED0u);
        const uint32_t state = ValidGuestRange(state_obj, 16u) ? X86_MEM32(state_obj + 4u) : ~0u;
        if (state == 2u) {
            const uint32_t self = ctx.ecx;
            if (ValidGuestRange(self, 0x100u)) {
                const uint8_t flags = X86_MEM8(self + 0x44u);
                if ((flags & 1u) != 0u) {
                    const uint64_t tick = g_main_loop_tick.load(std::memory_order_relaxed);
                    const bool has_list = HasVisibleListWidget(base, self);
                    const uint32_t vt = X86_MEM32(self);
                    if (g_s2_menu_draw_tick != tick) {
                        g_s2_menu_draw_tick = tick;
                        g_s2_menu_draw_vt = vt;
                        g_s2_menu_draw_has_list = has_list;
                    } else if (has_list && !g_s2_menu_draw_has_list) {
                        g_s2_menu_draw_vt = vt;
                        g_s2_menu_draw_has_list = true;
                    }
                }
            }
        }
    }
#ifdef _WIN32
    static uint32_t calls = 0;
    static uint32_t last_self = 0;
    const uint32_t state_obj = X86_MEM32(0x557ED0);
    const uint32_t state = state_obj >= 0x80000000u && state_obj < mem::PhysicalEnd()
                               ? X86_MEM32(state_obj + 4)
                               : ~0u;
    if (ctx.ecx != last_self || calls++ < 24)
        LOGE("MC3 frontend: menu Draw state=%u self=%08X vtable=%08X",
             state, ctx.ecx, X86_MEM32(ctx.ecx));
    last_self = ctx.ecx;
#endif
}

void Mc3FlashNodeDrawProbe(X86Context& ctx, uint8_t* base) {
#ifdef _WIN32
    static uint32_t shown = 0;
    static uint32_t last_flash = 0;
    const uint32_t state_obj = X86_MEM32(0x557ED0);
    const uint32_t state = state_obj >= 0x80000000u && state_obj < mem::PhysicalEnd()
                               ? X86_MEM32(state_obj + 4)
                               : ~0u;
    const uint32_t game = X86_MEM32(0x50F15C);
    const uint32_t frontend_flash = game >= 0x80000000u && game < mem::PhysicalEnd()
                                        ? X86_MEM32(game + 0xFAC)
                                        : 0;
    if (g_active_flash_self != last_flash) {
        shown = 0;
        last_flash = g_active_flash_self;
    }
    if (state != 7 || g_active_flash_self != frontend_flash || shown++ >= 160) return;
    const uint32_t node = ctx.esi;
    const uint32_t drawable = ctx.ecx;
    const uint32_t vtable = ctx.edx;
    const uint32_t target = vtable >= 0x10000u && vtable < 0x80000000u
                                ? X86_MEM32(vtable + 4)
                                : 0;
    LOGE("MC3 flash node: node=%08X flags=%02X kind=%02X drawable=%08X vtable=%08X target=%08X arg0=%08X arg1=%08X",
         node,
         node >= 0x80000000u && node < mem::PhysicalEnd() ? X86_MEM8(node + 0x6C) : 0,
         node >= 0x80000000u && node < mem::PhysicalEnd() ? X86_MEM8(node + 0x43) : 0,
         drawable, vtable, target, X86_MEM32(ctx.esp + 4), X86_MEM32(ctx.esp + 8));
#else
    (void)ctx;
    (void)base;
#endif
}

void Mc3MenuVirtualDrawProbe(X86Context& ctx, uint8_t* base) {
    static uint32_t shown = 0;
    if (shown++ >= 32) return;
    const uint32_t self = ctx.ecx;
    const uint32_t vtable = ctx.edx;
    const uint32_t target = vtable >= 0x10000u && vtable < 0x80000000u
                                ? X86_MEM32(vtable + 0x20)
                                : 0;
    LOGE("MC3 frontend virtual: self=%08X flags=%08X vtable=%08X target=%08X",
         self,
         self >= 0x80000000u && self < mem::PhysicalEnd() ? X86_MEM32(self + 0x44) : 0,
         vtable, target);
}

// The game heap (the 0x124 byte object at 0x4C9BE0 on this build) is a fixed number of megabytes: 0x12440 pushes 0x2F
// (47) as the second argument here, and 0x2698C0 -> 0x367310 rounds MB << 20 to pages and takes it with XPhysicalAlloc
// (0x18EC6) before handing it to the heap (0x1B3DF0). Nothing asks the kernel how much memory there is, so a 128 MB
// guest (--mc3-guest-memory=128) only reaches the game when this grows by what the retail 64 MB lacks.
X86_EXTERN_FUNC(__imp__sub_002698C0);
X86_FUNC(sub_002698C0) {
    const uint32_t extra = (mem::PhysicalSize() - mem::kPhysicalSize) >> 20;
    if (extra) {
        const uint32_t mb = X86_MEM32(ctx.esp + 8);
        X86_MEM32(ctx.esp + 8) = mb + extra;
        LOGR("MC3MEMORY guest %u MB: game heap %u -> %u MB", mem::PhysicalSize() >> 20, mb, mb + extra);
    }
    __imp__sub_002698C0(ctx, base);
}

// The Xbox Bink timer waits against an audio/timing callback whose reconstructed
// clock advances far too slowly on this host, so BinkWait is answered here from
// the host clock instead: a movie frame is due once its period (FrameRateDiv /
// FrameRate, BINK +0x18 / +0x14) has passed since the previous one was due. The
// schedule accumulates, so a 29.97 movie keeps 29.97 at any presentation rate;
// it resynchronises after a stall. Without this (the earlier "never wait") a
// movie advanced one frame per presented frame and ran fast above 30 fps.
X86_FUNC(sub_003ACDF0) {
    using clock = std::chrono::steady_clock;
    struct Movie { uint32_t frame = ~0u; clock::time_point due; };
    static std::mutex lock;
    static std::unordered_map<uint32_t, Movie> movies;
    const uint32_t bink = X86_MEM32(ctx.esp + 4);
    uint32_t wait = 0;
    if (bink) {
        const uint32_t rate = X86_MEM32(bink + 0x14), div = X86_MEM32(bink + 0x18);
        if (rate && div && rate / div < 240) {
            const auto period = std::chrono::duration_cast<clock::duration>(
                std::chrono::duration<double>(double(div) / double(rate)));
            const uint32_t frame = X86_MEM32(bink + 0x0C);
            const auto now = clock::now();
            std::lock_guard<std::mutex> g(lock);
            Movie& m = movies[bink];
            if (m.frame != frame) {
                // On the first frame of a movie (m.frame == ~0u), decode immediately rather than
                // waiting one period, which otherwise drew uninitialized YUY2 texture memory.
                if (m.frame == ~0u) {
                    m.due = now;
                } else {
                    m.due = (now - m.due > std::chrono::milliseconds(250)) ? now + period : m.due + period;
                }
                m.frame = frame;
            }
            wait = now < m.due ? 1u : 0u;
        }
    }
    ctx.eax = wait;
    ctx.esp += 8;  // return address and BINK handle
}

// -----------------------------------------------------------------------------
// Delta time, so the frame rate can be unlocked (settings.toml fps_cap = 0 or any
// value) without changing the game's speed.
//
// The Xbox build runs FIXED STEP: every preset is mode 0 with rate 60 and one
// sample, so mcGame::ApplyFrameRateConfig calls datTimeManager::FixedFrame(60, 1)
// (0x20BB00) and every update advances exactly 1/60 whatever the time it took -
// the game was made for 60 updates a second (front end included). At fps_cap 30
// it ran at half speed, unlocked it ran faster. Mc3DtVariableStep turns the
// fixed mode off right after (what RealTime(0), 0x20BAB0, does), so the timer
// measures real time; Mc3DtNoRounding keeps that measurement unrounded.
//
// What the game advanced by a constant per update is then scaled to the time the
// update really took, against the 60 Hz tick it was tuned for: c -> c * dt * 60.
// dt is the scaled game dt (0x4B2D48: the simulation's, 0 while paused), the raw
// measured dt (0x4B2D70, real time), or for the loading-screen thread the real
// time since the same site last ran.
// -----------------------------------------------------------------------------
namespace {
constexpr float kMaxDt = 0.1f;  // the game's own upper bound (0x4B2D5C)
constexpr float kTick = 60.0f;  // the update rate the game was tuned for

float Clamp(float dt) { return dt > 0.0f ? (dt < kMaxDt ? dt : kMaxDt) : 0.0f; }
float GameDt(uint8_t* base) { return Clamp(X86_MEMF32(0x4B2D48)); }
float RawDt(uint8_t* base) { return Clamp(X86_MEMF32(0x4B2D70)); }

// real seconds since this site last asked; one tick on the first call
float SiteDt(int site) {
    using clock = std::chrono::steady_clock;
    static std::mutex lock;
    static clock::time_point last[8];
    static bool seen[8];
    std::lock_guard<std::mutex> g(lock);
    const auto now = clock::now();
    float dt = 1.0f / kTick;
    if (seen[site]) dt = Clamp(std::chrono::duration<float>(now - last[site]).count());
    last[site] = now;
    seen[site] = true;
    return dt;
}

uint32_t Bits(float f) {
    uint32_t u;
    std::memcpy(&u, &f, 4);
    return u;
}
void Push(X86Context& ctx, uint8_t* base, uint32_t value) {
    ctx.esp -= 4;
    X86_MEM32(ctx.esp) = value;
}
void LoadScalar(X86Xmm& x, float f) {  // movss xmm, m32 clears the upper lanes
    x.f[0] = f;
    x.u[1] = x.u[2] = x.u[3] = 0;
}
constexpr float kFlashA = 0.0333333f;  // 0x3D08882F
constexpr float kC033 = 0.033f;        // 0x3D072B02
constexpr float kC1_30 = 1.0f / 30.0f;
float g_flash_c = kC033;  // one value for both calls of the same update

// once every 5 s, from the sky hook (every frame): frames per second and game
// seconds (0x53475C) per real second - 1.000 is normal speed
void SpeedLog(uint8_t* base) {
    using clock = std::chrono::steady_clock;
    static clock::time_point t0 = clock::now();
    static float g0 = X86_MEMF32(0x53475C);
    static uint32_t frames = 0;
    ++frames;
    const auto now = clock::now();
    const float real = std::chrono::duration<float>(now - t0).count();
    if (real >= 5.0f) {
        const float game = X86_MEMF32(0x53475C) - g0;
        LOGE("MC3 dt: %.1f fps, game %.3f s per real s, dt %.4f", frames / real, game / real, X86_MEMF32(0x4B2D48));
        t0 = now;
        g0 = X86_MEMF32(0x53475C);
        frames = 0;
    }
}
}  // namespace

// 0x208D0, right after ApplyFrameRateConfig's FixedFrame call: variable step.
void Mc3DtVariableStep(X86Context&, uint8_t* base) {
    X86_MEM32(0x534770) = 0;   // fixed mode off
    X86_MEMF32(0x4B2D58) = 0;  // and no fixed step, as RealTime(0) leaves it
}

// 0x20893 ApplyFrameRateConfig: `mov byte [0x534776], bl` turns on the timer's
// rounding of the measured dt UP to 1/60, 1/30, 0.05 or 1/15. Skipped: above 60
// fps every update would count as 1/60.
bool Mc3DtNoRounding(X86Context&, uint8_t*) { return true; }

// mcFlash::Update with a constant dt in the loading screens (0x1AD27, 0x1BA4E,
// 0x1B7B7/0x1B7C7 twice in one update, 0xC7A33). Their thread presents its own
// frames, so the time between its calls follows the frame rate.
bool Mc3DtFlashA(X86Context& ctx, uint8_t* base) { Push(ctx, base, Bits(kFlashA * SiteDt(0) * kTick)); return true; }
bool Mc3DtFlashB(X86Context& ctx, uint8_t* base) { Push(ctx, base, Bits(kFlashA * SiteDt(1) * kTick)); return true; }
bool Mc3DtFlashC1(X86Context& ctx, uint8_t* base) {
    g_flash_c = kC033 * SiteDt(2) * kTick;
    Push(ctx, base, Bits(g_flash_c));
    return true;
}
bool Mc3DtFlashC2(X86Context& ctx, uint8_t* base) { Push(ctx, base, Bits(g_flash_c)); return true; }
bool Mc3DtFlashD(X86Context& ctx, uint8_t* base) { Push(ctx, base, Bits(kC033 * SiteDt(3) * kTick)); return true; }

// 0x9B279: the sky update took 1/60 every update - exactly the game dt now.
bool Mc3DtSky(X86Context& ctx, uint8_t* base) {
    SpeedLog(base);
    Push(ctx, base, Bits(GameDt(base)));
    return true;
}
// 0x2CDACA / 0x2CDAE6: the replay director camera took and accumulated 1/30 per
// update; real time, since it also runs while the replay is paused.
bool Mc3DtReplayArg(X86Context& ctx, uint8_t* base) { Push(ctx, base, Bits(kC1_30 * RawDt(base) * kTick)); return true; }
bool Mc3DtReplayTimer(X86Context& ctx, uint8_t* base) { ctx.xmm[0].f[0] += kC1_30 * RawDt(base) * kTick; return true; }
// 0x2C2686: the camera update at 0x2C1BD0 took 1/30 per update.
bool Mc3DtCamera(X86Context& ctx, uint8_t* base) { Push(ctx, base, Bits(kC1_30 * GameDt(base) * kTick)); return true; }

// 0x125CB0, 0x125EBF mcCarGyro::Update: tune * input * 1/30 as an angular
// impulse every update. 0x29FBA6: a force turned into an impulse with 1/30 (the
// ApplyForceScaled path of the wheels). Both per update, so scaled.
bool Mc3DtGyro(X86Context& ctx, uint8_t* base) { ctx.xmm[0].f[0] *= kC1_30 * GameDt(base) * kTick; return true; }
bool Mc3DtImpulse(X86Context& ctx, uint8_t* base) { LoadScalar(ctx.xmm[0], kC1_30 * GameDt(base) * kTick); return true; }
// 0x1F55D mcGame::Draw: a fade timed as updates since start * 1/30.
bool Mc3DtFade(X86Context& ctx, uint8_t* base) { ctx.xmm[0].f[0] *= kC1_30 * GameDt(base) * kTick; return true; }
// 0x1D21F: the music timer took 0.033 off per update.
bool Mc3DtMusic(X86Context& ctx, uint8_t* base) { ctx.xmm[0].f[0] -= kC033 * RawDt(base) * kTick; return true; }
// 0x15A799: the front end camera transition added 0.033 per update.
bool Mc3DtFrontEndCamera(X86Context& ctx, uint8_t* base) { ctx.xmm[1].f[0] += kC033 * RawDt(base) * kTick; return true; }
// 0x22B18D: creature animations (pedestrians) advance `rate` animation frames
// per update.
bool Mc3DtCreatureAnim(X86Context& ctx, uint8_t* base) {
    ctx.xmm[0].f[0] += X86_MEMF32(ctx.esi + 0x10) * GameDt(base) * kTick;
    return true;
}
// 0x15AE77/0x15AE87, 0x15AED4/0x15AEE4: the movie subtitles are updated with dt
// forced to 1/29.97 per update (and 29.97 as its inverse).
bool Mc3DtSubtitleDt(X86Context& ctx, uint8_t* base) {
    LoadScalar(ctx.xmm[0], RawDt(base) * kTick / 29.97f);
    return true;
}
bool Mc3DtSubtitleRate(X86Context& ctx, uint8_t* base) {
    const float dt = RawDt(base) * kTick / 29.97f;
    LoadScalar(ctx.xmm[0], dt > 0.0f ? 1.0f / dt : 29.97f);
    return true;
}
