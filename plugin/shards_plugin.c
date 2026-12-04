/*
 * SHARDS.dll - RED4ext plugin that runs the SHARDS music engine inside Cyberpunk 2077.
 *
 * No separate program and no startup shortcut: when the game starts, RED4ext loads this plugin,
 * which starts the Python runtime bundled next to it (runtime/) on a background thread and runs
 * engine/shards_boot.py. When the game closes, everything closes with it.
 *
 * Does not touch game memory, so it is runtime-independent (works on any game patch).
 *
 * Build (MSYS2 UCRT64 gcc):
 *   gcc -O2 -shared -s -static-libgcc -o SHARDS.dll shards_plugin.c -Wl,--kill-at
 */
#include <windows.h>
#include <stdint.h>
#include <stdio.h>
#include <wchar.h>

/* ---- RED4ext v1 API (layouts from RED4ext.SDK include/RED4ext/Api/v1) ---- */
typedef struct { uint32_t type; uint32_t number; } PrereleaseInfo;
typedef struct { uint8_t major; uint16_t minor; uint32_t patch; PrereleaseInfo prerelease; } SemVer;
typedef struct { uint16_t major, minor, build, revision; } FileVer;
typedef struct {
    SemVer sdk;
    const wchar_t *name;
    const wchar_t *author;
    SemVer version;
    FileVer runtime;
} PluginInfo;

#define API_VERSION_1 1u
enum { REASON_LOAD = 0, REASON_UNLOAD = 1 };

/* ---- embedded Python (resolved at runtime from runtime/python313.dll) ---- */
typedef void (*Py_InitializeEx_t)(int);
typedef int (*PyRun_SimpleString_t)(const char *);

static wchar_t g_dir[MAX_PATH];      /* ...\red4ext\plugins\SHARDS */
static HANDLE g_thread;

static void note(const char *fmt, ...)
{
    wchar_t path[MAX_PATH + 64];
    DWORD n = GetEnvironmentVariableW(L"LOCALAPPDATA", path, MAX_PATH);
    if (!n || n >= MAX_PATH) return;
    wcscat(path, L"\\SHARDS");
    CreateDirectoryW(path, NULL);
    wcscat(path, L"\\plugin.log");
    FILE *f = _wfopen(path, L"a");
    if (!f) return;
    SYSTEMTIME t;
    GetLocalTime(&t);
    fprintf(f, "%04d-%02d-%02d %02d:%02d:%02d ", t.wYear, t.wMonth, t.wDay, t.wHour, t.wMinute, t.wSecond);
    va_list ap;
    va_start(ap, fmt);
    vfprintf(f, fmt, ap);
    va_end(ap);
    fputc('\n', f);
    fclose(f);
}

/* Python source line:  sys.path.insert(0, "<engine dir>")  with the path as \uXXXX escapes,
 * so any characters in the install path are safe. */
static char *build_script(void)
{
    static const char head[] =
        "import sys\n"
        "sys.path.insert(0, \"";
    static const char tail[] =
        "\")\n"
        "import shards_boot\n"
        "shards_boot.run()\n";
    wchar_t eng[MAX_PATH + 16];
    swprintf(eng, MAX_PATH + 16, L"%ls\\engine", g_dir);
    size_t len = wcslen(eng);
    char *s = (char *)malloc(sizeof head + len * 6 + sizeof tail + 1);
    if (!s) return NULL;
    char *p = s;
    memcpy(p, head, sizeof head - 1);
    p += sizeof head - 1;
    for (size_t i = 0; i < len; i++) p += sprintf(p, "\\u%04x", (unsigned)eng[i]);
    memcpy(p, tail, sizeof tail);
    return s;
}

static DWORD WINAPI engine_thread(LPVOID unused)
{
    (void)unused;
    wchar_t py[MAX_PATH + 64];
    swprintf(py, MAX_PATH + 64, L"%ls\\runtime\\python313.dll", g_dir);
    HMODULE h = LoadLibraryExW(py, NULL, LOAD_WITH_ALTERED_SEARCH_PATH);
    if (!h) {
        note("could not load the bundled Python runtime (error %lu)", GetLastError());
        return 1;
    }
    Py_InitializeEx_t init = (Py_InitializeEx_t)GetProcAddress(h, "Py_InitializeEx");
    PyRun_SimpleString_t run = (PyRun_SimpleString_t)GetProcAddress(h, "PyRun_SimpleString");
    if (!init || !run) {
        note("bundled Python runtime is missing entry points");
        return 1;
    }
    char *script = build_script();
    if (!script) return 1;
    note("starting music engine");
    init(0);                 /* 0 = leave the game's signal handling alone */
    int rc = run(script);    /* runs until the game exits */
    note("music engine stopped (code %d) - details in engine_output.txt", rc);
    free(script);
    return 0;
}

__declspec(dllexport) uint32_t Supports(void)
{
    return API_VERSION_1;
}

__declspec(dllexport) void Query(PluginInfo *info)
{
    info->sdk = (SemVer){1, 0, 0, {0, 0}};
    info->name = L"SHARDS";
    info->author = L"humbe";
    info->version = (SemVer){1, 0, 0, {0, 0}};
    info->runtime = (FileVer){0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF};   /* any game version */
}

__declspec(dllexport) int Main(HMODULE handle, uint8_t reason, const void *sdk)
{
    (void)sdk;
    if (reason == REASON_LOAD) {
        wchar_t self[MAX_PATH];
        DWORD n = GetModuleFileNameW(handle, self, MAX_PATH);
        if (!n || n >= MAX_PATH) return 0;
        wchar_t *slash = wcsrchr(self, L'\\');
        if (!slash) return 0;
        *slash = 0;
        wcscpy(g_dir, self);
        g_thread = CreateThread(NULL, 0, engine_thread, NULL, 0, NULL);
        if (!g_thread) {
            note("could not start the engine thread (error %lu)", GetLastError());
            return 0;
        }
        SetThreadPriority(g_thread, THREAD_PRIORITY_BELOW_NORMAL);
    }
    /* On unload (game shutdown) nothing to do: the process is ending and the
     * kill-on-close job ends ffmpeg with it. */
    return 1;
}
