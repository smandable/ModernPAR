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
#include <stdlib.h>
#include <unistd.h>
extern int (*modernpar_exclusive_rename)(int, const char *, int, const char *, unsigned int);
namespace {
int unsupportedExclusiveRename(int, const char *, int, const char *, unsigned int) {
    static const char note[] = "test: exclusive rename unsupported\n";
    (void)!write(2, note, sizeof note - 1);
    errno = ENOTSUP;
    return -1;
}
struct TestSeams {
    TestSeams() {
        if (getenv("MODERNPAR_TEST_NO_EXCLUSIVE_RENAME") != 0)
            modernpar_exclusive_rename = unsupportedExclusiveRename;
    }
} testSeams;
}
