/* Native platform glue for the Tangent tracker.
 *
 * Implements the tray icon, global hotkeys, screen-lock detection and the
 * shutdown/logoff hooks for Linux (X11 + systemd-logind) and Windows
 * (Win32).  All state-changing policy and the tray glyph geometry live in
 * Goose (platform.goose, app.goose); this file only translates platform
 * events into the small event-code queue below and renders the bitmap mask
 * built by Goose.
 */

#include "goose.h"

#include <errno.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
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
#include <poll.h>
#include <sys/stat.h>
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
    IT_EV_SHOW_HTML = 11,
    IT_EV_TRAY_RESIZE = 12,
    IT_EV_IDLE = 13,
    IT_EV_INSTALL = 14,
    IT_EV_UNINSTALL = 15,
    IT_EV_TOMATO = 16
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
    IT_TRAY_DISTRACTION = 4,
    IT_TRAY_NOTICE_INSTALL = 5,
    IT_TRAY_NOTICE_UNINSTALL = 6,
    IT_TRAY_NOTICE_ERROR = 7,
    IT_TRAY_TOMATO = 8,
    IT_TRAY_TOMATO_DONE = 9
};

/* Event codes produced by hotkey ids 1..6 / X11 keycodes 0..5. */
static const int HOTKEY_EVENTS[6] = {IT_EV_DISTRACTION, IT_EV_INTERRUPTION,
                                       IT_EV_PAUSE, IT_EV_RESUME,
                                       IT_EV_IDLE, IT_EV_TOMATO};

/* Palette shared with summary.goose. Every background takes a white glyph
   (all are >= 5:1 contrast with #ffffff), except idle which takes a dark
   glyph on the light #e8ecf0 background. */
#define IT_COLOR_WORKING_HEX "#2e7d32"
#define IT_COLOR_INTERRUPTED_HEX "#c2410c"
#define IT_COLOR_PAUSED_HEX "#1565c0"
#define IT_COLOR_IDLE_HEX "#e8ecf0"
#define IT_COLOR_IDLE_FG_HEX "#37474f"
#define IT_COLOR_DISTRACTION_HEX "#8e24aa"
#define IT_COLOR_NOTICE_INSTALL_HEX "#00695c"
#define IT_COLOR_NOTICE_UNINSTALL_HEX "#455a64"
#define IT_COLOR_NOTICE_ERROR_HEX "#c62828"
#define IT_COLOR_TOMATO_HEX "#c62828"

#define IT_TRAY_MASK_MAX 64
static int g_tray_state = IT_TRAY_IDLE;
static unsigned char g_tray_mask[IT_TRAY_MASK_MAX * IT_TRAY_MASK_MAX];
static int g_tray_mask_w = 0;
static int g_tray_mask_h = 0;
/* 0: offer Install, 1: this executable is installed and autostart points here. */
static int g_install_state = 0;
static int g_tomato_active = 0;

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

/* Copy a Goose byte slice into a NUL-terminated buffer. */
static const char *copy_text(it_bytes text, char *buf, size_t cap) {
    size_t n = text.len > 0 ? (size_t)text.len : 0;
    if (n >= cap) n = cap - 1;
    if (n > 0) memcpy(buf, text.data, n);
    buf[n] = 0;
    return buf;
}

static bool headless_print(const char *text) {
    if (!g_headless) return false;
    printf("%s\n", text);
    fflush(stdout);
    return true;
}

static char g_menu_state[32] = "idle";
static int64_t g_menu_since = 0;

static void format_menu_duration(int64_t secs, char *buf, size_t cap) {
    if (secs < 0) secs = 0;
    long long h = (long long)(secs / 3600);
    long long m = (long long)(secs % 3600 / 60);
    long long s = (long long)(secs % 60);
    if (h > 0) snprintf(buf, cap, "%lldh %02lldm %02llds", h, m, s);
    else if (m > 0) snprintf(buf, cap, "%lldm %02llds", m, s);
    else snprintf(buf, cap, "%llds", s);
}

static void state_display_name(const char *state, char *buf, size_t cap) {
    if (!state || !state[0]) {
        snprintf(buf, cap, "Idle");
    } else if (strcmp(state, "working") == 0 || strcmp(state, "Working") == 0) {
        snprintf(buf, cap, "Working");
    } else if (strcmp(state, "interrupted") == 0 || strcmp(state, "Interrupted") == 0) {
        snprintf(buf, cap, "Interrupted");
    } else if (strcmp(state, "paused") == 0 || strcmp(state, "Paused") == 0) {
        snprintf(buf, cap, "Paused");
    } else if (strcmp(state, "idle") == 0 || strcmp(state, "Idle") == 0) {
        snprintf(buf, cap, "Idle");
    } else if (strcmp(state, "distracted") == 0 || strcmp(state, "Distracted") == 0 ||
               strcmp(state, "distraction") == 0) {
        snprintf(buf, cap, "Distracted");
    } else if (strcmp(state, "tomato") == 0 || strcmp(state, "Tomato") == 0) {
        snprintf(buf, cap, "Tomato");
    } else {
        snprintf(buf, cap, "%s", state);
    }
}

static void build_menu_header(char *left, size_t left_cap,
                               char *right, size_t right_cap) {
    if (g_menu_state[0] == 0) strcpy(g_menu_state, "idle");
    state_display_name(g_menu_state, left, left_cap);
    right[0] = 0;
    if (g_menu_since > 0) {
        char dur[48];
        format_menu_duration((int64_t)time(NULL) - g_menu_since, dur, sizeof(dur));
        snprintf(right, right_cap, "%s", dur);
    }
}

