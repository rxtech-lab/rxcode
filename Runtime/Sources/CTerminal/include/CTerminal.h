#ifndef CTERMINAL_H
#define CTERMINAL_H

#include <sys/types.h>

/// Starts a program as the leader of a session that owns a new terminal, so
/// prompts which open /dev/tty (sudo, ssh) work. Returns an errno value.
int rxterminal_spawn(pid_t *pid, int *master, const char *path, char *const argv[], char *const envp[],
                     const char *cwd, unsigned short columns, unsigned short rows);
int rxterminal_resize(int master, unsigned short columns, unsigned short rows);

#endif
