/* Windows x64 test driver. Stop at the last publication rename, deliver a
 * real console event, then let the build complete its own rollback. */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <tlhelp32.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

#define CONTROL_BREAK_EXCEPTION ((DWORD)0x40010008)

static PROCESS_INFORMATION child;
static const DWORD timeout_ms = 90000;

static void fail(const char *operation)
{
    DWORD error = GetLastError();
    if (child.hProcess)
        TerminateProcess(child.hProcess, 1);
    fprintf(stderr, "archive cancellation: %s (Win32 error %lu)\n",
            operation, error);
    exit(1);
}

static DWORD64 remote_rename_address(void)
{
    FARPROC rename = GetProcAddress(GetModuleHandleW(L"kernel32.dll"), "MoveFileExA");
    HMODULE module;
    wchar_t path[MAX_PATH];
    if (!rename || !GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS |
                                      GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                                      (LPCWSTR)rename, &module) ||
        !GetModuleFileNameW(module, path, MAX_PATH))
        fail("resolve local MoveFileExA");
    const wchar_t *name = wcsrchr(path, L'\\');
    name = name ? name + 1 : path;
    HANDLE snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPMODULE, child.dwProcessId);
    if (snapshot == INVALID_HANDLE_VALUE)
        fail("snapshot compiler modules");
    MODULEENTRY32W entry = { .dwSize = sizeof(entry) };
    DWORD64 address = 0;
    for (BOOL have = Module32FirstW(snapshot, &entry); have;
         have = Module32NextW(snapshot, &entry)) {
        if (_wcsicmp(entry.szModule, name) == 0) {
            address = (DWORD64)entry.modBaseAddr + ((DWORD64)rename - (DWORD64)module);
            break;
        }
    }
    CloseHandle(snapshot);
    if (!address)
        fail("find MoveFileExA module in compiler");
    return address;
}

static BOOL is_publication_rename(DWORD64 address)
{
    /* Read through the path terminator only, including across page boundaries. */
    char path[4096];
    size_t size = 0;
    for (; size < sizeof(path); ++size) {
        if (!ReadProcessMemory(child.hProcess, (LPCVOID)(address + size),
                               &path[size], 1, NULL))
            fail("read MoveFileExA source path");
        if (!path[size])
            break;
        if (path[size] == '\\')
            path[size] = '/';
    }
    if (size == sizeof(path))
        fail("unterminated MoveFileExA source path");

    char *file = strrchr(path, '/');
    if (!file || strcmp(file, "/f.runtime-inputs"))
        return FALSE;
    *file = '\0';
    const char *parent = strrchr(path, '/');
    if (!parent || strncmp(parent, "/.t", 3))
        return FALSE;
    const char *number = parent + 3;
    size_t digits = strspn(number, "0123456789");
    return digits > 0 && number[digits] == '\0';
}

static DWORD cancel_at_publication(void)
{
    DWORD64 rename_address = 0;
    BOOL sent = FALSE;
    BOOL callback_finished = FALSE;
    DWORD control_thread = 0;
    ULONGLONG deadline = GetTickCount64() + timeout_ms;
    for (;;) {
        ULONGLONG now = GetTickCount64();
        DEBUG_EVENT event;
        if (now >= deadline || !WaitForDebugEvent(&event, (DWORD)(deadline - now)))
            fail("wait for publication rename, console callback, or compiler exit");

        DWORD continuation = DBG_CONTINUE;
        BOOL signal = FALSE;
        BOOL resume = FALSE;
        switch (event.dwDebugEventCode) {
        case CREATE_PROCESS_DEBUG_EVENT:
            if (event.u.CreateProcessInfo.hFile)
                CloseHandle(event.u.CreateProcessInfo.hFile);
            break;
        case LOAD_DLL_DEBUG_EVENT:
            if (event.u.LoadDll.hFile)
                CloseHandle(event.u.LoadDll.hFile);
            break;
        case EXCEPTION_DEBUG_EVENT: {
            DWORD code = event.u.Exception.ExceptionRecord.ExceptionCode;
            DWORD64 address = (DWORD64)event.u.Exception.ExceptionRecord.ExceptionAddress;
            continuation = DBG_EXCEPTION_NOT_HANDLED;
            if (code == EXCEPTION_BREAKPOINT && !rename_address) {
                rename_address = remote_rename_address();
                CONTEXT context = { .ContextFlags = CONTEXT_DEBUG_REGISTERS };
                if (!GetThreadContext(child.hThread, &context))
                    fail("get initial compiler context");
                context.Dr0 = rename_address;
                context.Dr7 = 1; /* Local instruction breakpoint on DR0. */
                if (!SetThreadContext(child.hThread, &context))
                    fail("break on MoveFileExA");
                continuation = DBG_CONTINUE;
            } else if (code == EXCEPTION_SINGLE_STEP && address == rename_address &&
                       event.dwThreadId == child.dwThreadId && !sent) {
                CONTEXT context = { .ContextFlags = CONTEXT_CONTROL |
                                                   CONTEXT_INTEGER | CONTEXT_DEBUG_REGISTERS };
                if (!GetThreadContext(child.hThread, &context))
                    fail("get MoveFileExA arguments");
                signal = is_publication_rename(context.Rcx);
                context.Dr6 = 0;
                context.EFlags |= 0x10000; /* Resume past this instruction breakpoint. */
                if (signal)
                    context.Dr7 = 0;
                if (!SetThreadContext(child.hThread, &context))
                    fail("resume MoveFileExA");
                if (signal && SuspendThread(child.hThread) != 0)
                    fail("hold publisher at staged fingerprint rename");
                continuation = DBG_CONTINUE;
            } else if (sent && code == CONTROL_BREAK_EXCEPTION &&
                       event.u.Exception.dwFirstChance) {
                /* Pass the event through to the compiler's real console handler.
                 * The event thread's exit is the acknowledgement. */
                control_thread = event.dwThreadId;
            }
            break;
        }
        case EXIT_THREAD_DEBUG_EVENT:
            resume = event.dwThreadId == control_thread;
            break;
        case EXIT_PROCESS_DEBUG_EVENT:
            if (!ContinueDebugEvent(event.dwProcessId, event.dwThreadId, continuation))
                fail("continue compiler exit");
            if (!callback_finished || event.u.ExitProcess.dwExitCode != 130) {
                fprintf(stderr, "compiler exit %lu, Ctrl+Break sent %d, callback finished %d\n",
                        event.u.ExitProcess.dwExitCode, sent, callback_finished);
                fail("expected graceful cancellation at publication");
            }
            return event.u.ExitProcess.dwExitCode;
        }
        if (!ContinueDebugEvent(event.dwProcessId, event.dwThreadId, continuation))
            fail("continue compiler debug event");
        if (signal) {
            /* The nonzero group ID limits delivery to the compiler's group. */
            if (!GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT, child.dwProcessId))
                fail("send Ctrl+Break to compiler process group");
            sent = TRUE;
        }
        if (resume) {
            if (ResumeThread(child.hThread) != 1)
                fail("release publisher after Ctrl+Break handler");
            callback_finished = TRUE;
        }
    }
}

