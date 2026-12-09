/*
   TerminalProcess: what the window title needs to know about the
   processes in a terminal session, on systems without /proc
   (FreeBSD and NextBSD read it with sysctl). Kept in plain C, apart
   from TerminalView.m's _XOPEN_SOURCE, which hides the BSD sysctl
   interfaces. Distributed under the GNU General Public License,
   version 2 or (at your option) any later version.
*/

#ifndef TERMINAL_PROCESS_H
#define TERMINAL_PROCESS_H

#include <stddef.h>
#include <sys/types.h>

/* The current directory of process pid into buffer, NUL-terminated.
   0 on success, -1 where it can't be read here. */
int terminal_process_cwd (pid_t pid, char *buffer, size_t size);

/* The command name of process pid into buffer, NUL-terminated. 0 on
   success, -1 where it can't be read here. */
int terminal_process_name (pid_t pid, char *buffer, size_t size);

#endif
