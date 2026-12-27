// A worker starts at the embedding application's helper hook, with a fresh
// runtime. Its only control channel is stdin. Closing the writer (including
// on coordinator death) cancels Casket and lets it settle the sandbox.
#ifndef _WIN32
#include <spawn.h>
#ifdef __linux__
#include <sched.h>
#endif
#endif

uint64_t thorn_host_cpus(void) {
#ifdef _WIN32
    DWORD n = GetActiveProcessorCount(ALL_PROCESSOR_GROUPS);
#else
#ifdef __linux__
    cpu_set_t set;
    if (!sched_getaffinity(0, sizeof set, &set) && CPU_COUNT(&set))
        return (uint64_t)CPU_COUNT(&set);
#endif
    long n = sysconf(_SC_NPROCESSORS_ONLN);
#endif
    return n > 0 ? (uint64_t)n : 1;
}

// The single-threaded CLI has converted a pending guard signal to Cancelled.
// Consume it while blocked so restoring the mask cannot kill the CLI before
// it cleans up the session and prints the error. Embedders own their signals.
void thorn_acknowledge_cancel(void) {
#if defined(THORN_CLI) && !defined(_WIN32)
    sigset_t pending;
    if (sigpending(&pending)) return;
    const int guards[] = {SIGHUP, SIGINT, SIGTERM};
    for (size_t i = 0; i < sizeof guards / sizeof *guards; i++) {
        if (sigismember(&pending, guards[i]) != 1) continue;
        sigset_t one;
        sigemptyset(&one);
        sigaddset(&one, guards[i]);
        int received;
        (void)sigwait(&one, &received);
    }
#endif
}

// One scheduling thread owns its handles. Never wait for an arbitrary child
// or drain unrelated workers in an embedding host.
struct thorn_worker {
#ifdef _WIN32
    HANDLE process, writer;
#else
    pid_t process;
    int writer;
#endif
};
static _Thread_local struct thorn_worker workers[16];

