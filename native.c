/* Native platform glue for the Tangent tracker.
 *
 * Implements the tray icon, global hotkeys, screen-lock detection and the
 * shutdown/logoff hooks for Linux (X11 + systemd-logind) and Windows
 * (Win32).  All state-changing policy lives in Goose; this file only
 * translates platform events into the small event-code queue below.
 */

#include "goose.h"

#include <errno.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>

#ifdef _WIN32
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0600
#endif
#ifndef _CRT_SECURE_NO_WARNINGS
#define _CRT_SECURE_NO_WARNINGS
#endif
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <wtsapi32.h>
#include <shellapi.h>
#include <process.h>
#include <direct.h>
#include <wchar.h>
#ifndef MOD_NOREPEAT
#define MOD_NOREPEAT 0x4000
#endif
#else
#include <unistd.h>
#include <fcntl.h>
#include <sys/wait.h>
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <X11/Xatom.h>
#include <X11/keysym.h>
#endif

/* ABI shape of a Goose const u8[:] parameter. */
typedef struct {
    const uint8_t *data;
    int64_t len;
} it_bytes;

/* Event codes shared with platform.goose / tangent.goose. */
enum {
    IT_EV_NONE = 0,
    IT_EV_DISTRACTION = 1,
    IT_EV_INTERRUPTION = 2,
    IT_EV_PAUSE = 3,
    IT_EV_RESUME = 4,
    IT_EV_TRAY = 5,
    IT_EV_LOCK = 6,
    IT_EV_UNLOCK = 7,
    IT_EV_SHUTDOWN = 8,
    IT_EV_LOGOFF = 9,
    IT_EV_QUIT = 10,
    IT_EV_SHOW_HTML = 11
};

/* Capability bits returned by it_platform_init. */
enum {
    IT_CAP_TRAY = 1,
    IT_CAP_HOTKEYS = 2,
    IT_CAP_LOCK = 4
};

/* Tray icon states shared with platform.goose. */
enum {
    IT_TRAY_WORKING = 0,
    IT_TRAY_INTERRUPTED = 1,
    IT_TRAY_PAUSED = 2,
    IT_TRAY_IDLE = 3,
    IT_TRAY_DISTRACTION = 4
};

/* Palette shared with summary.goose. Every background takes a white glyph
   (all are >= 5:1 contrast with #ffffff). */
#define IT_COLOR_WORKING_HEX "#2e7d32"
#define IT_COLOR_INTERRUPTED_HEX "#c2410c"
#define IT_COLOR_PAUSED_HEX "#1565c0"
#define IT_COLOR_IDLE_HEX "#546e7a"
#define IT_COLOR_DISTRACTION_HEX "#8e24aa"

#define IT_FLASH_MS 3000
static int g_tray_state = IT_TRAY_WORKING;
static int64_t g_flash_until_ms = 0;

#define IT_EVENT_QUEUE 64
static int g_events[IT_EVENT_QUEUE];
static int g_ev_head = 0;
static int g_ev_tail = 0;

static int g_headless = 0;
static char g_data_path[4096];
static int g_termination_logged = 0;

static void push_event(int ev) {
    int next = (g_ev_tail + 1) % IT_EVENT_QUEUE;
    if (next == g_ev_head) return; /* queue full: drop the newest */
    g_events[g_ev_tail] = ev;
    g_ev_tail = next;
}

static int pop_event(void) {
    if (g_ev_head == g_ev_tail) return IT_EV_NONE;
    int ev = g_events[g_ev_head];
    g_ev_head = (g_ev_head + 1) % IT_EVENT_QUEUE;
    return ev;
}

static void clear_events(void) {
    g_ev_head = 0;
    g_ev_tail = 0;
}

static int64_t monotonic_ms(void) {
#ifdef _WIN32
    return (int64_t)GetTickCount64();
#else
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) == 0) {
        return (int64_t)ts.tv_sec * 1000 + (int64_t)(ts.tv_nsec / 1000000);
    }
    return (int64_t)time(NULL) * 1000;
#endif
}

static bool tray_flash_active(void) {
    return g_flash_until_ms > 0 && monotonic_ms() < g_flash_until_ms;
}

static int tray_display_state(void) {
    return tray_flash_active() ? IT_TRAY_DISTRACTION : g_tray_state;
}

/* Shapes shared by the X11 and Windows tray renderers. */
enum {
    IT_SHAPE_DASH = 0,
    IT_SHAPE_PLAY = 1,
    IT_SHAPE_BARS = 2,
    IT_SHAPE_STOP = 3,
    IT_SHAPE_DIAMOND = 4
};

static int tray_shape_for_state(int state) {
    if (state == IT_TRAY_WORKING) return IT_SHAPE_PLAY;
    if (state == IT_TRAY_INTERRUPTED) return IT_SHAPE_STOP;
    if (state == IT_TRAY_PAUSED) return IT_SHAPE_BARS;
    if (state == IT_TRAY_DISTRACTION) return IT_SHAPE_DIAMOND;
    return IT_SHAPE_DASH;
}

/* Whether the glyph covers pixel (x, y) in a w x h icon. Both renderers use
   this exact test so Linux and Windows shapes match pixel for pixel at the
   same size; the glyph is laid out in a centered square of side min(w, h). */
static bool tray_shape_pixel(int shape, int x, int y, int w, int h) {
    int s = w < h ? w : h;
    if (s < 4) s = 4;
    int pad = s / 7;
    if (pad < 2) pad = 2;
    int glyph_h = s - 2 * pad;
    if (glyph_h < 4) glyph_h = 4;
    int gy0 = (h - glyph_h) / 2;
    int gy1 = gy0 + glyph_h - 1;
    int cx = w / 2;

    if (shape == IT_SHAPE_PLAY) {
        if (y < gy0 || y > gy1) return false;
        int ed = y - gy0;
        if (gy1 - y < ed) ed = gy1 - y;
        int max_ed = (glyph_h - 1) / 2;
        if (max_ed < 1) max_ed = 1;
        int width_px = s * 64 / 100 + 1;
        if (width_px < 3) width_px = 3;
        if ((w - width_px) & 1) width_px -= 1;
        int left = (w - width_px) / 2;
        int span = (width_px - 1) * ed / max_ed;
        return x >= left && x <= left + span;
    }
    if (shape == IT_SHAPE_STOP) {
        int side = glyph_h;
        if (side < 4) side = 4;
        int x0 = (w - side) / 2;
        int y0 = gy0;
        return x >= x0 && x < x0 + side && y >= y0 && y < y0 + side;
    }
    if (shape == IT_SHAPE_BARS) {
        int bar_w = s * 23 / 100;
        if (bar_w < 2) bar_w = 2;
        int gap = bar_w;
        if ((w - (2 * bar_w + gap)) & 1) {
            if (gap > 2) gap -= 1;
            else gap += 1;
        }
        int total = bar_w * 2 + gap;
        int x0 = (w - total) / 2;
        if (y < gy0 || y > gy1) return false;
        if (x >= x0 && x < x0 + bar_w) return true;
        if (x >= x0 + bar_w + gap && x < x0 + 2 * bar_w + gap) return true;
        return false;
    }
    if (shape == IT_SHAPE_DIAMOND) {
        if (y < gy0 || y > gy1) return false;
        int ed = y - gy0;
        if (gy1 - y < ed) ed = gy1 - y;
        int adx = x > cx ? x - cx : cx - x;
        return adx <= ed;
    }
    /* idle dash */
    int dw = s * 52 / 100;
    if (dw < 3) dw = 3;
    int dh = (s * 18 + 50) / 100;
    if (dh < 2) dh = 2;
    int x0 = (w - dw) / 2;
    int y0 = (h - dh) / 2;
    return x >= x0 && x < x0 + dw && y >= y0 && y < y0 + dh;
}

