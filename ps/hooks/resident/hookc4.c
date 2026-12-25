/*
  hookc4.c - resident hook client, v4 (2026-11-25, codai PoC). Supersedes hookc3.c.

  v3's deadline used overlapped I/O. That is the wrong mode here: server4.ps1 creates its pipe with
  PipeOptions::None (a blocking instance), and against a blocking server the overlapped client produced
  `reply body incomplete` on the client and `write failed: Pipe is broken.` on the server - while the
  request itself had already run in 294 ms (server.log, 2026-11-25). So v4 goes back to the plain
  synchronous handle that v2 used, and keeps the deadline with a WATCHDOG THREAD: after the budget it
  closes the handle, which aborts whatever synchronous read/write is blocked, and the main path then
  falls back. Same guarantee ("a hook never hangs"), one mechanism PC users actually document.

  Fallback on ANY failure to get a complete reply - no server, handle not openable, write/read aborted
  or short, deadline hit - because a hook that cannot reach its server must never become a skipped
  guard. The fallback is byte-for-byte what runs today:
      powershell.exe -NoProfile -ExecutionPolicy Bypass -File <guard.ps1> < <same payload>
  If the server ran the request and only the reply was lost, the guard runs a second time; it reads
  stdin and decides, so the second run is idempotent and the harness still gets the verdict.

  Usage: hookc4.exe [guard.ps1] [pipeName]      (both optional; pipe may be bare or \\.\pipe\<name>)

  The guard is OPTIONAL because the installed entry is a bare "command": "<...>\hookc.exe" (a plain
  path, no arguments), and a client that refuses to run without one would make EVERY hook invocation
  produce nothing - both guards skipped, which is the exact failure this whole design exists to
  prevent. Defaulting here also means the install does not depend on whether the harness forwards
  arguments into the command string, which is not a thing to bet the guards on.

  POST MODE (2026-12-05). The same binary installed as `hookc-post.exe` serves postToolUse: default guard
  hook-post.ps1, default pipe codai-hookc-post. The mode comes from the EXE NAME for the same reason the
  guard is optional above (the registration is a bare path). Measured before this: VS Code launched THREE
  `powershell.exe` post hooks on EVERY tool call (big-output-nudge, post-create-format, post-edit-verify),
  4-14 s per call under load, while ~95 % of the calls were ones every script exits on at once (a read,
  a search, a short terminal). The client now answers those itself, in C, with no output: a post hook
  only reports (additionalContext), it never blocks, so skipping one is never a lost protection. It
  forwards a call ONLY when a script could act on it - an edit tool (the union of the post scripts'
  name regexes), a terminal-like tool whose payload is big enough to trip the big-output nudge, or a
  payload whose tool name it cannot read (conservative).
*/
#include <windows.h>
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

static HANDLE          g_pipe = INVALID_HANDLE_VALUE;
static HANDLE          g_stop = NULL;
static HANDLE          g_main = NULL;
static DWORD           g_budget = 6000;
static volatile LONG   g_aborted = 0;
static int             g_post = 0;

/* INFRASTRUCTURE ERRORS FAIL OPEN (2026-12-25, coordinator ba444d3f). The Copilot app runtime (copilot
   1.0.57+: "preToolUse hook errors now deny the tool call instead of silently allowing execution") turns a
   hook's ERROR exit into a DENY. hookc used to return 3 on its own infrastructure errors, a crashed classic
   guard came back as powershell's 1, and the resident answered a crashed script with 2 - the deny code. In
   VS Code every one of those was a non-blocking error and the tool ran; registered for app sessions they
   would deny every tool call of every session at once after one broken install. So: only the guard's own
   answers pass - 0 (allow, or a JSON decision on stdout) and 2 (its deny). Anything else is exit 0, a
   stderr warning and ONE journal line `hook-infra-error` (agentq's journal, its own mutex), so a broken
   install shows up instead of silently disabling the guard. */
