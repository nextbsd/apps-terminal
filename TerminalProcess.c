/*
   TerminalProcess: see TerminalProcess.h. Distributed under the GNU
   General Public License, version 2 or (at your option) any later
   version.
*/

#include "TerminalProcess.h"

#if defined(__FreeBSD__)
#include <sys/param.h>
#include <sys/sysctl.h>
#include <sys/user.h>
#include <string.h>

int
terminal_process_cwd (pid_t pid, char *buffer, size_t size)
{
  int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_CWD, (int)pid };
  struct kinfo_file file;
  size_t length = sizeof (file);

  memset (&file, 0, sizeof (file));
  file.kf_structsize = sizeof (file);
  if (sysctl (mib, 4, &file, &length, NULL, 0) != 0 || length == 0
      || file.kf_path[0] != '/')
    return -1;
  if (strlcpy (buffer, file.kf_path, size) >= size)
    return -1;
  return 0;
}

int
terminal_process_name (pid_t pid, char *buffer, size_t size)
{
  int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, (int)pid };
  struct kinfo_proc proc;
  size_t length = sizeof (proc);

  if (sysctl (mib, 4, &proc, &length, NULL, 0) != 0
      || length < sizeof (proc))
    return -1;
  strlcpy (buffer, proc.ki_comm, size);
  return 0;
}

#else

int
terminal_process_cwd (pid_t pid, char *buffer, size_t size)
{
  (void)pid; (void)buffer; (void)size;
  return -1;
}

int
terminal_process_name (pid_t pid, char *buffer, size_t size)
{
  (void)pid; (void)buffer; (void)size;
  return -1;
}

#endif