/* --- data file helpers ------------------------------------------------- */

static void make_one_dir(const char *p) {
    if (!p || !*p) return;
#ifdef _WIN32
    wchar_t w[4096];
    if (MultiByteToWideChar(CP_UTF8, 0, p, -1, w, 4096) > 0) {
        CreateDirectoryW(w, NULL);
    }
#else
    (void)mkdir(p, 0700);
#endif
}

bool it_platform_ensure_parent_dir(it_bytes path) {
    char buf[4096];
    if (path.len <= 0 || path.len >= (int)sizeof(buf)) return false;
    memcpy(buf, path.data, (size_t)path.len);
    buf[path.len] = 0;
    int last = -1;
    for (int i = 0; i < (int)path.len; i++) {
        if (buf[i] == '/' || buf[i] == '\\') last = i;
    }
    if (last <= 0) return true;
    buf[last] = 0;
    for (int i = 1; buf[i]; i++) {
        if (buf[i] == '/' || buf[i] == '\\') {
            char saved = buf[i];
            buf[i] = 0;
            make_one_dir(buf);
            buf[i] = saved;
        }
    }
    make_one_dir(buf);
    return true;
}

#ifdef _WIN32
/* Append one JSON line from native code (system shutdown/logoff/signal). */
static void append_native_event(const char *event, const char *source) {
    if (!g_data_path[0]) return;
    char line[256];
    int n = snprintf(line, sizeof(line),
                     "{\"ts\":%lld,\"event\":\"%s\",\"source\":\"%s\"}\n",
                     (long long)time(NULL), event, source);
    if (n <= 0) return;
    if (n >= (int)sizeof(line)) n = (int)sizeof(line) - 1;
#ifdef _WIN32
    wchar_t wpath[4096];
    if (MultiByteToWideChar(CP_UTF8, 0, g_data_path, -1, wpath, 4096) <= 0) return;
    FILE *f = _wfopen(wpath, L"ab");
#else
    FILE *f = fopen(g_data_path, "ab");
#endif
    if (!f) return;
    (void)fwrite(line, 1, (size_t)n, f);
    fflush(f);
    fclose(f);
}

#else
static char *append_i64(char *p, long long v) {
    char tmp[32];
    int n = 0;
    if (v == 0) tmp[n++] = '0';
    while (v > 0) {
        tmp[n++] = (char)('0' + (int)(v % 10));
        v /= 10;
    }
    while (n > 0) *p++ = tmp[--n];
    return p;
}

static void signal_append_event(const char *event) {
    if (!g_data_path[0]) return;
    int fd = open(g_data_path, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) return;
    char line[256];
    char *p = line;
    const char *a = "{\"ts\":";
    while (*a) *p++ = *a++;
    p = append_i64(p, (long long)time(NULL));
    a = ",\"event\":\"";
    while (*a) *p++ = *a++;
    a = event;
    while (*a) *p++ = *a++;
    a = "\",\"source\":\"signal\"}\n";
    while (*a) *p++ = *a++;
    ssize_t ignored = write(fd, line, (size_t)(p - line));
    (void)ignored;
    close(fd);
}

static void posix_signal_handler(int sig) {
    signal_append_event(sig == SIGHUP ? "logoff" : "shutdown");
    _exit(128 + sig);
}
#endif

/* --- local time helpers (always available) ------------------------------ */

static int local_tm(int64_t ts, struct tm *out) {
    time_t t = (time_t)ts;
#ifdef _WIN32
    return localtime_s(out, &t) == 0;
#else
    return localtime_r(&t, out) != NULL;
#endif
}

bool it_platform_local_date(int64_t ts, gs_rref out) {
    struct tm tm;
    if (!local_tm(ts, &tm)) return false;
    char buf[32];
    int n = snprintf(buf, sizeof(buf), "%04d-%02d-%02d",
                     tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday);
    if (n <= 0) return false;
    gs_bld_append(out, buf, n);
    return true;
}

bool it_platform_local_time(int64_t ts, gs_rref out) {
    struct tm tm;
    if (!local_tm(ts, &tm)) return false;
    char buf[32];
    int n = snprintf(buf, sizeof(buf), "%02d:%02d:%02d",
                     tm.tm_hour, tm.tm_min, tm.tm_sec);
    if (n <= 0) return false;
    gs_bld_append(out, buf, n);
    return true;
}

int64_t it_platform_local_day_start(int64_t ts) {
    struct tm tm;
    if (!local_tm(ts, &tm)) return ts;
    tm.tm_hour = 0;
    tm.tm_min = 0;
    tm.tm_sec = 0;
    tm.tm_isdst = -1;
    time_t t = mktime(&tm);
    if (t == (time_t)-1) return ts;
    return (int64_t)t;
}

bool it_platform_default_data_path(gs_rref out) {
    char buf[4096];
#ifdef _WIN32
    const char *local = getenv("LOCALAPPDATA");
    const char *profile = getenv("USERPROFILE");
    if (local && *local) {
        snprintf(buf, sizeof(buf), "%s\\tangent\\events.jsonl", local);
    } else if (profile && *profile) {
        snprintf(buf, sizeof(buf), "%s\\AppData\\Local\\tangent\\events.jsonl", profile);
    } else {
        return false;
    }
#else
    const char *xdg = getenv("XDG_DATA_HOME");
    const char *home = getenv("HOME");
    if (xdg && *xdg) {
        snprintf(buf, sizeof(buf), "%s/tangent/events.jsonl", xdg);
    } else if (home && *home) {
        snprintf(buf, sizeof(buf), "%s/.local/share/tangent/events.jsonl", home);
    } else {
        return false;
    }
#endif
    gs_bld_append(out, buf, (int64_t)strlen(buf));
    return true;
}

int64_t it_platform_process_id(void) {
#ifdef _WIN32
    return (int64_t)_getpid();
#else
    return (int64_t)getpid();
#endif
}