#ifdef _WIN32
static int spawn_worker(struct thorn_worker *worker, const char *exe, const char *work) {
    // Casket inherits the worker's log, without redirecting the embedding
    // application's standard handles. The job owns neither end of any RPC.
    wchar_t env[MAX_PATH + 16] = L"SystemRoot=";
    UINT n = GetWindowsDirectoryW(env + 11, MAX_PATH);
    if (!n || n >= MAX_PATH || strchr(exe, '"') || strchr(work, '"'))
        return fail("invalid Windows worker path");
    char path[PATH_MAX];
    if (snprintf(path, sizeof path, "%s/build.log", work) >= (int)sizeof path)
        return fail("worker log path too long");
    wchar_t *log = win_wide_path(path), *program = win_wide_path(exe), *dir = win_wide(work);
    wchar_t line[2 * PATH_MAX + 64];
    int rc = -1;
    HANDLE input = NULL, writer = NULL, output = INVALID_HANDLE_VALUE;
    STARTUPINFOEXW si = {0};
    PROCESS_INFORMATION proc = {0};
    SECURITY_ATTRIBUTES sa = {sizeof sa, NULL, TRUE};
    SIZE_T bytes = 0;
    BOOL initialized = FALSE;
    if (!log || !program || !dir) {
        fail("invalid worker path");
        goto done;
    }
    // Both paths end with a component, so no backslash can escape a quote.
    if (swprintf(line, sizeof line / sizeof *line, L"\"%ls\" --thorn-worker \"%ls\"", program, dir) < 0) {
        fail("worker command too long");
        goto done;
    }
    if (!CreatePipe(&input, &writer, NULL, 0) || !SetHandleInformation(input, HANDLE_FLAG_INHERIT, HANDLE_FLAG_INHERIT))
        goto error;
    output = CreateFileW(log, FILE_APPEND_DATA | FILE_READ_ATTRIBUTES | SYNCHRONIZE,
                         FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, &sa,
                         OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (output == INVALID_HANDLE_VALUE)
        goto error;
    HANDLE handles[] = {input, output};
    si.StartupInfo.cb = sizeof si;
    si.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
    si.StartupInfo.hStdInput = input;
    si.StartupInfo.hStdOutput = si.StartupInfo.hStdError = output;
    InitializeProcThreadAttributeList(NULL, 1, 0, &bytes);
    si.lpAttributeList = malloc(bytes);
    if (!si.lpAttributeList) {
        fail("allocating worker process attributes");
        goto done;
    }
    initialized = InitializeProcThreadAttributeList(si.lpAttributeList, 1, 0, &bytes);
    if (!initialized ||
        !UpdateProcThreadAttribute(si.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST, handles,
                                   sizeof handles, NULL, NULL) ||
        !CreateProcessW(program, line, NULL, NULL, TRUE, EXTENDED_STARTUPINFO_PRESENT |
                        CREATE_UNICODE_ENVIRONMENT | CREATE_NEW_PROCESS_GROUP, env, NULL, &si.StartupInfo, &proc))
        goto error;
    CloseHandle(proc.hThread);
    worker->process = proc.hProcess;
    worker->writer = writer;
    writer = NULL;
    rc = 0;
    goto done;
error:
    fail("spawning worker: Win32 %lu", (unsigned long)GetLastError());
done:
    if (initialized) DeleteProcThreadAttributeList(si.lpAttributeList);
    free(si.lpAttributeList);
    if (output != INVALID_HANDLE_VALUE) CloseHandle(output);
    if (input) CloseHandle(input);
    if (writer) CloseHandle(writer);
    free(log);
    free(program);
    free(dir);
    return rc;
}
#else
static int worker_pipe(int fds[2]) {
#ifdef __APPLE__
#if defined(__MAC_27_0)
    if (__builtin_available(macOS 27.0, *))
        return pipe2(fds, O_CLOEXEC);
#endif
    if (pipe(fds)) return -1;
    if (!fcntl(fds[0], F_SETFD, FD_CLOEXEC) && !fcntl(fds[1], F_SETFD, FD_CLOEXEC))
        return 0;
    int saved = errno;
    close(fds[0]);
    close(fds[1]);
    errno = saved;
    return -1;
#else
    return pipe2(fds, O_CLOEXEC);
#endif
}

static int spawn_worker(struct thorn_worker *worker, const char *exe, const char *work) {
    int fds[2];
    if (worker_pipe(fds)) return fail("worker pipe: %s", strerror(errno));
    // With a closed host stdin, dup2(0, 0) can leave FD_CLOEXEC set.
    if (fds[0] == STDIN_FILENO) {
        fds[0] = fcntl(STDIN_FILENO, F_DUPFD_CLOEXEC, 3);
        int err = errno;
        close(STDIN_FILENO);
        if (fds[0] < 0) {
            close(fds[1]);
            return fail("worker control descriptor: %s", strerror(err));
        }
    }
    posix_spawn_file_actions_t files;
    posix_spawnattr_t attrs;
    int rc = posix_spawn_file_actions_init(&files);
    if (rc) goto done;
    rc = posix_spawnattr_init(&attrs);
    if (rc) goto files_done;

    short flags = POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETPGROUP;
#ifdef __APPLE__
    flags |= POSIX_SPAWN_CLOEXEC_DEFAULT;
#endif
    sigset_t mask, defaults;
    sigemptyset(&mask);
    sigfillset(&defaults);
    sigdelset(&defaults, SIGKILL);
    sigdelset(&defaults, SIGSTOP);
    char *argv[] = {(char *)exe, "--thorn-worker", (char *)work, NULL};
    char *env[] = {NULL};
    if (!(rc = posix_spawnattr_setsigmask(&attrs, &mask)) &&
        !(rc = posix_spawnattr_setsigdefault(&attrs, &defaults)) &&
        !(rc = posix_spawnattr_setpgroup(&attrs, 0)) &&
        !(rc = posix_spawnattr_setflags(&attrs, flags)) &&
        !(rc = posix_spawn_file_actions_adddup2(&files, fds[0], STDIN_FILENO)) &&
        !(rc = posix_spawn_file_actions_addopen(&files, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)) &&
        !(rc = posix_spawn_file_actions_adddup2(&files, STDOUT_FILENO, STDERR_FILENO)) &&
#ifdef __linux__
        !(rc = posix_spawn_file_actions_addclosefrom_np(&files, 3)) &&
#endif
        !(rc = posix_spawn(&worker->process, exe, &files, &attrs, argv, env)))
        worker->writer = fds[1];
    posix_spawnattr_destroy(&attrs);
files_done:
    posix_spawn_file_actions_destroy(&files);
done:
    close(fds[0]);
    if (!rc) return 0;
    close(fds[1]);
    worker->process = 0;
    return fail("spawning worker %s: %s", exe, strerror(rc));
}
#endif

int thorn_worker(const char *exe, const char *work) {
    for (int i = 0; i < 16; ++i) {
        if (!workers[i].process)
            return spawn_worker(&workers[i], exe, work) ? -1 : i;
    }
    return fail("too many build workers");
}

// A terminal result consumes the handle, including on abnormal exit.
int thorn_poll_worker(int i) {
    if (i < 0 || i >= 16 || !workers[i].process)
        return fail("unknown build worker");
    struct thorn_worker *w = workers + i;
#ifdef _WIN32
    DWORD status, wait = WaitForSingleObject(w->process, 0);
    if (wait == WAIT_TIMEOUT) return 0;
    int ok = wait == WAIT_OBJECT_0 && GetExitCodeProcess(w->process, &status);
    DWORD reason = GetLastError();
    CloseHandle(w->process);
    if (w->writer) CloseHandle(w->writer);
    w->process = NULL;
    if (!ok) return fail("waiting for worker: Win32 %lu", (unsigned long)reason);
    if (status) return fail("worker exited with status %lu", (unsigned long)status);
#else
    int status;
    pid_t pid = waitpid(w->process, &status, WNOHANG);
    if (!pid || (pid < 0 && errno == EINTR)) return 0;
    int reason = errno;
    if (w->writer >= 0) close(w->writer);
    w->process = 0;
    // The host may ignore SIGCHLD or reap children. Blood still requires the
    // private completion marker and validates the worker result in this case.
    if (pid < 0 && reason == ECHILD) return 1;
    if (pid < 0) return fail("waiting for worker: %s", strerror(reason));
    if (WIFSIGNALED(status)) return fail("worker killed by signal %d", WTERMSIG(status));
    if (!WIFEXITED(status)) return fail("worker did not exit");
    if (WEXITSTATUS(status)) return fail("worker exited with status %d", WEXITSTATUS(status));
#endif
    return 1;
}

void thorn_cancel_worker(int i) {
    if (i < 0 || i >= 16 || !workers[i].process) return;
    struct thorn_worker *w = workers + i;
#ifdef _WIN32
    CloseHandle(w->writer);
    w->writer = NULL;
    if (WaitForSingleObject(w->process, 10000) == WAIT_TIMEOUT) {
        TerminateProcess(w->process, 1);
        WaitForSingleObject(w->process, INFINITE);
    }
    CloseHandle(w->process);
    w->process = NULL;
#else
    close(w->writer);
    w->writer = -1;
    for (int tick = 0; tick < 1000; ++tick) {
        if (thorn_poll_worker(i)) return;
        usleep(10000);
    }
    kill(w->process, SIGKILL);
    while (waitpid(w->process, NULL, 0) < 0 && errno == EINTR) {}
    w->process = 0;
#endif
}
