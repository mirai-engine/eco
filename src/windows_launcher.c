// Eco.exe of the Windows release: the one program at the top of its folder. It starts
// app\eco-tray.exe, which has the rest of Eco beside it.
#include <windows.h>
#include <wchar.h>

static wchar_t path[32768], command[32768];

// What follows the program in the command line, as it was written.
static const wchar_t *arguments(void) {
    const wchar_t *at = GetCommandLineW();
    int quoted = 0;
    for (; *at && (quoted || (*at != L' ' && *at != L'\t')); at++) if (*at == L'"') quoted = !quoted;
    return at;
}

static int fail(const wchar_t *text) {
    MessageBoxW(NULL, text, L"Eco", MB_OK | MB_ICONERROR | MB_SETFOREGROUND);
    return 1;
}

int WINAPI wWinMain(HINSTANCE instance, HINSTANCE previous, PWSTR line, int show) {
    (void)instance; (void)previous; (void)line; (void)show;
    DWORD length = GetModuleFileNameW(NULL, path, ARRAYSIZE(path));
    wchar_t *name = length && length < ARRAYSIZE(path) ? wcsrchr(path, L'\\') : NULL;
    static const wchar_t tray[] = L"app\\eco-tray.exe";
    if (!name || (size_t)(name + 1 - path) + ARRAYSIZE(tray) > ARRAYSIZE(path)) return fail(L"Eco cannot find its folder.");
    wcscpy(name + 1, tray);
    // Explorer runs a program inside a ZIP from a temporary folder, without the files beside it.
    if (GetFileAttributesW(path) == INVALID_FILE_ATTRIBUTES)
        return fail(L"The app folder is missing next to Eco.exe.\n\n"
                    L"If you opened Eco from the ZIP, extract the whole ZIP first (right-click it, "
                    L"Extract All) and open Eco.exe in the extracted folder.");
    if (_snwprintf(command, ARRAYSIZE(command) - 1, L"\"%ls\"%ls", path, arguments()) < 0)
        return fail(L"The command line is too long.");
    STARTUPINFOW startup = {.cb = sizeof startup};
    PROCESS_INFORMATION process;
    if (!CreateProcessW(path, command, NULL, NULL, FALSE, 0, NULL, NULL, &startup, &process))
        return fail(L"Eco could not start. Extract the ZIP again into a new folder.");
    AllowSetForegroundWindow(process.dwProcessId);
    CloseHandle(process.hThread);
    CloseHandle(process.hProcess);
    return 0;
}