bool it_platform_process_alive(int64_t pid) {
    if (pid <= 0) return false;
#ifdef _WIN32
    HANDLE h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, (DWORD)pid);
    if (!h) {
        return GetLastError() == ERROR_ACCESS_DENIED;
    }
    DWORD code = 0;
    bool alive = GetExitCodeProcess(h, &code) && code == STILL_ACTIVE;
    CloseHandle(h);
    return alive;
#else
    if (kill((pid_t)pid, 0) == 0) return true;
    return errno == EPERM;
#endif
}

bool it_platform_platform_name(gs_rref out) {
#ifdef _WIN32
    gs_bld_append(out, "windows", 7);
#else
    gs_bld_append(out, "linux", 5);
#endif
    return true;
}

/* --- Linux implementation ----------------------------------------------- */

#ifndef _WIN32

static Display *g_dpy = NULL;
static Window g_tray_window = 0;
static GC g_tray_gc = NULL;
static Atom g_tray_sel_atom = 0;
static Window g_tray_manager = 0;
static bool g_tray_docked = false;
static bool g_tray_mapped = false;
static time_t g_last_tray_request = 0;
static KeyCode g_keycodes[4] = {0, 0, 0, 0};
static char g_logind_session[128] = "";
static int g_lock_state = -1;
static time_t g_last_lock_poll = 0;
static pid_t g_child_pid = -1;
static int g_caps = 0;

static unsigned long x11_alloc_color(Display *dpy, const char *name, unsigned long fallback) {
    XColor exact, color;
    if (XAllocNamedColor(dpy, DefaultColormap(dpy, DefaultScreen(dpy)), name, &color, &exact)) {
        return color.pixel;
    }
    return fallback;
}

static const char *x11_state_color(int state) {
    if (state == IT_TRAY_INTERRUPTED) return IT_COLOR_INTERRUPTED_HEX;
    if (state == IT_TRAY_PAUSED) return IT_COLOR_PAUSED_HEX;
    if (state == IT_TRAY_IDLE) return IT_COLOR_IDLE_HEX;
    if (state == IT_TRAY_DISTRACTION) return IT_COLOR_DISTRACTION_HEX;
    return IT_COLOR_WORKING_HEX;
}

static void x11_draw_tray(void) {
    if (!g_dpy || !g_tray_window || !g_tray_gc) return;
    int screen = DefaultScreen(g_dpy);
    XWindowAttributes wa;
    if (!XGetWindowAttributes(g_dpy, g_tray_window, &wa)) return;
    int w = wa.width;
    int h = wa.height;
    if (w < 4) w = 22;
    if (h < 4) h = 22;
    int state = tray_display_state();
    unsigned long bg = x11_alloc_color(g_dpy, x11_state_color(state), WhitePixel(g_dpy, screen));
    unsigned long fg = x11_alloc_color(g_dpy, "#ffffff", WhitePixel(g_dpy, screen));
    XSetForeground(g_dpy, g_tray_gc, bg);
    XFillRectangle(g_dpy, g_tray_window, g_tray_gc, 0, 0, (unsigned)w, (unsigned)h);
    XSetForeground(g_dpy, g_tray_gc, fg);

    int shape = tray_shape_for_state(state);
    for (int yy = 0; yy < h; yy++) {
        int run_start = -1;
        for (int xx = 0; xx <= w; xx++) {
            bool on = xx < w && tray_shape_pixel(shape, xx, yy, w, h);
            if (on && run_start < 0) {
                run_start = xx;
            } else if (!on && run_start >= 0) {
                XFillRectangle(g_dpy, g_tray_window, g_tray_gc,
                                (unsigned)run_start, (unsigned)yy,
                                (unsigned)(xx - run_start), 1);
                run_start = -1;
            }
        }
    }
    XFlush(g_dpy);
}

static void x11_send_dock_request(Display *dpy, Window win, Window manager) {
    if (!dpy || !win || manager == None) return;
    XEvent ev;
    memset(&ev, 0, sizeof(ev));
    ev.xclient.type = ClientMessage;
    ev.xclient.window = manager;
    /* Dock with the system tray manager: _NET_SYSTEM_TRAY_OPCODE with
       SYSTEM_TRAY_REQUEST_DOCK (0) and our window in data.l[2]. */
    ev.xclient.message_type = XInternAtom(dpy, "_NET_SYSTEM_TRAY_OPCODE", False);
    ev.xclient.format = 32;
    ev.xclient.data.l[0] = CurrentTime;
    ev.xclient.data.l[1] = 0;
    ev.xclient.data.l[2] = (long)win;
    XSendEvent(dpy, manager, False, NoEventMask, &ev);
    XFlush(dpy);
    g_last_tray_request = time(NULL);
    g_tray_docked = false;
}

static Window x11_create_tray(Display *dpy) {
    int screen = DefaultScreen(dpy);
    char sel_name[64];
    snprintf(sel_name, sizeof(sel_name), "_NET_SYSTEM_TRAY_S%d", screen);
    Atom sel = XInternAtom(dpy, sel_name, False);
    if (sel == None) return 0;

    /* The tray manager reparents this window into its socket. Keep it
       unmapped until then so the window manager never adopts it as a
       top-level window (which used to race with docking). */
    XSetWindowAttributes attrs;
    memset(&attrs, 0, sizeof(attrs));
    attrs.override_redirect = False;
    attrs.background_pixel = BlackPixel(dpy, screen);
    attrs.border_pixel = BlackPixel(dpy, screen);
    attrs.event_mask = ButtonPressMask | ExposureMask | StructureNotifyMask;
    Window win = XCreateWindow(dpy, RootWindow(dpy, screen), -100, -100, 22, 22, 0,
                                CopyFromParent, InputOutput, CopyFromParent,
                                CWBackPixel | CWBorderPixel | CWEventMask,
                                &attrs);
    if (!win) return 0;
    XSizeHints hints;
    memset(&hints, 0, sizeof(hints));
    hints.flags = PSize | PMinSize | PMaxSize;
    hints.width = 22;
    hints.height = 22;
    hints.min_width = 22;
    hints.min_height = 22;
    hints.max_width = 22;
    hints.max_height = 22;
    XSetWMNormalHints(dpy, win, &hints);
    unsigned long info[2];
    info[0] = 0; /* XEMBED_VERSION */
    info[1] = 1; /* XEMBED_MAPPED */
    XChangeProperty(dpy, win, XInternAtom(dpy, "_XEMBED_INFO", False), XA_CARDINAL, 32,
                     PropModeReplace, (unsigned char *)info, 2);
    g_tray_gc = XCreateGC(dpy, win, 0, NULL);
    g_tray_window = win;
    g_tray_sel_atom = sel;
    g_tray_manager = XGetSelectionOwner(dpy, sel);
    x11_draw_tray();
    XStoreName(dpy, win, "Tangent");

    if (g_tray_manager != None) {
        x11_send_dock_request(dpy, win, g_tray_manager);
    } else {
        fprintf(stderr, "tangent: no XEmbed system tray manager yet; will dock when one appears\n");
    }
    XFlush(dpy);
    return win;
}

