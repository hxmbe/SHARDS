/* Offline test: loads SHARDS.dll exactly like RED4ext does (Supports -> Query -> Main(Load)),
 * keeps the "game" alive for N seconds, then exits like the game would.
 *   test_host.exe <path to SHARDS.dll> <seconds> <fake LOCALAPPDATA dir>
 */
#include <windows.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

typedef struct { uint32_t type, number; } Pre;
typedef struct { uint8_t major; uint16_t minor; uint32_t patch; Pre prerelease; } SemVer;
typedef struct { uint16_t major, minor, build, revision; } FileVer;
typedef struct { SemVer sdk; const wchar_t *name; const wchar_t *author; SemVer version; FileVer runtime; } PluginInfo;

int wmain(int argc, wchar_t **argv)
{
    if (argc < 4) return 2;
    _wputenv_s(L"LOCALAPPDATA", argv[3]);
    HMODULE h = LoadLibraryExW(argv[1], NULL, LOAD_WITH_ALTERED_SEARCH_PATH);
    if (!h) { printf("LOAD FAIL %lu\n", GetLastError()); return 1; }
    uint32_t (*sup)(void) = (void *)GetProcAddress(h, "Supports");
    void (*qry)(PluginInfo *) = (void *)GetProcAddress(h, "Query");
    int (*mn)(HMODULE, uint8_t, const void *) = (void *)GetProcAddress(h, "Main");
    if (!sup || !qry || !mn) { printf("MISSING EXPORT\n"); return 1; }
    PluginInfo info = {0};
    qry(&info);
    printf("Supports=%u name=%ls author=%ls sdk=%u.%u.%u ver=%u.%u.%u runtime=%04x.%04x.%04x.%04x sizeof=%zu\n",
           sup(), info.name, info.author, info.sdk.major, info.sdk.minor, info.sdk.patch,
           info.version.major, info.version.minor, info.version.patch,
           info.runtime.major, info.runtime.minor, info.runtime.build, info.runtime.revision, sizeof(PluginInfo));
    int ok = mn(h, 0, NULL);
    printf("Main(Load)=%d\n", ok);
    fflush(stdout);
    Sleep((DWORD)_wtoi(argv[2]) * 1000);
    mn(h, 1, NULL);
    printf("exiting like the game\n");
    fflush(stdout);
    ExitProcess(0);
}
