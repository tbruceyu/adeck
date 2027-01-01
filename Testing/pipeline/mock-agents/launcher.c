/*
 * Native Mach-O launcher wrapper for Adeck's deterministic Mock Agent CLI.
 *
 * Why a native wrapper instead of a plain shebang script:
 * On macOS, `proc_pidpath(pid)` for `#!/usr/bin/env python3` resolves to the
 * Python interpreter binary rather than the agent command name. Adeck's
 * `CLIProcessResolver` and `HookServer` inspect `proc_pidpath` along the
 * process ancestry to bind live terminal surfaces and hook events to the
 * running agent (`claude`, `codex`, `cursor-agent`, `traecli`, `agy`,
 * `gemini`, `opencode`).
 *
 * Cloning this compiled binary per agent name (`mock-bin/claude`,
 * `mock-bin/codex`, ...) gives each mock agent an authentic executable path
 * and foreground process group while delegating behavior to
 * `mock_agent_engine.py`.
 */

#include <errno.h>
#include <libgen.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

static volatile pid_t g_child_pid = -1;

static void forward_signal(int sig) {
    pid_t child = g_child_pid;
    if (child > 0) {
        kill(child, sig);
    }
}

int main(int argc, char **argv) {
    const char *engine_path = getenv("ADECK_MOCK_AGENT_ENGINE");
    if (!engine_path || engine_path[0] == '\0') {
        fprintf(stderr, "mock-agent launcher: ADECK_MOCK_AGENT_ENGINE is not set\n");
        return 127;
    }

    const char *python_bin = getenv("ADECK_MOCK_PYTHON");
    if (!python_bin || python_bin[0] == '\0') {
        python_bin = "/usr/bin/python3";
    }

    char *argv0_copy = strdup(argv[0] ? argv[0] : "claude");
    const char *agent_name = argv0_copy ? basename(argv0_copy) : "claude";

    char parent_pid_buf[32];
    snprintf(parent_pid_buf, sizeof(parent_pid_buf), "%ld", (long)getpid());

    /* Build child argv: python3 -u <engine> --agent <name> --parent-pid <pid> -- <args...> */
    size_t child_argc = (size_t)argc + 8;
    char **child_argv = calloc(child_argc + 1, sizeof(char *));
    if (!child_argv) {
        perror("calloc");
        free(argv0_copy);
        return 1;
    }

    size_t idx = 0;
    child_argv[idx++] = (char *)python_bin;
    child_argv[idx++] = "-u";
    child_argv[idx++] = (char *)engine_path;
    child_argv[idx++] = "--agent";
    child_argv[idx++] = (char *)agent_name;
    child_argv[idx++] = "--parent-pid";
    child_argv[idx++] = parent_pid_buf;
    child_argv[idx++] = "--";
    for (int i = 1; i < argc; i++) {
        child_argv[idx++] = argv[i];
    }
    child_argv[idx] = NULL;

    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = forward_signal;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = 0;
    sigaction(SIGINT, &sa, NULL);
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGHUP, &sa, NULL);

    pid_t pid = fork();
    if (pid < 0) {
        perror("fork");
        free(child_argv);
        free(argv0_copy);
        return 1;
    }

    if (pid == 0) {
        /* Restore default signal handlers in the child before exec. */
        signal(SIGINT, SIG_DFL);
        signal(SIGTERM, SIG_DFL);
        signal(SIGHUP, SIG_DFL);
        execv(python_bin, child_argv);
        /* Fallback to PATH lookup if ADECK_MOCK_PYTHON was a bare command name. */
        execvp(python_bin, child_argv);
        perror("exec");
        _exit(127);
    }

    g_child_pid = pid;

    int status = 0;
    while (waitpid(pid, &status, 0) < 0) {
        if (errno == EINTR) {
            continue;
        }
        break;
    }

    free(child_argv);
    free(argv0_copy);

    if (WIFEXITED(status)) {
        return WEXITSTATUS(status);
    }
    if (WIFSIGNALED(status)) {
        return 128 + WTERMSIG(status);
    }
    return 1;
}