static int g_x_error_count = 0;
static int x11_error_handler(Display *d, XErrorEvent *e) {
    (void)d;
    (void)e;
    g_x_error_count++;
    return 0;
}

static bool x11_grab_hotkeys(Display *dpy) {
    int screen = DefaultScreen(dpy);
    Window root = RootWindow(dpy, screen);
    KeySym syms[4] = {XK_q, XK_w, XK_e, XK_r};
    const char *names[4] = {"Super+Shift+Q", "Super+Shift+W", "Super+Shift+E", "Super+Shift+R"};
    unsigned int extra[4] = {0, LockMask, Mod2Mask, LockMask | Mod2Mask};
    XErrorHandler old = XSetErrorHandler(x11_error_handler);
    g_x_error_count = 0;
    bool all_ok = true;
    for (int k = 0; k < 4; k++) {
        g_keycodes[k] = XKeysymToKeycode(dpy, syms[k]);
        if (!g_keycodes[k]) {
            fprintf(stderr, "tangent: no keycode for %s\n", names[k]);
            all_ok = false;
            continue;
        }
        int before = g_x_error_count;
        for (int m = 0; m < 4; m++) {
            XGrabKey(dpy, g_keycodes[k], Mod4Mask | ShiftMask | extra[m], root,
                      False, GrabModeAsync, GrabModeAsync);
        }
        XSync(dpy, False);
        if (g_x_error_count != before) {
            fprintf(stderr, "tangent: could not bind %s\n", names[k]);
            all_ok = false;
        }
    }
    XSetErrorHandler(old);
    return all_ok;
}

static bool x11_find_logind_session(void) {
    const char *sid = getenv("XDG_SESSION_ID");
    if (sid && *sid) {
        snprintf(g_logind_session, sizeof(g_logind_session), "%s", sid);
        return true;
    }
    FILE *f = popen("loginctl list-sessions --no-legend 2>/dev/null", "r");
    if (!f) return false;
    char line[512];
    unsigned long me = 0;
    {
        /* getuid returns uid_t */
        me = (unsigned long)getuid();
    }
    while (fgets(line, sizeof(line), f)) {
        char sid_buf[128];
        unsigned long uid = 0;
        if (sscanf(line, "%127s %lu", sid_buf, &uid) == 2 && uid == me) {
            snprintf(g_logind_session, sizeof(g_logind_session), "%s", sid_buf);
            break;
        }
    }
    pclose(f);
    return g_logind_session[0] != 0;
}

static int x11_query_locked(void) {
    char cmd[256];
    snprintf(cmd, sizeof(cmd),
             "loginctl show-session %s -p LockedHint --value 2>/dev/null",
             g_logind_session);
    FILE *f = popen(cmd, "r");
    if (!f) return -1;
    char buf[64] = "";
    if (!fgets(buf, sizeof(buf), f)) {
        pclose(f);
        return -1;
    }
    pclose(f);
    char c = buf[0];
    if (c == 'y' || c == 'Y' || c == '1' || c == 't' || c == 'T') return 1;
    if (c == 'n' || c == 'N' || c == '0' || c == 'f' || c == 'F') return 0;
    return -1;
}

static bool have_program(const char *name) {
    const char *path = getenv("PATH");
    if (!path || !*path) path = "/usr/bin:/bin";
    char buf[1024];
    while (*path) {
        const char *end = strchr(path, ':');
        size_t n = end ? (size_t)(end - path) : strlen(path);
        if (n > 0 && n + strlen(name) + 2 < sizeof(buf)) {
            memcpy(buf, path, n);
            buf[n] = '/';
            strcpy(buf + n + 1, name);
            if (access(buf, X_OK) == 0) return true;
        }
        if (!end) break;
        path = end + 1;
    }
    return false;
}

static void reap_children(void) {
    if (g_child_pid > 0) {
        int st;
        pid_t r = waitpid(g_child_pid, &st, WNOHANG);
        if (r == g_child_pid || r < 0) g_child_pid = -1;
    }
    while (waitpid(-1, NULL, WNOHANG) > 0) {}
}

static void spawn_program(const char *prog, char *const argv[]) {
    pid_t pid = fork();
    if (pid == 0) {
        setsid();
        execvp(prog, argv);
        _exit(127);
    }
    if (pid > 0) g_child_pid = pid;
}

int32_t it_platform_show_status(it_bytes text) {
    char buf[4096];
    int64_t n = text.len;
    if (n < 0) n = 0;
    if (n >= (int64_t)sizeof(buf)) n = (int64_t)sizeof(buf) - 1;
    if (n > 0) memcpy(buf, text.data, (size_t)n);
    buf[n] = 0;
    if (g_headless) {
        printf("%s\n", buf);
        fflush(stdout);
        return 0;
    }
    if (have_program("zenity")) {
        char *argv[] = {"zenity", "--info", "--title", "Tangent", "--width", "540",
                         "--text", buf, NULL};
        spawn_program("zenity", argv);
        return 1;
    }
    if (have_program("notify-send")) {
        char *argv[] = {"notify-send", "--app-name", "Tangent", "Tangent", buf, NULL};
        spawn_program("notify-send", argv);
        return 1;
    }
    fprintf(stderr, "%s\n", buf);
    return 0;
}

int32_t it_platform_set_tooltip(it_bytes text) {
    if (g_headless || !g_dpy || !g_tray_window) return 0;
    char buf[256];
    int64_t n = text.len;
    if (n < 0) n = 0;
    if (n >= (int64_t)sizeof(buf)) n = (int64_t)sizeof(buf) - 1;
    if (n > 0) memcpy(buf, text.data, (size_t)n);
    buf[n] = 0;
    XStoreName(g_dpy, g_tray_window, buf);
    XFlush(g_dpy);
    return 1;
}

int32_t it_platform_open_file(it_bytes path) {
    char buf[4096];
    int64_t n = path.len;
    if (n < 0) n = 0;
    if (n >= (int64_t)sizeof(buf)) n = (int64_t)sizeof(buf) - 1;
    if (n > 0) memcpy(buf, path.data, (size_t)n);
    buf[n] = 0;
    if (g_headless) {
        printf("%s\n", buf);
        fflush(stdout);
        return 0;
    }
    if (!have_program("xdg-open")) {
        fprintf(stderr, "tangent: xdg-open not found; open %s\n", buf);
        return 0;
    }
    char *argv[] = {"xdg-open", buf, NULL};
    spawn_program("xdg-open", argv);
    return 1;
}

static const char *const X11_MENU_LABELS[3] = {"Status", "Show HTML", "Quit"};
#define X11_MENU_W 180
#define X11_MENU_ITEM_H 28
#define X11_MENU_PAD 4

