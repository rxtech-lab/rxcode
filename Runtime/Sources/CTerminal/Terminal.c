#ifdef __linux__
#define _GNU_SOURCE
#else
#include <TargetConditionals.h>
#endif
#include "CTerminal.h"
#include <errno.h>

#if defined(__linux__) || TARGET_OS_OSX
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <spawn.h>
#include <sys/ioctl.h>
#include <termios.h>
#include <unistd.h>
#ifdef __linux__
#include <pty.h>
#else
#include <util.h>
#endif

int rxterminal_resize(int master, unsigned short columns, unsigned short rows) {
    struct winsize size = {.ws_row = rows, .ws_col = columns};
    return ioctl(master, TIOCSWINSZ, &size) == 0 ? 0 : errno;
}

int rxterminal_spawn(pid_t *pid, int *master, const char *path, char *const argv[], char *const envp[],
                     const char *cwd, unsigned short columns, unsigned short rows) {
    struct winsize size = {.ws_row = rows, .ws_col = columns};
    char name[PATH_MAX];
    int host = -1, tty = -1;
    if (openpty(&host, &tty, name, NULL, &size) != 0) return errno;
    fcntl(host, F_SETFD, FD_CLOEXEC);
    fcntl(tty, F_SETFD, FD_CLOEXEC);

    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attributes;
    sigset_t none, all;
    sigemptyset(&none);
    sigfillset(&all);
    sigdelset(&all, SIGKILL);
    sigdelset(&all, SIGSTOP);
    int result = posix_spawn_file_actions_init(&actions);
    if (result) goto close_terminal;
    result = posix_spawnattr_init(&attributes);
    if (result) goto destroy_actions;

    // The session starts first. Its leader then opens the terminal by name,
    // which makes it the controlling terminal.
    result = posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, name, O_RDWR, 0);
    if (!result) result = posix_spawn_file_actions_adddup2(&actions, STDIN_FILENO, STDOUT_FILENO);
    if (!result) result = posix_spawn_file_actions_adddup2(&actions, STDIN_FILENO, STDERR_FILENO);
    short flags = POSIX_SPAWN_SETSID | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF;
#ifdef __linux__
    if (!result) result = posix_spawn_file_actions_addchdir_np(&actions, cwd);
    if (!result) result = posix_spawn_file_actions_addclosefrom_np(&actions, 3);
#else
    if (!result) result = posix_spawn_file_actions_addchdir(&actions, cwd);
    flags |= POSIX_SPAWN_CLOEXEC_DEFAULT;
#endif
    if (!result) result = posix_spawnattr_setsigmask(&attributes, &none);
    if (!result) result = posix_spawnattr_setsigdefault(&attributes, &all);
    if (!result) result = posix_spawnattr_setflags(&attributes, flags);
    if (!result) result = posix_spawn(pid, path, &actions, &attributes, argv, envp);
    posix_spawnattr_destroy(&attributes);
destroy_actions:
    posix_spawn_file_actions_destroy(&actions);
close_terminal:
    close(tty);
    if (result) close(host);
    else *master = host;
    return result;
}

#else

int rxterminal_resize(int master, unsigned short columns, unsigned short rows) { return ENOTSUP; }
int rxterminal_spawn(pid_t *pid, int *master, const char *path, char *const argv[], char *const envp[],
                     const char *cwd, unsigned short columns, unsigned short rows) { return ENOTSUP; }

#endif