/* --- data file helpers ------------------------------------------------- */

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
    wchar_t wpath[4096];
    if (MultiByteToWideChar(CP_UTF8, 0, g_data_path, -1, wpath, 4096) <= 0) return;
    FILE *f = _wfopen(wpath, L"ab");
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
static KeyCode g_keycodes[6] = {0, 0, 0, 0, 0, 0};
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
    if (state == IT_TRAY_NOTICE_INSTALL) return IT_COLOR_NOTICE_INSTALL_HEX;
    if (state == IT_TRAY_NOTICE_UNINSTALL) return IT_COLOR_NOTICE_UNINSTALL_HEX;
    if (state == IT_TRAY_NOTICE_ERROR) return IT_COLOR_NOTICE_ERROR_HEX;
    if (state == IT_TRAY_TOMATO) return IT_COLOR_TOMATO_HEX;
    if (state == IT_TRAY_TOMATO_DONE) return IT_COLOR_WORKING_HEX;
    return IT_COLOR_WORKING_HEX;
}

static const char *x11_state_fg(int state) {
    if (state == IT_TRAY_IDLE) return IT_COLOR_IDLE_FG_HEX;
    return "#ffffff";
}

static void x11_handle_hotkey(KeyCode code) {
    for (int k = 0; k < 6; k++) {
        if (code == g_keycodes[k]) {
            push_event(HOTKEY_EVENTS[k]);
            return;
        }
    }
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
    unsigned long bg = x11_alloc_color(g_dpy, x11_state_color(g_tray_state), WhitePixel(g_dpy, screen));
    unsigned long fg_fallback = g_tray_state == IT_TRAY_IDLE ? BlackPixel(g_dpy, screen)
                                                              : WhitePixel(g_dpy, screen);
    unsigned long fg = x11_alloc_color(g_dpy, x11_state_fg(g_tray_state), fg_fallback);
    XSetForeground(g_dpy, g_tray_gc, bg);
    XFillRectangle(g_dpy, g_tray_window, g_tray_gc, 0, 0, (unsigned)w, (unsigned)h);

    if (g_tray_mask_w == w && g_tray_mask_h == h) {
        XSetForeground(g_dpy, g_tray_gc, fg);
        for (int yy = 0; yy < h; yy++) {
            int run_start = -1;
            for (int xx = 0; xx <= w; xx++) {
                bool on = xx < w && g_tray_mask[yy * g_tray_mask_w + xx] != 0;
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
    KeySym syms[6] = {XK_q, XK_w, XK_e, XK_r, XK_d, XK_t};
    const char *names[6] = {"Super+Shift+Q", "Super+Shift+W", "Super+Shift+E",
                             "Super+Shift+R", "Super+Shift+D", "Super+Shift+T"};
    unsigned int extra[4] = {0, LockMask, Mod2Mask, LockMask | Mod2Mask};
    XErrorHandler old = XSetErrorHandler(x11_error_handler);
    g_x_error_count = 0;
    bool all_ok = true;
    for (int k = 0; k < 6; k++) {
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
    copy_text(text, buf, sizeof(buf));
    if (headless_print(buf)) return 0;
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
    copy_text(text, buf, sizeof(buf));
    XStoreName(g_dpy, g_tray_window, buf);
    XFlush(g_dpy);
    return 1;
}

int32_t it_platform_open_file(it_bytes path) {
    char buf[4096];
    copy_text(path, buf, sizeof(buf));
    if (headless_print(buf)) return 0;
    if (!have_program("xdg-open")) {
        fprintf(stderr, "tangent: xdg-open not found; open %s\n", buf);
        return 0;
    }
    char *argv[] = {"xdg-open", buf, NULL};
    spawn_program("xdg-open", argv);
    return 1;
}

#define X11_MENU_W 280
#define X11_MENU_ITEM_H 28
#define X11_MENU_PAD 4

enum {
    X11_MENU_HEADER = 0,
    X11_MENU_DISTRACTION = 1,
    X11_MENU_INTERRUPTION = 2,
    X11_MENU_PAUSE = 3,
    X11_MENU_RESUME = 4,
    X11_MENU_IDLE = 5,
    X11_MENU_TOMATO = 6,
    X11_MENU_STATUS = 7,
    X11_MENU_SHOW_HTML = 8,
    X11_MENU_INSTALL = 9,
    X11_MENU_QUIT = 10,
    X11_MENU_COUNT = 11
};

typedef struct {
    const char *label;
    const char *shortcut;
} X11MenuItem;

static const X11MenuItem X11_MENU_ITEMS[X11_MENU_COUNT] = {
    {"", ""},
    {"Distraction (&Q)", "Super+Shift+Q"},
    {"Interruption (&W)", "Super+Shift+W"},
    {"Pause (&E)", "Super+Shift+E"},
    {"Resume (&R)", "Super+Shift+R"},
    {"Idle (&D)", "Super+Shift+D"},
    {"", "Super+Shift+T"},
    {"&Status", ""},
    {"Show &HTML", ""},
    {"", ""},
    {"E&xit", ""}
};

static const char *x11_menu_label(int idx, const char *header) {
    if (idx == X11_MENU_HEADER) return header;
    if (idx == X11_MENU_INSTALL) {
        return g_install_state ? "Uninstall (&I)" : "Install (&I)";
    }
    if (idx == X11_MENU_TOMATO) {
        return g_tomato_active ? "Stop Tomato (&T)" : "Start Tomato (&T)";
    }
    if (idx > 0 && idx < X11_MENU_COUNT) return X11_MENU_ITEMS[idx].label;
    return "";
}

static void x11_draw_menu_text(Display *dpy, Window menu, GC gc, XFontStruct *font,
                                int x, int baseline, const char *text) {
    if (!font) return;
    char visible[256];
    int n = 0;
    int mark = -1;
    for (int i = 0; text[i] && n < (int)sizeof(visible) - 1; i++) {
        if (text[i] == '&' && text[i + 1]) {
            i++;
            mark = n;
        }
        visible[n++] = text[i];
    }
    visible[n] = 0;
    XDrawString(dpy, menu, gc, x, baseline, visible, n);
    if (mark >= 0) {
        int before = XTextWidth(font, visible, mark);
        int width = XTextWidth(font, visible + mark, 1);
        if (width < 1) width = 1;
        XDrawLine(dpy, menu, gc, x + before, baseline + 2,
                   x + before + width, baseline + 2);
    }
}

static void x11_draw_menu(Display *dpy, Window menu, GC gc, int w, int h, int hover,
                           XFontStruct *font, unsigned long hover_px,
                           const char *header_left, const char *header_right) {
    int screen = DefaultScreen(dpy);
    XSetForeground(dpy, gc, WhitePixel(dpy, screen));
    XFillRectangle(dpy, menu, gc, 0, 0, (unsigned)w, (unsigned)h);
    for (int i = 0; i < X11_MENU_COUNT; i++) {
        int iy = X11_MENU_PAD + i * X11_MENU_ITEM_H;
        if (i != X11_MENU_HEADER && i == hover) {
            XSetForeground(dpy, gc, hover_px);
            XFillRectangle(dpy, menu, gc, 1, iy, (unsigned)(w - 2), X11_MENU_ITEM_H);
        }
        XSetForeground(dpy, gc, BlackPixel(dpy, screen));
        if (font) {
            const char *label = x11_menu_label(i, header_left);
            x11_draw_menu_text(dpy, menu, gc, font, 10, iy + 19, label);
            const char *right = i == X11_MENU_HEADER ? header_right : X11_MENU_ITEMS[i].shortcut;
            if (right[0]) {
                int sw = XTextWidth(font, right, (int)strlen(right));
                XDrawString(dpy, menu, gc, w - 10 - sw, iy + 19, right, (int)strlen(right));
            }
        }
    }
    XSetForeground(dpy, gc, BlackPixel(dpy, screen));
    const int sep_rows[3] = {X11_MENU_HEADER, X11_MENU_TOMATO, X11_MENU_INSTALL};
    for (int k = 0; k < 3; k++) {
        int sy = X11_MENU_PAD + (sep_rows[k] + 1) * X11_MENU_ITEM_H;
        XDrawLine(dpy, menu, gc, 4, sy, w - 4, sy);
    }
    XFlush(dpy);
}

static int x11_menu_event(int idx) {
    if (idx == X11_MENU_DISTRACTION) return IT_EV_DISTRACTION;
    if (idx == X11_MENU_INTERRUPTION) return IT_EV_INTERRUPTION;
    if (idx == X11_MENU_PAUSE) return IT_EV_PAUSE;
    if (idx == X11_MENU_RESUME) return IT_EV_RESUME;
    if (idx == X11_MENU_IDLE) return IT_EV_IDLE;
    if (idx == X11_MENU_TOMATO) return IT_EV_TOMATO;
    if (idx == X11_MENU_INSTALL) return g_install_state ? IT_EV_UNINSTALL : IT_EV_INSTALL;
    if (idx == X11_MENU_STATUS) return IT_EV_TRAY;
    if (idx == X11_MENU_SHOW_HTML) return IT_EV_SHOW_HTML;
    if (idx == X11_MENU_QUIT) return IT_EV_QUIT;
    return 0;
}

static char x11_menu_mnemonic(int idx) {
    if (idx <= X11_MENU_HEADER || idx >= X11_MENU_COUNT) return 0;
    const char *label = x11_menu_label(idx, "");
    for (int i = 0; label[i]; i++) {
        if (label[i] == '&' && label[i + 1]) {
            char c = label[i + 1];
            if (c >= 'a' && c <= 'z') c = (char)(c - 'a' + 'A');
            return c;
        }
    }
    return 0;
}

static int x11_menu_hit(int root_x, int root_y, int mx, int my, int menu_w) {
    int ix = root_x - mx;
    int iy = root_y - my;
    if (ix < 0 || ix >= menu_w || iy < X11_MENU_PAD) return -1;
    int row = (iy - X11_MENU_PAD) / X11_MENU_ITEM_H;
    if (row <= X11_MENU_HEADER || row >= X11_MENU_COUNT) return -1;
    return row;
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

    char header_left[64];
    char header_right[64];
    build_menu_header(header_left, sizeof(header_left), header_right, sizeof(header_right));
    int menu_w = X11_MENU_W;
    int menu_h = X11_MENU_PAD * 2 + X11_MENU_ITEM_H * X11_MENU_COUNT;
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
    attrs.event_mask = ExposureMask | KeyPressMask | ButtonPressMask | ButtonReleaseMask |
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
    XSync(dpy, False);
    if (XGrabKeyboard(dpy, menu, False, GrabModeAsync, GrabModeAsync, CurrentTime) != GrabSuccess) {
        XSetInputFocus(dpy, menu, RevertToParent, CurrentTime);
    }
    XFlush(dpy);

    int result = 0;
    int hover = -1;
    bool done = false;
    while (!done) {
        XEvent ev;
        XNextEvent(dpy, &ev);
        if (ev.type == Expose && ev.xexpose.window == menu) {
            x11_draw_menu(dpy, menu, gc, menu_w, menu_h, hover, font, hover_px, header_left, header_right);
        } else if (ev.type == MotionNotify) {
            int idx = x11_menu_hit(ev.xmotion.x_root, ev.xmotion.y_root, mx, my, menu_w);
            if (idx != hover) {
                hover = idx;
                x11_draw_menu(dpy, menu, gc, menu_w, menu_h, hover, font, hover_px, header_left, header_right);
            }
        } else if (ev.type == LeaveNotify) {
            if (hover != -1) {
                hover = -1;
                x11_draw_menu(dpy, menu, gc, menu_w, menu_h, hover, font, hover_px, header_left, header_right);
            }
        } else if (ev.type == ButtonPress) {
            if (ev.xbutton.button == Button1) {
                int idx = x11_menu_hit(ev.xbutton.x_root, ev.xbutton.y_root, mx, my, menu_w);
                result = x11_menu_event(idx);
            }
            done = true;
        } else if (ev.type == KeyPress) {
            char keybuf[8];
            KeySym keysym = 0;
            int n = XLookupString(&ev.xkey, keybuf, (int)sizeof(keybuf), &keysym, NULL);
            if (keysym == XK_Escape) {
                done = true;
            } else if (n > 0) {
                char c = keybuf[0];
                if (c >= 'a' && c <= 'z') c = (char)(c - 'a' + 'A');
                for (int i = X11_MENU_HEADER + 1; i < X11_MENU_COUNT; i++) {
                    if (x11_menu_mnemonic(i) == c) {
                        result = x11_menu_event(i);
                        done = true;
                        break;
                    }
                }
            }
        }
    }
    XUngrabKeyboard(dpy, CurrentTime);
    XUngrabPointer(dpy, CurrentTime);
    if (font) XFreeFont(dpy, font);
    XFreeGC(dpy, gc);
    XDestroyWindow(dpy, menu);
    XFlush(dpy);
    return result;
}

static bool x11_tray_size_matches(void) {
    XWindowAttributes wa;
    if (!g_dpy || !g_tray_window) return false;
    if (!XGetWindowAttributes(g_dpy, g_tray_window, &wa)) return false;
    return wa.width == g_tray_mask_w && wa.height == g_tray_mask_h;
}

static int x11_poll_events(void) {
    if (!g_dpy) return pop_event();
    while (XPending(g_dpy) > 0) {
        XEvent ev;
        XNextEvent(g_dpy, &ev);
        if (ev.type == KeyPress) {
            x11_handle_hotkey(ev.xkey.keycode);
        } else if (ev.type == ButtonPress && ev.xbutton.window == g_tray_window) {
            if (ev.xbutton.button == Button1) {
                push_event(IT_EV_TRAY);
            } else if (ev.xbutton.button == Button3) {
                int sel = x11_run_menu(g_dpy);
                if (sel != 0) push_event(sel);
            }
        } else if (ev.type == Expose && ev.xexpose.window == g_tray_window) {
            if (x11_tray_size_matches()) {
                x11_draw_tray();
            } else {
                push_event(IT_EV_TRAY_RESIZE);
            }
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
                if (x11_tray_size_matches()) {
                    x11_draw_tray();
                } else {
                    push_event(IT_EV_TRAY_RESIZE);
                }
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

static int x11_wait_limit_ms(int wait_ms) {
    int limit = wait_ms;
    if (limit < 0 || limit > 3600000) limit = 3600000;
    if ((g_caps & IT_CAP_LOCK) && g_logind_session[0]) {
        time_t now = time(NULL);
        long long ms = (long long)(g_last_lock_poll + 1 - now) * 1000;
        if (ms < 1) ms = 1;
        if (ms < (long long)limit) limit = (int)ms;
    }
    if (g_tray_window && g_tray_sel_atom && g_tray_manager != None && !g_tray_docked) {
        time_t now = time(NULL);
        long long ms = (long long)(g_last_tray_request + 1 - now) * 1000;
        if (ms < 1) ms = 1;
        if (ms < (long long)limit) limit = (int)ms;
    }
    return limit;
}

/* Block until an X11 event arrives or the next timer is due. */
static int x11_wait_events(int64_t timeout_ms) {
    if (!g_dpy) return pop_event();
    int ev = x11_poll_events();
    if (ev != IT_EV_NONE) return ev;
    if (timeout_ms < 0 || timeout_ms > 3600000) timeout_ms = 3600000;
    int wait_ms = x11_wait_limit_ms((int)timeout_ms);
    if (wait_ms <= 0) return IT_EV_NONE;
    struct pollfd pfd;
    pfd.fd = ConnectionNumber(g_dpy);
    pfd.events = POLLIN;
    pfd.revents = 0;
    int r = poll(&pfd, 1, wait_ms);
    if (r > 0) {
        return x11_poll_events();
    }
    return IT_EV_NONE;
}

/* --- Linux install / uninstall ------------------------------------------ */

static bool linux_self_path(char *buf, size_t cap) {
    ssize_t n = readlink("/proc/self/exe", buf, cap - 1);
    if (n <= 0 || (size_t)n >= cap) return false;
    buf[n] = 0;
    const char *deleted = " (deleted)";
    size_t dl = strlen(deleted);
    if ((size_t)n > dl && strcmp(buf + n - dl, deleted) == 0) {
        buf[n - dl] = 0;
    }
    return true;
}

static bool linux_autostart_paths(char *target, size_t target_cap,
                                   char *desktop, size_t desktop_cap) {
    const char *home = getenv("HOME");
    if (!home || !*home) return false;
    int n = snprintf(target, target_cap, "%s/.local/bin/tangent", home);
    if (n <= 0 || (size_t)n >= target_cap) return false;
    const char *config = getenv("XDG_CONFIG_HOME");
    if (config && *config) {
        n = snprintf(desktop, desktop_cap, "%s/autostart/tangent.desktop", config);
    } else {
        n = snprintf(desktop, desktop_cap, "%s/.config/autostart/tangent.desktop", home);
    }
    return n > 0 && (size_t)n < desktop_cap;
}

static bool linux_same_file(const char *a, const char *b) {
    struct stat sa, sb;
    if (stat(a, &sa) == 0 && stat(b, &sb) == 0) {
        return sa.st_dev == sb.st_dev && sa.st_ino == sb.st_ino;
    }
    return strcmp(a, b) == 0;
}

static bool linux_desktop_points_to(const char *desktop, const char *target) {
    FILE *f = fopen(desktop, "rb");
    if (!f) return false;
    char line[4096];
    bool found = false;
    while (fgets(line, sizeof(line), f)) {
        if (strncmp(line, "Exec=", 5) != 0) continue;
        char *value = line + 5;
        size_t len = strlen(value);
        while (len > 0 && (value[len - 1] == '\n' || value[len - 1] == '\r')) {
            value[--len] = 0;
        }
        if (len >= 2 && value[0] == '"' && value[len - 1] == '"') {
            value[len - 1] = 0;
            value++;
        }
        if (strcmp(value, target) == 0) found = true;
    }
    fclose(f);
    return found;
}

static int linux_detect_install_state(void) {
    char self[4096], target[4096], desktop[4096];
    if (!linux_self_path(self, sizeof(self))) return 0;
    if (!linux_autostart_paths(target, sizeof(target), desktop, sizeof(desktop))) return 0;
    if (access(target, F_OK) != 0) return 0;
    if (!linux_desktop_points_to(desktop, target)) return 0;
    return linux_same_file(self, target) ? 1 : 0;
}

static void linux_make_dirs(const char *path) {
    char tmp[4096];
    size_t len = strlen(path);
    if (len == 0 || len >= sizeof(tmp)) return;
    memcpy(tmp, path, len + 1);
    for (size_t i = 1; i < len; i++) {
        if (tmp[i] == '/') {
            tmp[i] = 0;
            (void)mkdir(tmp, 0755);
            tmp[i] = '/';
        }
    }
    (void)mkdir(tmp, 0755);
}

static void linux_make_parent(const char *file_path) {
    char dir[4096];
    size_t len = strlen(file_path);
    if (len == 0 || len >= sizeof(dir)) return;
    memcpy(dir, file_path, len + 1);
    char *slash = strrchr(dir, '/');
    if (!slash || slash == dir) return;
    *slash = 0;
    linux_make_dirs(dir);
}

static bool linux_copy_self(const char *target) {
    int in = open("/proc/self/exe", O_RDONLY);
    if (in < 0) return false;
    char tmp[8192];
    snprintf(tmp, sizeof(tmp), "%s.tmp.%ld", target, (long)getpid());
    int out = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, 0755);
    if (out < 0) {
        close(in);
        return false;
    }
    bool ok = true;
    char buf[65536];
    while (ok) {
        ssize_t r = read(in, buf, sizeof(buf));
        if (r < 0) {
            if (errno == EINTR) continue;
            ok = false;
            break;
        }
        if (r == 0) break;
        ssize_t off = 0;
        while (off < r) {
            ssize_t written = write(out, buf + off, (size_t)(r - off));
            if (written < 0) {
                if (errno == EINTR) continue;
                ok = false;
                break;
            }
            off += written;
        }
    }
    close(in);
    if (ok) {
        (void)fchmod(out, 0755);
        if (close(out) != 0) ok = false;
    } else {
        close(out);
    }
    if (ok && rename(tmp, target) != 0) ok = false;
    if (!ok) (void)unlink(tmp);
    return ok;
}

static bool linux_write_desktop(const char *desktop, const char *target) {
    char tmp[8192];
    snprintf(tmp, sizeof(tmp), "%s.tmp.%ld", desktop, (long)getpid());
    FILE *f = fopen(tmp, "wb");
    if (!f) return false;
    bool quote = strchr(target, ' ') != NULL || strchr(target, '\t') != NULL;
    fprintf(f, "[Desktop Entry]\n");
    fprintf(f, "Type=Application\n");
    fprintf(f, "Name=Tangent\n");
    fprintf(f, "Comment=Track interruptions at work\n");
    if (quote) {
        fprintf(f, "Exec=\"%s\"\n", target);
    } else {
        fprintf(f, "Exec=%s\n", target);
    }
    fprintf(f, "Terminal=false\n");
    fprintf(f, "X-GNOME-Autostart-enabled=true\n");
    bool ok = fflush(f) == 0;
    if (fclose(f) != 0) ok = false;
    if (ok && rename(tmp, desktop) != 0) ok = false;
    if (!ok) (void)unlink(tmp);
    return ok;
}

int32_t it_platform_install_autostart(void) {
    char target[4096], desktop[4096];
    if (!linux_autostart_paths(target, sizeof(target), desktop, sizeof(desktop))) return -1;
    linux_make_parent(target);
    linux_make_parent(desktop);
    if (!linux_copy_self(target)) return -1;
    if (!linux_write_desktop(desktop, target)) return -1;
    g_install_state = 1;
    return 0;
}

int32_t it_platform_uninstall_autostart(void) {
    char target[4096], desktop[4096];
    if (!linux_autostart_paths(target, sizeof(target), desktop, sizeof(desktop))) return -1;
    if (unlink(desktop) != 0 && errno != ENOENT) return -1;
    if (unlink(target) != 0 && errno != ENOENT) {
        fprintf(stderr, "tangent: could not remove %s: %s\n", target, strerror(errno));
    }
    g_install_state = 0;
    return 0;
}

static int32_t linux_init(bool headless) {
    (void)headless;
    g_caps = 0;
    g_install_state = linux_detect_install_state();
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
static bool g_hook_key_down[6];
static HHOOK g_kb_hook = NULL;
static unsigned int g_hook_key_mask = 0;
static int g_caps = 0;
static const UINT WM_IT_TRAY = WM_APP + 1;
static const UINT WIN_HOTKEY_VKS[6] = {'Q', 'W', 'E', 'R', 'D', 'T'};
static const char *const WIN_HOTKEY_NAMES[6] = {
    "Super+Shift+Q", "Super+Shift+W", "Super+Shift+E", "Super+Shift+R",
    "Super+Shift+D", "Super+Shift+T"
};

enum {
    WIN_MENU_STATUS = 101,
    WIN_MENU_SHOW_HTML = 102,
    WIN_MENU_QUIT = 103,
    WIN_MENU_DISTRACTION = 104,
    WIN_MENU_INTERRUPTION = 105,
    WIN_MENU_PAUSE = 106,
    WIN_MENU_RESUME = 107,
    WIN_MENU_IDLE = 108,
    WIN_MENU_INSTALL = 109,
    WIN_MENU_TOMATO = 110
};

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
    else if (state == IT_TRAY_IDLE) bg = 0xFFe8ecf0u;
    else if (state == IT_TRAY_DISTRACTION) bg = 0xFF8e24aau;
    else if (state == IT_TRAY_NOTICE_INSTALL) bg = 0xFF00695cu;
    else if (state == IT_TRAY_NOTICE_UNINSTALL) bg = 0xFF455a64u;
    else if (state == IT_TRAY_NOTICE_ERROR) bg = 0xFFc62828u;
    else if (state == IT_TRAY_TOMATO) bg = 0xFFc62828u;
    else if (state == IT_TRAY_TOMATO_DONE) bg = 0xFF2e7d32u;
    else bg = 0xFF2e7d32u;
    const uint32_t fg = state == IT_TRAY_IDLE ? 0xFF37474fu : 0xFFFFFFFFu;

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
    bool have_mask = (g_tray_mask_w == W && g_tray_mask_h == H);
    for (int y = 0; y < H; y++) {
        for (int x = 0; x < W; x++) {
            bool on = have_mask && g_tray_mask[y * g_tray_mask_w + x] != 0;
            px[y * W + x] = on ? fg : bg;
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
    HICON new_icon = win_make_state_icon(g_tray_state);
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
        case 5: push_event(IT_EV_IDLE); break;
        case 6: push_event(IT_EV_TOMATO); break;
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
                char header_left[64];
                char header_right[64];
                char header[160];
                wchar_t wheader[160];
                build_menu_header(header_left, sizeof(header_left),
                                   header_right, sizeof(header_right));
                if (header_right[0]) {
                    snprintf(header, sizeof(header), "%s\t%s", header_left, header_right);
                } else {
                    snprintf(header, sizeof(header), "%s", header_left);
                }
                MultiByteToWideChar(CP_UTF8, 0, header, -1, wheader, 160);
                AppendMenuW(menu, MF_STRING | MF_DISABLED | MF_GRAYED, 0, wheader);
                AppendMenuW(menu, MF_SEPARATOR, 0, NULL);
                AppendMenuW(menu, MF_STRING, WIN_MENU_DISTRACTION,
                             L"Distraction (&Q)\tSuper+Shift+Q");
                AppendMenuW(menu, MF_STRING, WIN_MENU_INTERRUPTION,
                             L"Interruption (&W)\tSuper+Shift+W");
                AppendMenuW(menu, MF_STRING, WIN_MENU_PAUSE,
                             L"Pause (&E)\tSuper+Shift+E");
                AppendMenuW(menu, MF_STRING, WIN_MENU_RESUME,
                             L"Resume (&R)\tSuper+Shift+R");
                AppendMenuW(menu, MF_STRING, WIN_MENU_IDLE,
                             L"Idle (&D)\tSuper+Shift+D");
                AppendMenuW(menu, MF_STRING, WIN_MENU_TOMATO,
                             g_tomato_active ? L"Stop Tomato (&T)\tSuper+Shift+T"
                                              : L"Start Tomato (&T)\tSuper+Shift+T");
                AppendMenuW(menu, MF_SEPARATOR, 0, NULL);
                AppendMenuW(menu, MF_STRING, WIN_MENU_STATUS, L"&Status");
                AppendMenuW(menu, MF_STRING, WIN_MENU_SHOW_HTML, L"Show &HTML");
                AppendMenuW(menu, MF_STRING, WIN_MENU_INSTALL,
                             g_install_state ? L"Uninstall (&I)" : L"Install (&I)");
                AppendMenuW(menu, MF_SEPARATOR, 0, NULL);
                AppendMenuW(menu, MF_STRING, WIN_MENU_QUIT, L"E&xit");
                POINT pt;
                GetCursorPos(&pt);
                SetForegroundWindow(hwnd);
                SendMessageW(hwnd, WM_CHANGEUISTATE, MAKEWPARAM(UIS_CLEAR, UISF_HIDEACCEL), 0);
                int cmd = TrackPopupMenu(menu,
                                          TPM_RIGHTBUTTON | TPM_RETURNCMD | TPM_NONOTIFY,
                                          pt.x, pt.y, 0, hwnd, NULL);
                PostMessageW(hwnd, WM_NULL, 0, 0);
                DestroyMenu(menu);
                if (cmd == WIN_MENU_DISTRACTION) push_event(IT_EV_DISTRACTION);
                else if (cmd == WIN_MENU_INTERRUPTION) push_event(IT_EV_INTERRUPTION);
                else if (cmd == WIN_MENU_PAUSE) push_event(IT_EV_PAUSE);
                else if (cmd == WIN_MENU_RESUME) push_event(IT_EV_RESUME);
                else if (cmd == WIN_MENU_IDLE) push_event(IT_EV_IDLE);
                else if (cmd == WIN_MENU_TOMATO) push_event(IT_EV_TOMATO);
                else if (cmd == WIN_MENU_INSTALL)
                    push_event(g_install_state ? IT_EV_UNINSTALL : IT_EV_INSTALL);
                else if (cmd == WIN_MENU_STATUS) push_event(IT_EV_TRAY);
                else if (cmd == WIN_MENU_SHOW_HTML) push_event(IT_EV_SHOW_HTML);
                else if (cmd == WIN_MENU_QUIT) push_event(IT_EV_QUIT);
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

static LRESULT CALLBACK win_keyboard_hook(int code, WPARAM wParam, LPARAM lParam) {
    if (code == HC_ACTION) {
        const KBDLLHOOKSTRUCT *key = (const KBDLLHOOKSTRUCT *)lParam;
        for (int i = 0; i < 6; i++) {
            if ((g_hook_key_mask & (1u << i)) == 0 || key->vkCode != WIN_HOTKEY_VKS[i]) {
                continue;
            }
            if (wParam == WM_KEYUP || wParam == WM_SYSKEYUP) {
                g_hook_key_down[i] = false;
                return 1;
            }
            if (wParam == WM_KEYDOWN || wParam == WM_SYSKEYDOWN) {
                bool win = (GetAsyncKeyState(VK_LWIN) & 0x8000) ||
                           (GetAsyncKeyState(VK_RWIN) & 0x8000);
                bool shift = (GetAsyncKeyState(VK_SHIFT) & 0x8000) != 0;
                bool ctrl = (GetAsyncKeyState(VK_CONTROL) & 0x8000) != 0;
                bool alt = (GetAsyncKeyState(VK_MENU) & 0x8000) != 0;
                if (win && shift && !ctrl && !alt) {
                    if (!g_hook_key_down[i]) {
                        g_hook_key_down[i] = true;
                        push_event(HOTKEY_EVENTS[i]);
                    }
                    return 1;
                }
            }
        }
    }
    return CallNextHookEx(g_kb_hook, code, wParam, lParam);
}

/* --- Windows install / uninstall ---------------------------------------- */

static bool win_get_self_path(wchar_t *buf, DWORD cap) {
    DWORD n = GetModuleFileNameW(NULL, buf, cap);
    if (n == 0 || n >= cap) return false;
    buf[n] = 0;
    return true;
}

static bool win_reg_get_install(wchar_t *out, DWORD cap) {
    HKEY key;
    if (RegOpenKeyExW(HKEY_CURRENT_USER,
                       L"Software\\Microsoft\\Windows\\CurrentVersion\\Run",
                       0, KEY_QUERY_VALUE, &key) != ERROR_SUCCESS) {
        return false;
    }
    DWORD type = 0;
    DWORD bytes = cap * sizeof(wchar_t);
    LONG r = RegQueryValueExW(key, L"Tangent", NULL, &type, (LPBYTE)out, &bytes);
    RegCloseKey(key);
    if (r != ERROR_SUCCESS || (type != REG_SZ && type != REG_EXPAND_SZ)) return false;
    DWORD chars = bytes / sizeof(wchar_t);
    if (chars >= cap) chars = cap - 1;
    out[chars] = 0;
    if (out[0] == L'"') {
        size_t len = wcslen(out);
        if (len >= 2 && out[len - 1] == L'"') {
            memmove(out, out + 1, (len - 1) * sizeof(wchar_t));
            out[len - 2] = 0;
        }
    }
    return out[0] != 0;
}

static bool win_reg_set_install(const wchar_t *path) {
    wchar_t quoted[4096];
    _snwprintf(quoted, 4095, L"\"%ls\"", path);
    quoted[4095] = 0;
    HKEY key;
    if (RegCreateKeyExW(HKEY_CURRENT_USER,
                         L"Software\\Microsoft\\Windows\\CurrentVersion\\Run",
                         0, NULL, 0, KEY_SET_VALUE, NULL, &key, NULL) != ERROR_SUCCESS) {
        return false;
    }
    LONG r = RegSetValueExW(key, L"Tangent", 0, REG_SZ, (const BYTE *)quoted,
                             (DWORD)((wcslen(quoted) + 1) * sizeof(wchar_t)));
    RegCloseKey(key);
    return r == ERROR_SUCCESS;
}

static bool win_reg_delete_install(void) {
    HKEY key;
    if (RegOpenKeyExW(HKEY_CURRENT_USER,
                       L"Software\\Microsoft\\Windows\\CurrentVersion\\Run",
                       0, KEY_SET_VALUE, &key) != ERROR_SUCCESS) {
        return true;
    }
    LONG r = RegDeleteValueW(key, L"Tangent");
    RegCloseKey(key);
    return r == ERROR_SUCCESS || r == ERROR_FILE_NOT_FOUND;
}

static int win_detect_install_state(void) {
    wchar_t self[4096], installed[4096];
    if (!win_get_self_path(self, 4096)) return 0;
    if (!win_reg_get_install(installed, 4096)) return 0;
    return _wcsicmp(self, installed) == 0 ? 1 : 0;
}

static bool win_install_dir(wchar_t *dir, size_t cap) {
    wchar_t local[4096];
    DWORD n = GetEnvironmentVariableW(L"LOCALAPPDATA", local, 4096);
    if (n == 0 || n >= 4096) return false;
    _snwprintf(dir, cap - 1, L"%ls\\Programs\\Tangent", local);
    dir[cap - 1] = 0;
    return true;
}

/* Best-effort removal of old tangent*.exe copies in the install directory.
   keep1/keep2 are absolute paths to leave alone (the running exe and the
   active Run target). */
static void win_cleanup_install_dir(const wchar_t *keep1, const wchar_t *keep2) {
    wchar_t dir[4096];
    if (!win_install_dir(dir, 4096)) return;
    wchar_t pattern[4096];
    _snwprintf(pattern, 4095, L"%ls\\tangent*.exe", dir);
    pattern[4095] = 0;
    WIN32_FIND_DATAW fd;
    HANDLE h = FindFirstFileW(pattern, &fd);
    if (h == INVALID_HANDLE_VALUE) return;
    do {
        if (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) continue;
        wchar_t full[4096];
        _snwprintf(full, 4095, L"%ls\\%ls", dir, fd.cFileName);
        full[4095] = 0;
        if ((keep1 && _wcsicmp(full, keep1) == 0) ||
            (keep2 && _wcsicmp(full, keep2) == 0)) {
            continue;
        }
        if (!DeleteFileW(full)) {
            DWORD err = GetLastError();
            if (err != ERROR_FILE_NOT_FOUND && err != ERROR_PATH_NOT_FOUND) {
                (void)MoveFileExW(full, NULL, MOVEFILE_DELAY_UNTIL_REBOOT);
            }
        }
    } while (FindNextFileW(h, &fd));
    FindClose(h);
}

int32_t it_platform_install_autostart(void) {
    wchar_t self[4096];
    if (!win_get_self_path(self, 4096)) return -1;
    wchar_t dir[4096], parent[4096], target[4096];
    if (!win_install_dir(dir, 4096)) return -1;
    wcsncpy(parent, dir, 4095);
    parent[4095] = 0;
    wchar_t *slash = wcsrchr(parent, L'\\');
    if (slash) {
        *slash = 0;
        CreateDirectoryW(parent, NULL);
    }
    CreateDirectoryW(dir, NULL);
    _snwprintf(target, 4095, L"%ls\\tangent.exe", dir);
    target[4095] = 0;
    if (!CopyFileW(self, target, FALSE)) {
        DWORD err = GetLastError();
        _snwprintf(target, 4095, L"%ls\\tangent-%lu.exe", dir,
                    (unsigned long)GetCurrentProcessId());
        target[4095] = 0;
        if (!CopyFileW(self, target, FALSE)) {
            fprintf(stderr, "tangent: could not copy executable (error %lu)\n",
                    (unsigned long)err);
            return -1;
        }
    }
    if (!win_reg_set_install(target)) return -1;
    win_cleanup_install_dir(self, target);
    g_install_state = 1;
    return 0;
}

int32_t it_platform_uninstall_autostart(void) {
    wchar_t installed[4096];
    bool have = win_reg_get_install(installed, 4096);
    if (!win_reg_delete_install()) return -1;
    if (have && DeleteFileW(installed) == 0) {
        DWORD err = GetLastError();
        if (err != ERROR_FILE_NOT_FOUND && err != ERROR_PATH_NOT_FOUND) {
            (void)MoveFileExW(installed, NULL, MOVEFILE_DELAY_UNTIL_REBOOT);
            fprintf(stderr, "tangent: could not remove installed executable (error %lu)\n",
                    (unsigned long)err);
        }
    }
    wchar_t self[4096];
    if (win_get_self_path(self, 4096)) {
        win_cleanup_install_dir(self, NULL);
    }
    g_install_state = 0;
    return 0;
}

static int32_t win_init(bool headless) {
    (void)headless;
    g_caps = 0;
    g_install_state = win_detect_install_state();
    {
        wchar_t self_path[4096], active[4096];
        bool have_self = win_get_self_path(self_path, 4096);
        bool have_active = win_reg_get_install(active, 4096);
        if (have_self) {
            win_cleanup_install_dir(self_path, have_active ? active : NULL);
        }
    }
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

    int registered = 0;
    for (int i = 0; i < 6; i++) {
        if (RegisterHotKey(g_hwnd, i + 1, MOD_WIN | MOD_SHIFT | MOD_NOREPEAT,
                            WIN_HOTKEY_VKS[i])) {
            registered++;
        } else {
            DWORD err = GetLastError();
            g_hook_key_mask |= (1u << i);
            fprintf(stderr, "tangent: could not register %s (error %lu); using keyboard hook\n",
                    WIN_HOTKEY_NAMES[i], (unsigned long)err);
        }
    }
    if (g_hook_key_mask) {
        g_kb_hook = SetWindowsHookExW(WH_KEYBOARD_LL, win_keyboard_hook,
                                       GetModuleHandleW(NULL), 0);
        if (!g_kb_hook) {
            fprintf(stderr, "tangent: could not install keyboard hook (error %lu)\n",
                    (unsigned long)GetLastError());
        }
    }
    if (registered == 6 || (g_hook_key_mask && g_kb_hook)) {
        g_caps |= IT_CAP_HOTKEYS;
    }
    if (WTSRegisterSessionNotification(g_hwnd, NOTIFY_FOR_THIS_SESSION)) {
        g_caps |= IT_CAP_LOCK;
    }
    g_taskbar_created = RegisterWindowMessageW(L"TaskbarCreated");
    return g_caps;
}

static int win_poll_events(void) {
    if (g_hwnd) {
        MSG msg;
        while (PeekMessageW(&msg, NULL, 0, 0, PM_REMOVE)) {
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
    }
    return pop_event();
}

/* Block until a message arrives or the next timer is due. */
static int win_wait_events(int64_t timeout_ms) {
    int ev = win_poll_events();
    if (ev != IT_EV_NONE) return ev;
    if (!g_hwnd) return pop_event();
    if (timeout_ms < 0) timeout_ms = 0;
    if (timeout_ms > 3600000) timeout_ms = 3600000;
    MsgWaitForMultipleObjectsEx(0, NULL, (DWORD)timeout_ms, QS_ALLINPUT,
                                 MWMO_INPUTAVAILABLE);
    return win_poll_events();
}

int32_t it_platform_show_status(it_bytes text) {
    char buf[4096];
    copy_text(text, buf, sizeof(buf));
    if (headless_print(buf)) return 0;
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
    copy_text(text, buf, sizeof(buf));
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
    copy_text(path, buf, sizeof(buf));
    if (headless_print(buf)) return 0;
    wchar_t wpath[4096];
    if (MultiByteToWideChar(CP_UTF8, 0, buf, -1, wpath, 4096) <= 0) return 0;
    HINSTANCE r = ShellExecuteW(NULL, L"open", wpath, NULL, NULL, SW_SHOWNORMAL);
    return ((INT_PTR)r > 32) ? 1 : 0;
}

static void win_shutdown(void) {
    if (g_kb_hook) {
        UnhookWindowsHookEx(g_kb_hook);
        g_kb_hook = NULL;
    }
    g_hook_key_mask = 0;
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
    g_tray_state = IT_TRAY_IDLE;
    g_tomato_active = 0;
    strcpy(g_menu_state, "idle");
    g_menu_since = 0;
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

int32_t it_platform_wait(int64_t timeout_ms) {
    if (g_headless) return pop_event();
#ifdef _WIN32
    return win_wait_events(timeout_ms);
#else
    return x11_wait_events(timeout_ms);
#endif
}

void it_platform_set_menu_status(it_bytes state, int64_t since) {
    copy_text(state, g_menu_state, sizeof(g_menu_state));
    g_menu_since = since;
}

void it_platform_set_tomato_active(bool active) {
    g_tomato_active = active ? 1 : 0;
}

void it_platform_tray_size(int32_t *w, int32_t *h) {
    int width = 22;
    int height = 22;
#ifdef _WIN32
    width = 32;
    height = 32;
#else
    if (g_dpy && g_tray_window) {
        XWindowAttributes wa;
        if (XGetWindowAttributes(g_dpy, g_tray_window, &wa) &&
            wa.width >= 4 && wa.height >= 4) {
            width = wa.width;
            height = wa.height;
        }
    }
#endif
    if (w) *w = width;
    if (h) *h = height;
}

int32_t it_platform_set_tray_mask(int32_t state, int32_t w, int32_t h, it_bytes mask) {
    if (state < IT_TRAY_WORKING || state > IT_TRAY_TOMATO_DONE) return 0;
    if (w < 1 || h < 1 || w > IT_TRAY_MASK_MAX || h > IT_TRAY_MASK_MAX) return 0;
    if (mask.len < (int64_t)w * (int64_t)h) return 0;
    g_tray_state = (int)state;
    g_tray_mask_w = (int)w;
    g_tray_mask_h = (int)h;
    memcpy(g_tray_mask, mask.data, (size_t)w * (size_t)h);
#ifdef _WIN32
    win_update_tray_icon();
#else
    x11_draw_tray();
#endif
    return 1;
}

/* Test hook: queue an event as the native event source would. */
void it_platform_inject_event(int32_t ev) {
    push_event((int)ev);
}