static void x11_draw_menu(Display *dpy, Window menu, GC gc, int w, int h, int hover,
                           XFontStruct *font, unsigned long hover_px) {
    int screen = DefaultScreen(dpy);
    XSetForeground(dpy, gc, WhitePixel(dpy, screen));
    XFillRectangle(dpy, menu, gc, 0, 0, (unsigned)w, (unsigned)h);
    for (int i = 0; i < 3; i++) {
        int iy = X11_MENU_PAD + i * X11_MENU_ITEM_H;
        if (i == hover) {
            XSetForeground(dpy, gc, hover_px);
            XFillRectangle(dpy, menu, gc, 1, iy, (unsigned)(w - 2), X11_MENU_ITEM_H);
        }
        XSetForeground(dpy, gc, BlackPixel(dpy, screen));
        if (font) {
            XDrawString(dpy, menu, gc, 10, iy + 19,
                         X11_MENU_LABELS[i], (int)strlen(X11_MENU_LABELS[i]));
        }
    }
    XSetForeground(dpy, gc, BlackPixel(dpy, screen));
    XDrawLine(dpy, menu, gc, 4, X11_MENU_PAD + 2 * X11_MENU_ITEM_H,
               w - 4, X11_MENU_PAD + 2 * X11_MENU_ITEM_H);
    XFlush(dpy);
}

/* Pop up the tray context menu and return an event code, or 0 if dismissed. */
static int x11_run_menu(Display *dpy) {
    int screen = DefaultScreen(dpy);
    Window root = RootWindow(dpy, screen);
    Window root_ret, child_ret;
    int root_x = 0, root_y = 0, win_x = 0, win_y = 0;
    unsigned int mask = 0;
    XQueryPointer(dpy, root, &root_ret, &child_ret, &root_x, &root_y,
                   &win_x, &win_y, &mask);

    int menu_w = X11_MENU_W;
    int menu_h = X11_MENU_PAD * 2 + X11_MENU_ITEM_H * 3;
    int screen_w = DisplayWidth(dpy, screen);
    int screen_h = DisplayHeight(dpy, screen);
    int mx = root_x + 2;
    int my = root_y + 2;
    if (mx + menu_w > screen_w) mx = screen_w - menu_w;
    if (my + menu_h > screen_h) my = screen_h - menu_h;
    if (mx < 0) mx = 0;
    if (my < 0) my = 0;

    XSetWindowAttributes attrs;
    memset(&attrs, 0, sizeof(attrs));
    attrs.override_redirect = True;
    attrs.background_pixel = WhitePixel(dpy, screen);
    attrs.border_pixel = BlackPixel(dpy, screen);
    attrs.event_mask = ExposureMask | ButtonPressMask | ButtonReleaseMask |
                        PointerMotionMask | LeaveWindowMask | StructureNotifyMask;
    Window menu = XCreateWindow(dpy, root, mx, my, (unsigned)menu_w, (unsigned)menu_h, 1,
                                 CopyFromParent, InputOutput, CopyFromParent,
                                 CWOverrideRedirect | CWBackPixel | CWBorderPixel | CWEventMask,
                                 &attrs);
    if (!menu) return 0;
    XStoreName(dpy, menu, "Tangent Menu");
    GC gc = XCreateGC(dpy, menu, 0, NULL);
    XFontStruct *font = XLoadQueryFont(dpy, "fixed");
    if (font) XSetFont(dpy, gc, font->fid);
    unsigned long hover_px = x11_alloc_color(dpy, "#dbe7f3", WhitePixel(dpy, screen));

    (void)XGrabPointer(dpy, menu, False,
                        ButtonPressMask | ButtonReleaseMask | PointerMotionMask,
                        GrabModeAsync, GrabModeAsync, None, None, CurrentTime);
    XMapRaised(dpy, menu);
    XFlush(dpy);

    int result = 0;
    int hover = -1;
    bool done = false;
    while (!done) {
        XEvent ev;
        XNextEvent(dpy, &ev);
        if (ev.type == Expose && ev.xexpose.window == menu) {
            x11_draw_menu(dpy, menu, gc, menu_w, menu_h, hover, font, hover_px);
        } else if (ev.type == MotionNotify) {
            int ix = ev.xmotion.x_root - mx;
            int iy = ev.xmotion.y_root - my;
            int idx = -1;
            if (ix >= 0 && ix < menu_w && iy >= X11_MENU_PAD &&
                iy < X11_MENU_PAD + 3 * X11_MENU_ITEM_H) {
                idx = (iy - X11_MENU_PAD) / X11_MENU_ITEM_H;
            }
            if (idx != hover) {
                hover = idx;
                x11_draw_menu(dpy, menu, gc, menu_w, menu_h, hover, font, hover_px);
            }
        } else if (ev.type == LeaveNotify) {
            if (hover != -1) {
                hover = -1;
                x11_draw_menu(dpy, menu, gc, menu_w, menu_h, hover, font, hover_px);
            }
        } else if (ev.type == ButtonPress) {
            if (ev.xbutton.button == Button1) {
                int ix = ev.xbutton.x_root - mx;
                int iy = ev.xbutton.y_root - my;
                if (ix >= 0 && ix < menu_w && iy >= X11_MENU_PAD &&
                    iy < X11_MENU_PAD + 3 * X11_MENU_ITEM_H) {
                    int idx = (iy - X11_MENU_PAD) / X11_MENU_ITEM_H;
                    if (idx == 0) result = IT_EV_TRAY;
                    else if (idx == 1) result = IT_EV_SHOW_HTML;
                    else if (idx == 2) result = IT_EV_QUIT;
                }
            }
            done = true;
        } else if (ev.type == KeyPress) {
            for (int k = 0; k < 4; k++) {
                if (ev.xkey.keycode == g_keycodes[k]) {
                    static const int map[4] = {IT_EV_DISTRACTION, IT_EV_INTERRUPTION,
                                                IT_EV_PAUSE, IT_EV_RESUME};
                    push_event(map[k]);
                }
            }
        }
    }
    XUngrabPointer(dpy, CurrentTime);
    if (font) XFreeFont(dpy, font);
    XFreeGC(dpy, gc);
    XDestroyWindow(dpy, menu);
    XFlush(dpy);
    return result;
}

