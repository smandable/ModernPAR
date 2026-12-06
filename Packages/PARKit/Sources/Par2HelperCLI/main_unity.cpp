/* Unity-include wrapper: compiles the vendored par2 CLI entry point unmodified into the
 * `par2helper` executable. SPM targets cannot share source files, and copying the file would
 * fork it from the pinned vendor tree — a textual include keeps one source of truth.
 * (ARCHITECTURE.md §1.1: the bundled-CLI fallback / standby GPL license firewall.)
 * SPDX-License-Identifier: GPL-2.0-or-later */
#include "../Par2Cxx/vendor/src/par2cmdline.cpp"

/* Test seam, in this test-only helper and nowhere in the app: with
 * MODERNPAR_TEST_NO_EXCLUSIVE_RENAME set, the exclusive rename that moves a damaged file aside
 * fails as it does on exFAT, FAT and SMB (ENOTSUP), saying so on stderr, so a test can run the
 * engine's fallback on any volume. */
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
extern int (*modernpar_exclusive_rename)(int, const char *, int, const char *, unsigned int);
namespace {
bool raceOnce = false;

// MODERNPAR_TEST_RACE_RENAME: the first exclusive rename finds a file just written at its new
// name, as if someone wrote one there between the run's checks and the rename.
int racedRename(int fromdir, const char *from, int todir, const char *to, unsigned int flags) {
    if (raceOnce) {
        raceOnce = false;
        int fd = openat(todir, to, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0644);
        if (fd >= 0) {
            static const char theirs[] = "written meanwhile\n";
            (void)!write(fd, theirs, sizeof theirs - 1);
            close(fd);
        }
    }
    if (getenv("MODERNPAR_TEST_NO_EXCLUSIVE_RENAME") != 0) {
        static const char note[] = "test: exclusive rename unsupported\n";
        (void)!write(2, note, sizeof note - 1);
        errno = ENOTSUP;
        return -1;
    }
    return renameatx_np(fromdir, from, todir, to, flags);
}

struct TestSeams {
    TestSeams() {
        raceOnce = getenv("MODERNPAR_TEST_RACE_RENAME") != 0;
        if (raceOnce || getenv("MODERNPAR_TEST_NO_EXCLUSIVE_RENAME") != 0)
            modernpar_exclusive_rename = racedRename;
    }
} testSeams;
}