static void json_escape(const char* s, char* dst, size_t cap) {
    size_t o = 0;
    for (; *s && o + 7 < cap; s++) {
        unsigned char c = (unsigned char)*s;
        if (c == '"' || c == '\\') { dst[o++] = '\\'; dst[o++] = (char)c; }
        else if (c < 0x20) { int k = _snprintf(dst + o, cap - o, "\\u%04x", c); if (k > 0) o += (size_t)k; }
        else dst[o++] = (char)c;
    }
    dst[o] = 0;
}
static void journal_infra(const char* why) {
    wchar_t home[MAX_PATH], path[MAX_PATH + 32], mname[MAX_PATH + 64];
    int custom = 0;
    DWORD n = GetEnvironmentVariableW(L"AGENTQ_HOME", home, MAX_PATH);
    if (n > 0 && n < MAX_PATH) custom = 1;
    else {
        DWORD m = GetEnvironmentVariableW(L"USERPROFILE", home, MAX_PATH);
        if (m == 0 || m + 14 >= MAX_PATH) return;      /* nowhere to write: the stderr line is the record */
        wcscat(home, L"\\.codai\\coord");
    }
    _snwprintf(path, MAX_PATH + 32, L"%ls\\journal.jsonl", home);
    path[MAX_PATH + 31] = 0;
    /* agentq's journal mutex: Global\agentq-journal, plus '-' + AGENTQ_HOME lowercased with every
       character outside [a-z0-9] as '_' when AGENTQ_HOME is set (agentq.ps1 Write-Journal). */
    wcscpy(mname, L"Global\\agentq-journal");
    if (custom) {
        size_t k = wcslen(mname);
        mname[k++] = L'-';
        for (const wchar_t* c = home; *c && k + 1 < MAX_PATH + 64; c++) {
            wchar_t ch = *c;
            if (ch >= L'A' && ch <= L'Z') ch = (wchar_t)(ch - L'A' + L'a');
            mname[k++] = ((ch >= L'a' && ch <= L'z') || (ch >= L'0' && ch <= L'9')) ? ch : L'_';
        }
        mname[k] = 0;
    }
    char esc[1024];
    json_escape(why, esc, sizeof esc);
    SYSTEMTIME st; GetSystemTime(&st);
    char line[1400];
    int len = _snprintf(line, sizeof line,
        "{\"ts\":\"%04u-%02u-%02uT%02u:%02u:%02u.%03uZ\",\"event\":\"hook-infra-error\",\"source\":\"hookc\",\"hook\":\"%s\",\"why\":\"%s\",\"pid\":%lu}\n",
        st.wYear, st.wMonth, st.wDay, st.wHour, st.wMinute, st.wSecond, st.wMilliseconds,
        g_post ? "postToolUse" : "preToolUse", esc, (unsigned long)GetCurrentProcessId());
    if (len <= 0 || (size_t)len >= sizeof line) return;
    HANDLE mx = CreateMutexW(NULL, FALSE, mname);
    DWORD w = mx ? WaitForSingleObject(mx, 2000) : WAIT_FAILED;
    HANDLE f = CreateFileW(path, FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL,
                           OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (f != INVALID_HANDLE_VALUE) { DWORD put = 0; WriteFile(f, line, (DWORD)len, &put, NULL); CloseHandle(f); }
    if (mx) { if (w == WAIT_OBJECT_0 || w == WAIT_ABANDONED) ReleaseMutex(mx); CloseHandle(mx); }
}
static int infra_fail_open(const char* why) {
    fprintf(stderr, "hookc: infrastructure error: %s - FAILING OPEN, this tool call is NOT guarded (journal: hook-infra-error)\n", why);
    fflush(stderr);
    journal_infra(why);
    return 0;
}
static int infra_fail_open_w(const char* what, const wchar_t* p) {
    char u8[MAX_PATH * 3 + 1];
    if (WideCharToMultiByte(CP_UTF8, 0, p, -1, u8, (int)sizeof u8, NULL, NULL) <= 0) u8[0] = 0;
    char why[MAX_PATH * 3 + 64];
    _snprintf(why, sizeof why, "%s: %s", what, u8);
    why[sizeof why - 1] = 0;
    return infra_fail_open(why);
}
/* 0 and 2 are the guard's own answers; anything else is a host that did not decide. */
static int decided(int rc) { return rc == 0 || rc == 2; }
static int decision_or_fail_open(int rc) {
    if (decided(rc)) return rc;
    char why[128];
    _snprintf(why, sizeof why, "the guard host exited %d without a decision (a crash or a broken install)", rc);
    why[sizeof why - 1] = 0;
    return infra_fail_open(why);
}

static int  fallback(const wchar_t* guard, const unsigned char* payload, size_t len, const char* why);
static void note_err(const char* what, DWORD err) {
    fprintf(stderr, "hookc: %s (win32 %lu) - falling back\n", what, (unsigned long)err); fflush(stderr);
}
static void note(const char* what) {
    if (what) { fprintf(stderr, "hookc: %s - falling back\n", what); fflush(stderr); }
}

static DWORD pipe_timeout_ms(void) {
    char v[32];
    DWORD n = GetEnvironmentVariableA("HOOKC_TIMEOUT_MS", v, sizeof v);
    if (n > 0 && n < sizeof v) { long t = strtol(v, NULL, 10); if (t > 0) return (DWORD)t; }
    return 6000;
}

static void full_pipe_name(const wchar_t* in, wchar_t* out, size_t cch) {
    if (_wcsnicmp(in, L"\\\\", 2) == 0) { _snwprintf(out, cch, L"%ls", in); return; }
    while (*in == L'\\' || *in == L'/') in++;
    _snwprintf(out, cch, L"\\\\.\\pipe\\%ls", in);
}

/* watchdog: after the budget, cancels the transfer the main thread is blocked in and closes the pipe.
   Closing the handle alone is NOT enough for a synchronous ReadFile/WriteFile on a pipe - the call
   stays blocked until the peer acts (measured 2026-11-25: against a server that never answered the
   client waited the PEER's 30 s, not its own 6 s budget). CancelSynchronousIo is the documented way
   to abort a blocked synchronous I/O in another thread. */
static DWORD WINAPI watchdog(LPVOID) {
    if (WaitForSingleObject(g_stop, g_budget) == WAIT_TIMEOUT) {
        InterlockedExchange(&g_aborted, 1);
        if (g_main) CancelSynchronousIo(g_main);
        HANDLE h = g_pipe;
        if (h != INVALID_HANDLE_VALUE) CloseHandle(h);   /* aborts the pending read/write */
    }
    return 0;
}

/* synchronous transfer with a retry on short reads; FALSE means "did not get the bytes" */
static BOOL read_all(HANDLE h, void* dst, DWORD total) {
    DWORD have = 0;
    while (have < total) {
        DWORD got = 0;
        if (!ReadFile(h, (char*)dst + have, total - have, &got, NULL) || got == 0) return FALSE;
        have += got;
    }
    return TRUE;
}
static BOOL write_all(HANDLE h, const void* src, DWORD total) {
    DWORD have = 0;
    while (have < total) {
        DWORD put = 0;
        if (!WriteFile(h, (const char*)src + have, total - have, &put, NULL) || put == 0) return FALSE;
        have += put;
    }
    return TRUE;
}

/* the classic path, verbatim; the buffered payload is handed over through a temp file */
static int fallback(const wchar_t* guard, const unsigned char* payload, size_t len, const char* why) {
    note(why);
    /* A missing guard must be LOUD: "no decision" and "allow" look the same to the harness, so
       failing silently here would quietly disable every guard. Loud, journalled, and OPEN (see above). */
    if (GetFileAttributesW(guard) == INVALID_FILE_ATTRIBUTES) {
        fwprintf(stderr, L"hookc: guard not found: %ls\n", guard); fflush(stderr);
        return infra_fail_open_w("guard not found", guard);
    }
    wchar_t tmpPath[MAX_PATH], tmpFile[MAX_PATH];
    DWORD n = GetTempPathW(MAX_PATH, tmpPath);
    if (n == 0 || n > MAX_PATH) return infra_fail_open("no temp path");
    if (GetTempFileNameW(tmpPath, L"hkc", 0, tmpFile) == 0) return infra_fail_open("no temp file");
    HANDLE h = CreateFileW(tmpFile, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_TEMPORARY, NULL);
    if (h == INVALID_HANDLE_VALUE) return infra_fail_open("temp file not writable");
    DWORD put = 0;
    WriteFile(h, payload, (DWORD)len, &put, NULL);
    CloseHandle(h);

    wchar_t cmd[32768];
    _snwprintf(cmd, 32768, L"powershell.exe -NoProfile -ExecutionPolicy Bypass -File \"%ls\" < \"%ls\"", guard, tmpFile);
    int rc = _wsystem(cmd);
    DeleteFileW(tmpFile);
    return rc;
}

/* post mode: is this exe (or the explicit guard) the postToolUse one? */
static int is_post_mode(int argc, wchar_t** argv) {
    wchar_t self[MAX_PATH * 2];
    const wchar_t* name = NULL;
    if (argc > 1 && argv[1][0]) name = argv[1];
    else if (GetModuleFileNameW(NULL, self, MAX_PATH * 2)) name = self;
    if (!name) return 0;
    const wchar_t* base = name;
    for (const wchar_t* c = name; *c; c++) if (*c == L'\\' || *c == L'/') base = c + 1;
    for (const wchar_t* c = base; *c; c++) if (_wcsnicmp(c, L"post", 4) == 0) return 1;
    return 0;
}

/* The tool name from the payload's top-level "tool_name" (VS Code) or "toolName" (Copilot CLI). The key is
   matched WITH both quotes, so an escaped copy inside a string value (\"tool_name\") cannot match. */
static int read_tool_name(const char* s, char* out, size_t cap) {
    static const char* keys[] = { "\"tool_name\"", "\"toolName\"" };
    for (int k = 0; k < 2; k++) {
        const char* p = strstr(s, keys[k]);
        if (!p) continue;
        p += strlen(keys[k]);
        while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') p++;
        if (*p != ':') continue;
        p++;
        while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') p++;
        if (*p != '"') continue;
        p++;
        size_t n = 0;
        while (*p && *p != '"' && n + 1 < cap) out[n++] = *p++;
        if (*p != '"') continue;
        out[n] = 0;
        return n > 0;
    }
    return 0;
}

/* Would ANY post script act on this payload? Mirrors their own early exits:
     post-create-format  ^(create_file|createFile|write_file|writeFile|create_new|WriteAllLines)$
     post-edit-verify    ^(create_file|apply_patch|edit_notebook_file)$
     big-output-nudge    terminal|shell|powershell|bash|command|exec (substring) AND output >= limit
   The nudge measures the RESPONSE in characters (possibly re-serialised, which can grow it), so the payload
   is compared against HALF the limit: a false forward costs one resident round trip, a false skip a nudge. */
static int post_wanted(const unsigned char* buf, size_t len) {
    char tool[128];
    if (!read_tool_name((const char*)buf, tool, sizeof tool)) return 1;
    for (char* c = tool; *c; c++) if (*c >= 'A' && *c <= 'Z') *c = (char)(*c - 'A' + 'a');
    static const char* edits[] = { "create_file", "createfile", "write_file", "writefile", "create_new",
                                   "writealllines", "apply_patch", "edit_notebook_file" };
    for (size_t i = 0; i < sizeof edits / sizeof edits[0]; i++) if (strcmp(tool, edits[i]) == 0) return 1;
    static const char* terms[] = { "terminal", "shell", "powershell", "bash", "command", "exec" };
    int term = 0;
    for (size_t i = 0; i < sizeof terms / sizeof terms[0]; i++) if (strstr(tool, terms[i])) { term = 1; break; }
    if (!term) return 0;
    size_t limit = 20000;
    char v[32];
    DWORD n = GetEnvironmentVariableA("CODAI_BIG_OUTPUT_CHARS", v, sizeof v);
    if (n > 0 && n < sizeof v) { long t = strtol(v, NULL, 10); if (t > 0) limit = (size_t)t; }
    return len * 2 >= limit;
}

int wmain(int argc, wchar_t** argv) {
    static wchar_t guardBuf[MAX_PATH * 2];
    const wchar_t* guard;
    const int post = is_post_mode(argc, argv);
    g_post = post;
    if (argc > 1 && argv[1][0]) {
        guard = argv[1];                                  /* explicit override (rigs, tests) */
    } else {
        wchar_t prof[MAX_PATH];
        DWORD n = GetEnvironmentVariableW(L"USERPROFILE", prof, MAX_PATH);
        if (n == 0 || n >= MAX_PATH) { fputs("hookc: USERPROFILE not set\n", stderr); return infra_fail_open("USERPROFILE not set"); }
        _snwprintf(guardBuf, MAX_PATH * 2, L"%ls\\.copilot\\hooks\\%ls", prof, post ? L"hook-post.ps1" : L"hook-pre.ps1");
        guard = guardBuf;
    }
    wchar_t pipeBuf[512];
    full_pipe_name((argc > 2) ? argv[2] : (post ? L"codai-hookc-post" : L"codai-hookc"), pipeBuf, 512);
    g_budget = pipe_timeout_ms();

    /* 1. read ALL of stdin first: the fallback needs the payload verbatim. One spare byte stays free for
       the terminator the post prefilter's string search needs. */
    size_t cap = 65536, len = 0;
    unsigned char* buf = (unsigned char*)malloc(cap);
    if (!buf) return infra_fail_open("out of memory");
    for (;;) {
        if (len + 1 >= cap) { cap *= 2; unsigned char* nb = (unsigned char*)realloc(buf, cap); if (!nb) { free(buf); return infra_fail_open("out of memory"); } buf = nb; }
        DWORD got = 0;
        if (!ReadFile(GetStdHandle(STD_INPUT_HANDLE), buf + len, (DWORD)(cap - len - 1), &got, NULL)) break;
        if (got == 0) break;
        len += got;
    }
    buf[len] = 0;
    if (post && !post_wanted(buf, len)) { free(buf); return 0; }

    /* 2. connect. A pipe that EXISTS but is BUSY is not a reason to hand the call to the classic path:
       spawning powershell costs ~900 ms (measured live 2026-11-27) while the resident answer is ~50 ms,
       so waiting for a free instance is the cheaper of the two. 14-16 % of one measured window's calls
       fell back with "no server (win32 121)" or win32 231 while the host was alive and merely serving the
       call before. Only "no pipe at all" means the server is down, and that one still falls back at once,
       so a dead host can never stall the harness. */
    HANDLE p = INVALID_HANDLE_VALUE;
    /* Never wait longer than the path being avoided: past that the call is better off taking the path it
       was going to take anyway, with a bounded tail. */
    const DWORD waitBudget = g_budget < 900 ? g_budget : 900;
    DWORD busyMs = 0;
    for (;;) {
        if (!WaitNamedPipeW(pipeBuf, 250)) {
            DWORD e = GetLastError();
            if (e != ERROR_SEM_TIMEOUT && e != ERROR_PIPE_BUSY) { note_err("no server", e); break; }
            busyMs += 250;
            if (busyMs >= waitBudget) { note_err("server busy past the connect budget", e); break; }
            continue;
        }
        p = CreateFileW(pipeBuf, GENERIC_READ | GENERIC_WRITE, 0, NULL, OPEN_EXISTING, 0, NULL);
        if (p != INVALID_HANDLE_VALUE) break;
        DWORD e = GetLastError();
        if (e == ERROR_PIPE_BUSY && busyMs < waitBudget) { busyMs += 250; Sleep(10); continue; }
        note_err("pipe not openable", e);
        break;
    }
    if (p == INVALID_HANDLE_VALUE) { int rc = fallback(guard, buf, len, NULL); free(buf); return decision_or_fail_open(rc); }
    g_pipe = p;
    g_stop = CreateEventW(NULL, TRUE, FALSE, NULL);
    DuplicateHandle(GetCurrentProcess(), GetCurrentThread(), GetCurrentProcess(), &g_main,
                    THREAD_TERMINATE, FALSE, 0);   /* CancelSynchronousIo needs THREAD_TERMINATE */
    HANDLE th = g_stop ? CreateThread(NULL, 0, watchdog, NULL, 0, NULL) : NULL;

    /* 3. framed request: negative header asks for the binary reply. */
    int32_t hdr = -(int32_t)(len + 1);
    int rc = 0; char* body = NULL;
    if (!write_all(p, &hdr, 4)) {
        note("request header refused"); rc = fallback(guard, buf, len, NULL);
    } else if (len && !write_all(p, buf, (DWORD)len)) {
        note("payload not fully written"); rc = fallback(guard, buf, len, NULL);
    } else {
        /* NOTE: the payload stays alive until the very end - every fallback below must hand the classic
           path the SAME bytes, otherwise a lost reply would make the guard decide on empty stdin. */
        int32_t rh[3] = { 0, 0, 0 };
        if (!read_all(p, rh, 12)) {
            note(InterlockedCompareExchange(&g_aborted, 0, 0) ? "deadline hit waiting for the reply" : "no reply head");
            rc = fallback(guard, buf, len, NULL);
        } else {
            size_t total = (size_t)(rh[1] > 0 ? rh[1] : 0) + (size_t)(rh[2] > 0 ? rh[2] : 0);
            body = (char*)malloc(total ? total : 1);
            if (!body) { note("out of memory for the reply"); rc = fallback(guard, buf, len, NULL); }
            else if (total && !read_all(p, body, (DWORD)total)) {
                note(InterlockedCompareExchange(&g_aborted, 0, 0) ? "deadline hit reading the reply" : "reply body incomplete");
                rc = fallback(guard, buf, len, NULL);
            } else {
                rc = (int)rh[0];
                /* A reply without a decision (the host reports a crashed script as 1) must not hand its
                   stdout to the harness: the app runtime parses a hook's stdout as its JSON answer, and
                   text there would itself be an error, i.e. a deny. Both bodies go to stderr instead. */
                FILE* outTo = decided(rc) ? stdout : stderr;
                if (rh[1] > 0) { fwrite(body, 1, (size_t)rh[1], outTo); fflush(outTo); }
                if (rh[2] > 0) { fwrite(body + rh[1], 1, (size_t)rh[2], stderr); fflush(stderr); }
            }
        }
    }

    if (g_stop) SetEvent(g_stop);
    if (th) { WaitForSingleObject(th, 2000); CloseHandle(th); }
    if (!InterlockedCompareExchange(&g_aborted, 0, 0)) CloseHandle(p);   /* the watchdog owns it when it fired */
    if (g_stop) CloseHandle(g_stop);
    if (g_main) CloseHandle(g_main);
    free(body); free(buf);
    return decision_or_fail_open(rc);
}