static int x11_poll_events(void) {
    if (!g_dpy) return pop_event();
    if (g_flash_until_ms > 0 && !tray_flash_active()) {
        g_flash_until_ms = 0;
        x11_draw_tray();
    }
    while (XPending(g_dpy) > 0) {
        XEvent ev;
        XNextEvent(g_dpy, &ev);
        if (ev.type == KeyPress) {
            for (int k = 0; k < 4; k++) {
                if (ev.xkey.keycode == g_keycodes[k]) {
                    static const int map[4] = {IT_EV_DISTRACTION, IT_EV_INTERRUPTION,
                                                IT_EV_PAUSE, IT_EV_RESUME};
                    push_event(map[k]);
                }
            }
        } else if (ev.type == ButtonPress && ev.xbutton.window == g_tray_window) {
            if (ev.xbutton.button == Button1) {
                push_event(IT_EV_TRAY);
            } else if (ev.xbutton.button == Button3) {
                int sel = x11_run_menu(g_dpy);
                if (sel != 0) push_event(sel);
            }
        } else if (ev.type == Expose && ev.xexpose.window == g_tray_window) {
            x11_draw_tray();
        } else if (ev.type == ReparentNotify && ev.xreparent.window == g_tray_window) {
            bool was_docked = g_tray_docked;
            if (ev.xreparent.parent == RootWindow(g_dpy, DefaultScreen(g_dpy))) {
                g_tray_docked = false;
            } else {
                g_tray_docked = true;
                if (!g_tray_mapped) {
                    XMapWindow(g_dpy, g_tray_window);
                    g_tray_mapped = true;
                }
                x11_draw_tray();
            }
            if (g_tray_docked && !was_docked) {
                fprintf(stderr, "tangent: tray icon docked\n");
            }
        }
    }
    XFlush(g_dpy);

    /* Re-dock if the tray manager was not there at startup, restarted, or
       did not embed the icon yet. */
    if (g_tray_window && g_tray_sel_atom) {
        Window mgr = XGetSelectionOwner(g_dpy, g_tray_sel_atom);
        if (mgr != g_tray_manager) {
            g_tray_manager = mgr;
            g_tray_docked = false;
            if (mgr != None) x11_send_dock_request(g_dpy, g_tray_window, mgr);
        }
        if (g_tray_manager != None && !g_tray_docked) {
            time_t now = time(NULL);
            if (now != g_last_tray_request) {
                x11_send_dock_request(g_dpy, g_tray_window, g_tray_manager);
            }
        }
    }

    reap_children();

    if ((g_caps & IT_CAP_LOCK) && g_logind_session[0]) {
        time_t now = time(NULL);
        if (now != g_last_lock_poll) {
            g_last_lock_poll = now;
            int locked = x11_query_locked();
            if (locked >= 0) {
                if (g_lock_state < 0) {
                    g_lock_state = locked;
                    if (locked) push_event(IT_EV_LOCK);
                } else if (locked != g_lock_state) {
                    g_lock_state = locked;
                    push_event(locked ? IT_EV_LOCK : IT_EV_UNLOCK);
                }
            }
        }
    }
    return pop_event();
}

static int32_t linux_init(bool headless) {
    (void)headless;
    g_caps = 0;
    g_dpy = XOpenDisplay(NULL);
    if (!g_dpy) {
        fprintf(stderr, "tangent: cannot open X display; tray and hotkeys unavailable\n");
        return 0;
    }
    Window root = DefaultRootWindow(g_dpy);
    XSelectInput(g_dpy, root, KeyPressMask);
    if (x11_grab_hotkeys(g_dpy)) g_caps |= IT_CAP_HOTKEYS;
    if (x11_create_tray(g_dpy)) g_caps |= IT_CAP_TRAY;
    if (x11_find_logind_session()) g_caps |= IT_CAP_LOCK;
    XFlush(g_dpy);
    return g_caps;
}

static void linux_shutdown(void) {
    if (g_dpy) {
        if (g_tray_gc) {
            XFreeGC(g_dpy, g_tray_gc);
            g_tray_gc = NULL;
        }
        if (g_tray_window) {
            XDestroyWindow(g_dpy, g_tray_window);
            g_tray_window = 0;
        }
        XCloseDisplay(g_dpy);
        g_dpy = NULL;
    }
    g_caps = 0;
}

#else /* _WIN32 */

static HWND g_hwnd = NULL;
static HICON g_icon = NULL;
static bool g_icon_owned = false;
static UINT g_taskbar_created = 0;
static int g_caps = 0;
static const UINT WM_IT_TRAY = WM_APP + 1;

static void win_add_tray(void) {
    if (!g_hwnd) return;
    NOTIFYICONDATAW nid;
    memset(&nid, 0, sizeof(nid));
    nid.cbSize = sizeof(nid);
    nid.hWnd = g_hwnd;
    nid.uID = 1;
    nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
    nid.uCallbackMessage = WM_IT_TRAY;
    nid.hIcon = g_icon;
    wcscpy(nid.szTip, L"Tangent - click for status");
    if (Shell_NotifyIconW(NIM_ADD, &nid)) {
        g_caps |= IT_CAP_TRAY;
    } else {
        g_caps &= ~IT_CAP_TRAY;
    }
}

static HICON win_make_state_icon(int state) {
    const int W = 32;
    const int H = 32;
    uint32_t bg;
    if (state == IT_TRAY_INTERRUPTED) bg = 0xFFc2410cu;
    else if (state == IT_TRAY_PAUSED) bg = 0xFF1565c0u;
    else if (state == IT_TRAY_IDLE) bg = 0xFF546e7au;
    else if (state == IT_TRAY_DISTRACTION) bg = 0xFF8e24aau;
    else bg = 0xFF2e7d32u;
    const uint32_t fg = 0xFFFFFFFFu;

    BITMAPV5HEADER bi;
    memset(&bi, 0, sizeof(bi));
    bi.bV5Size = sizeof(BITMAPV5HEADER);
    bi.bV5Width = W;
    bi.bV5Height = -H;
    bi.bV5Planes = 1;
    bi.bV5BitCount = 32;
    bi.bV5Compression = BI_BITFIELDS;
    bi.bV5RedMask = 0x00FF0000;
    bi.bV5GreenMask = 0x0000FF00;
    bi.bV5BlueMask = 0x000000FF;
    bi.bV5AlphaMask = 0xFF000000;

    HDC hdc = GetDC(NULL);
    if (!hdc) return NULL;
    void *bits = NULL;
    HBITMAP hbmColor = CreateDIBSection(hdc, (BITMAPINFO *)&bi, DIB_RGB_COLORS, &bits, NULL, 0);
    ReleaseDC(NULL, hdc);
    if (!hbmColor || !bits) {
        if (hbmColor) DeleteObject(hbmColor);
        return NULL;
    }
    uint32_t *px = (uint32_t *)bits;
    for (int y = 0; y < H; y++) {
        for (int x = 0; x < W; x++) px[y * W + x] = bg;
    }
    int shape = tray_shape_for_state(state);
    for (int y = 0; y < H; y++) {
        for (int x = 0; x < W; x++) {
            if (tray_shape_pixel(shape, x, y, W, H)) px[y * W + x] = fg;
        }
    }

    unsigned char maskbits[32 * 4];
    memset(maskbits, 0, sizeof(maskbits));
    HBITMAP hbmMask = CreateBitmap(W, H, 1, 1, maskbits);
    if (!hbmMask) {
        DeleteObject(hbmColor);
        return NULL;
    }
    ICONINFO ii;
    memset(&ii, 0, sizeof(ii));
    ii.fIcon = TRUE;
    ii.hbmMask = hbmMask;
    ii.hbmColor = hbmColor;
    HICON icon = CreateIconIndirect(&ii);
    DeleteObject(hbmMask);
    DeleteObject(hbmColor);
    return icon;
}