static HANDLE inherit_output(DWORD stream)
{
    HANDLE output;
    HANDLE process = GetCurrentProcess();
    if (!DuplicateHandle(process, GetStdHandle(stream), process, &output,
                         0, TRUE, DUPLICATE_SAME_ACCESS))
        fail("inherit redirected compiler output");
    return output;
}

int wmain(int argc, wchar_t **argv)
{
    if (argc != 4 || (wcscmp(argv[1], L"cancel") && wcscmp(argv[1], L"detached") &&
                      wcscmp(argv[1], L"attached")))
        fail("usage: archive-cancel-windows cancel|detached|attached compiler manifest");
    BOOL cancel = wcscmp(argv[1], L"cancel") == 0;
    BOOL detached = wcscmp(argv[1], L"detached") == 0;
    wchar_t command[32768];
    if (swprintf(command, sizeof(command) / sizeof(*command),
                 L"\"%ls\" build --manifest-path \"%ls\" --target windows-x86_64 "
                 L"--no-prebuilt-stdlib --opt-level 0 --message-format json",
                 argv[2], argv[3]) < 0)
        fail("format compiler command line");

    STARTUPINFOW startup = { .cb = sizeof(startup), .dwFlags = STARTF_USESTDHANDLES };
    startup.hStdOutput = inherit_output(STD_OUTPUT_HANDLE);
    startup.hStdError = inherit_output(STD_ERROR_HANDLE);
    SECURITY_ATTRIBUTES inheritable = { .nLength = sizeof(inheritable), .bInheritHandle = TRUE };
    startup.hStdInput = CreateFileW(L"NUL", GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE,
                                   &inheritable, OPEN_EXISTING, 0, NULL);
    if (startup.hStdInput == INVALID_HANDLE_VALUE)
        fail("open compiler stdin");
    if (!detached && (!FreeConsole() || !AllocConsole()))
        fail("allocate a private console for the fixture");
    DWORD flags = 0;
    if (cancel)
        flags = DEBUG_ONLY_THIS_PROCESS | CREATE_NEW_PROCESS_GROUP;
    if (detached)
        flags = DETACHED_PROCESS;
    if (!CreateProcessW(argv[2], command, NULL, NULL, TRUE, flags,
                        NULL, NULL, &startup, &child))
        fail("start compiler");
    CloseHandle(startup.hStdInput);
    CloseHandle(startup.hStdOutput);
    CloseHandle(startup.hStdError);

    DWORD status = 0;
    if (cancel) {
        status = cancel_at_publication();
    } else if (WaitForSingleObject(child.hProcess, timeout_ms) != WAIT_OBJECT_0 ||
               !GetExitCodeProcess(child.hProcess, &status)) {
        fail("wait for compiler");
    }
    CloseHandle(child.hThread);
    CloseHandle(child.hProcess);
    return (int)status;
}
