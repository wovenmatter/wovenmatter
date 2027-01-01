#if defined(__linux__)
#define _GNU_SOURCE
#endif
#include "CWovenLaunch.h"
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <unistd.h>

// What this process ignores, the command does not.
static const int usual[] = {SIGTERM, SIGINT, SIGHUP, SIGPIPE, SIGCHLD};
enum { usualCount = sizeof usual / sizeof *usual };

#if defined(__APPLE__)
#include <spawn.h>

// The system closes what the command is not given.
int woven_launch(pid_t *id, const char *path, char *const words[], char *const variables[], int output, unsigned closing) {
  if (closing) return EINVAL;
  posix_spawn_file_actions_t actions;
  posix_spawnattr_t attributes;
  int failure = posix_spawn_file_actions_init(&actions);
  if (failure) return failure;
  if ((failure = posix_spawnattr_init(&attributes))) {
    posix_spawn_file_actions_destroy(&actions);
    return failure;
  }
  sigset_t none, defaults;
  sigemptyset(&none);
  sigemptyset(&defaults);
  for (int index = 0; index < usualCount; index++) sigaddset(&defaults, usual[index]);
  if (!(failure = posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)) &&
      !(failure = posix_spawn_file_actions_adddup2(&actions, output, 1)) &&
      !(failure = posix_spawn_file_actions_adddup2(&actions, output, 2)) &&
      !(failure = posix_spawnattr_setsigmask(&attributes, &none)) &&
      !(failure = posix_spawnattr_setsigdefault(&attributes, &defaults)) &&
      !(failure = posix_spawnattr_setpgroup(&attributes, 0)) &&
      !(failure = posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGMASK |
                                                            POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_CLOEXEC_DEFAULT)))
    failure = posix_spawn(id, path, &actions, &attributes, words, variables);
  posix_spawnattr_destroy(&attributes);
  posix_spawn_file_actions_destroy(&actions);
  return failure;
}

#else
#include <pthread.h>
#include <sys/syscall.h>
#include <sys/wait.h>

// The same number on every architecture Woven Matter runs on.
#ifndef SYS_close_range
#define SYS_close_range 436
#endif

// In the new process, which has one thread and its own table of open files: what other threads of the
// server open from here on is not in it. Only calls that are safe after a fork. Returns only when it fails,
// with `report` still open.
static int become(const char *path, char *const words[], char *const variables[], int output, int *report, unsigned closing) {
  // Either can be one of the four places below.
  if ((output = fcntl(output, F_DUPFD, 4)) < 0) return errno;
  int reporting = fcntl(*report, F_DUPFD_CLOEXEC, 4);
  if (reporting < 0) return errno;
  *report = reporting;
  if (setpgid(0, 0)) return errno;
  struct sigaction standard = {.sa_handler = SIG_DFL};
  for (int index = 0; index < usualCount; index++) if (sigaction(usual[index], &standard, NULL)) return errno;
  int nothing = open("/dev/null", O_RDONLY);
  if (nothing < 0 || dup2(nothing, 0) < 0 || dup2(output, 1) < 0 || dup2(output, 2) < 0) return errno;
  // It goes when the command begins.
  if (dup3(reporting, 3, O_CLOEXEC) < 0) return errno;
  *report = 3;
  if (syscall(SYS_close_range, 4u, ~0u, closing)) return errno;
  sigset_t none;
  sigemptyset(&none);
  if (sigprocmask(SIG_SETMASK, &none, NULL)) return errno;
  execve(path, words, variables);
  return errno;
}

int woven_launch(pid_t *id, const char *path, char *const words[], char *const variables[], int output, unsigned closing) {
  int report[2];
  if (pipe2(report, O_CLOEXEC)) return errno;
  // No handler of this process's runs in the new one.
  sigset_t all, before;
  sigfillset(&all);
  pthread_sigmask(SIG_SETMASK, &all, &before);
  pid_t child = fork();
  if (child == 0) {
    int failure = become(path, words, variables, output, &report[1], closing);
    while (write(report[1], &failure, sizeof failure) < 0 && errno == EINTR) {}
    _exit(127);
  }
  int failure = child < 0 ? errno : 0;
  pthread_sigmask(SIG_SETMASK, &before, NULL);
  close(report[1]);
  if (child > 0) {
    // Nothing comes when it has begun: its end of the pipe went with the program it was.
    int reason = 0;
    ssize_t count;
    while ((count = read(report[0], &reason, sizeof reason)) < 0 && errno == EINTR) {}
    if (count != 0) {
      failure = count == sizeof reason && reason ? reason : EIO;
      while (waitpid(child, NULL, 0) < 0 && errno == EINTR) {}
    } else {
      *id = child;
    }
  }
  close(report[0]);
  return failure;
}
#endif