static void win_update_tray_icon(void) {
    if (!g_hwnd) return;
    HICON new_icon = win_make_state_icon(tray_display_state());
    if (!new_icon) return;
    HICON old = g_icon;
    bool old_owned = g_icon_owned;
    g_icon = new_icon;
    g_icon_owned = true;
    NOTIFYICONDATAW nid;
    memset(&nid, 0, sizeof(nid));
    nid.cbSize = sizeof(nid);
    nid.hWnd = g_hwnd;
    nid.uID = 1;
    nid.uFlags = NIF_ICON;
    nid.hIcon = g_icon;
    Shell_NotifyIconW(NIM_MODIFY, &nid);
    if (old_owned && old) DestroyIcon(old);
}

static BOOL WINAPI win_console_handler(DWORD type) {
    if (g_termination_logged) return TRUE;
    g_termination_logged = 1;
    if (type == CTRL_LOGOFF_EVENT) {
        append_native_event("logoff", "system");
    } else if (type == CTRL_C_EVENT || type == CTRL_BREAK_EVENT ||
               type == CTRL_CLOSE_EVENT || type == CTRL_SHUTDOWN_EVENT) {
        append_native_event("shutdown", "system");
    }
    return TRUE;
}

static LRESULT CALLBACK win_wndproc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam) {
    if (g_taskbar_created && msg == g_taskbar_created) {
        win_add_tray();
        win_update_tray_icon();
        return 0;
    }
    switch (msg) {
    case WM_HOTKEY: {
        switch (wParam) {
        case 1: push_event(IT_EV_DISTRACTION); break;
        case 2: push_event(IT_EV_INTERRUPTION); break;
        case 3: push_event(IT_EV_PAUSE); break;
        case 4: push_event(IT_EV_RESUME); break;
        default: break;
        }
        return 0;
    }
    case WM_APP + 1:
        if (lParam == WM_LBUTTONUP || lParam == WM_LBUTTONDBLCLK) {
            push_event(IT_EV_TRAY);
        } else if (lParam == WM_RBUTTONUP) {
            HMENU menu = CreatePopupMenu();
            if (menu) {
                AppendMenuW(menu, MF_STRING, 101, L"Status");
                AppendMenuW(menu, MF_STRING, 102, L"Show HTML");
                AppendMenuW(menu, MF_SEPARATOR, 0, NULL);
                AppendMenuW(menu, MF_STRING, 103, L"Quit");
                POINT pt;
                GetCursorPos(&pt);
                SetForegroundWindow(hwnd);
                int cmd = TrackPopupMenu(menu,
                                          TPM_RIGHTBUTTON | TPM_RETURNCMD | TPM_NONOTIFY,
                                          pt.x, pt.y, 0, hwnd, NULL);
                PostMessageW(hwnd, WM_NULL, 0, 0);
                DestroyMenu(menu);
                if (cmd == 101) push_event(IT_EV_TRAY);
                else if (cmd == 102) push_event(IT_EV_SHOW_HTML);
                else if (cmd == 103) push_event(IT_EV_QUIT);
            }
        }
        return 0;
    case WM_WTSSESSION_CHANGE:
        if (wParam == WTS_SESSION_LOCK) {
            push_event(IT_EV_LOCK);
        } else if (wParam == WTS_SESSION_UNLOCK) {
            push_event(IT_EV_UNLOCK);
        } else if (wParam == WTS_SESSION_LOGOFF) {
            if (!g_termination_logged) {
                g_termination_logged = 1;
                append_native_event("logoff", "system");
            }
            push_event(IT_EV_LOGOFF);
        }
        return 0;
    case WM_QUERYENDSESSION:
        if (!g_termination_logged) {
            g_termination_logged = 1;
            append_native_event("shutdown", "system");
        }
        push_event(IT_EV_SHUTDOWN);
        return TRUE;
    case WM_ENDSESSION:
        if (wParam) {
            if (!g_termination_logged) {
                g_termination_logged = 1;
                append_native_event("shutdown", "system");
            }
            push_event(IT_EV_SHUTDOWN);
        }
        return 0;
    case WM_CLOSE:
        DestroyWindow(hwnd);
        return 0;
    case WM_DESTROY:
        PostQuitMessage(0);
        return 0;
    default:
        return DefWindowProcW(hwnd, msg, wParam, lParam);
    }
}

static int32_t win_init(bool headless) {
    (void)headless;
    g_caps = 0;
    /* Tray app: detach from a console window if one was opened for us. */
    FreeConsole();
    HINSTANCE inst = GetModuleHandleW(NULL);
    WNDCLASSW wc;
    memset(&wc, 0, sizeof(wc));
    wc.lpfnWndProc = win_wndproc;
    wc.hInstance = inst;
    wc.lpszClassName = L"TangentTrayWindow";
    if (!RegisterClassW(&wc) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) {
        return 0;
    }
    g_hwnd = CreateWindowW(L"TangentTrayWindow", L"Tangent", 0, 0, 0, 0, 0,
                            NULL, NULL, inst, NULL);
    if (!g_hwnd) return 0;
    HINSTANCE self = GetModuleHandleW(NULL);
    g_icon = LoadIconW(self, MAKEINTRESOURCEW(1));
    if (!g_icon) g_icon = LoadIconW(self, MAKEINTRESOURCEW(32512));
    if (!g_icon) g_icon = LoadIconW(NULL, MAKEINTRESOURCEW(32512)); /* IDI_APPLICATION */
    win_add_tray();
    win_update_tray_icon();

    if (RegisterHotKey(g_hwnd, 1, MOD_WIN | MOD_SHIFT | MOD_NOREPEAT, 'Q') &&
        RegisterHotKey(g_hwnd, 2, MOD_WIN | MOD_SHIFT | MOD_NOREPEAT, 'W') &&
        RegisterHotKey(g_hwnd, 3, MOD_WIN | MOD_SHIFT | MOD_NOREPEAT, 'E') &&
        RegisterHotKey(g_hwnd, 4, MOD_WIN | MOD_SHIFT | MOD_NOREPEAT, 'R')) {
        g_caps |= IT_CAP_HOTKEYS;
    } else {
        fprintf(stderr, "tangent: could not register one or more global hotkeys\n");
    }
    if (WTSRegisterSessionNotification(g_hwnd, NOTIFY_FOR_THIS_SESSION)) {
        g_caps |= IT_CAP_LOCK;
    }
    g_taskbar_created = RegisterWindowMessageW(L"TaskbarCreated");
    return g_caps;
}

