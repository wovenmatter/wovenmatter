#pragma once
#include <sys/types.h>

/// Starts `path` with `words` and `variables`, leading a process group of its
/// own, with nothing to read, `output` for what it writes, no signal blocked and
/// none of the files and sockets this process has open, whichever thread opens
/// one meanwhile. Returns 0 and its id, or why not as an `errno`. Then it has not run.
///
/// `closing` is 0: flags for `close_range`, where a test gives some no system takes.
int woven_launch(pid_t *id, const char *path, char *const words[], char *const variables[], int output, unsigned closing);