static int win_poll_events(void) {
    if (g_flash_until_ms > 0 && !tray_flash_active()) {
        g_flash_until_ms = 0;
        win_update_tray_icon();
    }
    if (g_hwnd) {
        MSG msg;
        while (PeekMessageW(&msg, NULL, 0, 0, PM_REMOVE)) {
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
    }
    return pop_event();
}

int32_t it_platform_show_status(it_bytes text) {
    char buf[4096];
    int64_t n = text.len;
    if (n < 0) n = 0;
    if (n >= (int64_t)sizeof(buf)) n = (int64_t)sizeof(buf) - 1;
    if (n > 0) memcpy(buf, text.data, (size_t)n);
    buf[n] = 0;
    if (g_headless) {
        printf("%s\n", buf);
        fflush(stdout);
        return 0;
    }
    int wlen = MultiByteToWideChar(CP_UTF8, 0, buf, -1, NULL, 0);
    if (wlen <= 0) return 0;
    wchar_t *w = (wchar_t *)malloc((size_t)wlen * sizeof(wchar_t));
    if (!w) return 0;
    MultiByteToWideChar(CP_UTF8, 0, buf, -1, w, wlen);
    MessageBoxW(NULL, w, L"Tangent", MB_OK | MB_ICONINFORMATION | MB_TOPMOST);
    free(w);
    return 1;
}

int32_t it_platform_set_tooltip(it_bytes text) {
    if (g_headless || !g_hwnd) return 0;
    char buf[128];
    int64_t n = text.len;
    if (n < 0) n = 0;
    if (n >= (int64_t)sizeof(buf)) n = (int64_t)sizeof(buf) - 1;
    if (n > 0) memcpy(buf, text.data, (size_t)n);
    buf[n] = 0;
    NOTIFYICONDATAW nid;
    memset(&nid, 0, sizeof(nid));
    nid.cbSize = sizeof(nid);
    nid.hWnd = g_hwnd;
    nid.uID = 1;
    nid.uFlags = NIF_TIP;
    MultiByteToWideChar(CP_UTF8, 0, buf, -1, nid.szTip, (int)(sizeof(nid.szTip) / sizeof(wchar_t)));
    Shell_NotifyIconW(NIM_MODIFY, &nid);
    return 1;
}

int32_t it_platform_open_file(it_bytes path) {
    char buf[4096];
    int64_t n = path.len;
    if (n < 0) n = 0;
    if (n >= (int64_t)sizeof(buf)) n = (int64_t)sizeof(buf) - 1;
    if (n > 0) memcpy(buf, path.data, (size_t)n);
    buf[n] = 0;
    if (g_headless) {
        printf("%s\n", buf);
        fflush(stdout);
        return 0;
    }
    wchar_t wpath[4096];
    if (MultiByteToWideChar(CP_UTF8, 0, buf, -1, wpath, 4096) <= 0) return 0;
    HINSTANCE r = ShellExecuteW(NULL, L"open", wpath, NULL, NULL, SW_SHOWNORMAL);
    return ((INT_PTR)r > 32) ? 1 : 0;
}

static void win_shutdown(void) {
    if (g_hwnd) {
        NOTIFYICONDATAW nid;
        memset(&nid, 0, sizeof(nid));
        nid.cbSize = sizeof(nid);
        nid.hWnd = g_hwnd;
        nid.uID = 1;
        Shell_NotifyIconW(NIM_DELETE, &nid);
        UnregisterHotKey(g_hwnd, 1);
        UnregisterHotKey(g_hwnd, 2);
        UnregisterHotKey(g_hwnd, 3);
        UnregisterHotKey(g_hwnd, 4);
        WTSUnRegisterSessionNotification(g_hwnd);
        DestroyWindow(g_hwnd);
        g_hwnd = NULL;
    }
    if (g_icon_owned && g_icon) {
        DestroyIcon(g_icon);
        g_icon = NULL;
        g_icon_owned = false;
    }
    g_caps = 0;
}

#endif /* _WIN32 */

/* --- common public API -------------------------------------------------- */

int32_t it_platform_init(bool headless, it_bytes data_path) {
    clear_events();
    g_headless = headless ? 1 : 0;
    g_termination_logged = 0;
    g_tray_state = IT_TRAY_WORKING;
    g_flash_until_ms = 0;
    if (data_path.len > 0 && data_path.len < (int64_t)sizeof(g_data_path)) {
        memcpy(g_data_path, data_path.data, (size_t)data_path.len);
        g_data_path[data_path.len] = 0;
    } else {
        g_data_path[0] = 0;
    }

    if (g_data_path[0]) {
#ifdef _WIN32
        SetConsoleCtrlHandler(win_console_handler, TRUE);
#else
        struct sigaction sa;
        memset(&sa, 0, sizeof(sa));
        sa.sa_handler = posix_signal_handler;
        sigemptyset(&sa.sa_mask);
        sa.sa_flags = 0;
        sigaction(SIGTERM, &sa, NULL);
        sigaction(SIGINT, &sa, NULL);
        sigaction(SIGHUP, &sa, NULL);
#endif
    }

    if (g_headless) return 0;

#ifdef _WIN32
    return win_init(headless);
#else
    return linux_init(headless);
#endif
}

void it_platform_shutdown(void) {
#ifdef _WIN32
    win_shutdown();
#else
    linux_shutdown();
#endif
}

int32_t it_platform_poll(void) {
    if (g_headless) return pop_event();
#ifdef _WIN32
    return win_poll_events();
#else
    return x11_poll_events();
#endif
}

int32_t it_platform_set_tray_state(int32_t state) {
    if (state < IT_TRAY_WORKING || state > IT_TRAY_DISTRACTION) return 0;
    g_tray_state = (int)state;
    if (state == IT_TRAY_IDLE) g_flash_until_ms = 0;
#ifdef _WIN32
    win_update_tray_icon();
#else
    x11_draw_tray();
#endif
    return 1;
}

int32_t it_platform_flash_tray(void) {
    g_flash_until_ms = monotonic_ms() + IT_FLASH_MS;
#ifdef _WIN32
    win_update_tray_icon();
#else
    x11_draw_tray();
#endif
    return 1;
}

int32_t it_platform_tray_state(void) {
    return (int32_t)tray_display_state();
}

/* Test hook: queue an event as the native event source would. */
void it_platform_inject_event(int32_t ev) {
    push_event((int)ev);
}

/* Test hook: the shared glyph mask used by both tray renderers. */
bool it_platform_shape_pixel(int64_t state, int64_t x, int64_t y,
                              int64_t w, int64_t h) {
    return tray_shape_pixel(tray_shape_for_state((int)state),
                             (int)x, (int)y, (int)w, (int)h);
}
