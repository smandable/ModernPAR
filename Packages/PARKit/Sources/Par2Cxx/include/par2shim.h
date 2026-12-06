/* Par2Shim — the extern "C" umbrella over the embedded par2cmdline-turbo engine.
 *
 * This is the ONLY header Swift sees. The contract (ARCHITECTURE.md §1.1, §6):
 *   - C ABI only: POD types, const char*, function pointers. No C++ crosses this line.
 *   - Every entry point catches ALL C++ exceptions (libpar2 throws; Swift cannot catch)
 *     and returns an error code instead.
 *   - Blocking calls; run them on a background thread. Callbacks arrive on engine worker
 *     threads and must be thread-safe.
 *   - One engine operation per process at a time: a repair/create call made while another
 *     is running waits until that one's ENGINE WORK has unwound (turbo's lazily-initialized
 *     global state is not safe to share between concurrent operations). Two details the lock
 *     does not cover: the failing call's last error-line callback runs after the lock is
 *     released, so it can overlap the next operation's early callbacks, and waiters are not
 *     served in FIFO order. A waiting call does not poll `should_cancel` until it starts.
 *     Never call into the shim from one of its callbacks — that call would wait on its own
 *     operation forever.
 *   - Cancellation is cooperative: `should_cancel` is polled every time the engine flushes
 *     a line or a progress update — typically sub-second, but bounded by one backend chunk
 *     computation and one chunk's recovered-data write during repair (those stretches print
 *     nothing). When it returns nonzero the run unwinds and PAR2SHIM_CANCELLED comes back.
 *   - Target vet (par2shim_repair_vetted): after the engine has loaded the set and worked
 *     out its target files, and before it opens, renames or creates any of them, the caller
 *     sees every target path the engine will use and can refuse the run (PAR2SHIM_REFUSED).
 *     It is vendored-turbo patch 18 (vendor/VENDORED.txt), a process-wide hook the shim sets
 *     only while it holds the one-operation lock.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later (part of ModernPAR; wraps GPL turbo sources)
 */

#ifndef PAR2SHIM_H
#define PAR2SHIM_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Mirrors libpar2's Result enum, plus shim-level codes from 100 up. */
typedef enum {
    PAR2SHIM_SUCCESS = 0,
    PAR2SHIM_REPAIR_POSSIBLE = 1,      /* damaged, enough recovery data to repair */
    PAR2SHIM_REPAIR_NOT_POSSIBLE = 2,  /* damaged, NOT enough recovery data */
    PAR2SHIM_INVALID_ARGS = 3,
    PAR2SHIM_INSUFFICIENT_CRITICAL_DATA = 4,
    PAR2SHIM_REPAIR_FAILED = 5,
    PAR2SHIM_FILE_IO_ERROR = 6,
    PAR2SHIM_LOGIC_ERROR = 7,
    PAR2SHIM_MEMORY_ERROR = 8,
    /* shim-level */
    PAR2SHIM_CXX_EXCEPTION = 100,      /* a C++ exception was caught at the boundary */
    PAR2SHIM_BAD_PARAMETER = 101,
    PAR2SHIM_CANCELLED = 102,          /* should_cancel returned nonzero */
    PAR2SHIM_REFUSED = 103             /* vet_targets refused the run (par2shim_repair_vetted) */
} Par2ShimResult;

/* Mirrors libpar2's Scheme enum (recovery-file sizing, the CLI's -u/-l default). */
typedef enum {
    PAR2SHIM_SCHEME_VARIABLE = 1,  /* each recovery file has 2x the blocks of the previous */
    PAR2SHIM_SCHEME_LIMITED = 2,   /* limit recovery-file size */
    PAR2SHIM_SCHEME_UNIFORM = 3    /* all recovery files the same size */
} Par2ShimScheme;

/* "par2cmdline-turbo 1.5.0" — proves Swift is linked against the vendored engine. */
const char *par2shim_version(void);

/* Sink for the engine's stdout/stderr text, line-buffered by the shim (both newline- and
 * carriage-return-terminated — progress updates use "\r"). `is_error` is 1 for stderr.
 * May be NULL to discard output. */
typedef void (*Par2ShimLogLine)(void *context, const char *line, int is_error);

/* Cooperative cancellation poll. Return nonzero to stop the run. May be NULL. */
typedef int (*Par2ShimShouldCancel)(void *context);

/* Verify (dorepair = 0) or repair (dorepair = 1) the set anchored at `par2_path`.
 * `base_path` may be NULL (defaults to the .par2 file's directory, canonicalized —
 * the same default the par2 CLI applies). `threads` 0 = automatic; a limit below turbo's
 * default file-thread count (2) caps the file threads to the same number.
 * `memory_limit_bytes` 0 = automatic (half of physical RAM — the CLI's default; passing a
 * literal 0 through to the engine would mean a zero-byte working buffer and pathological
 * one-slice-at-a-time processing).
 * `extra_files` (may be NULL when count is 0): additional files to scan for misplaced data —
 * the folder's data files, like `par2 r set.par2 *`. This is what lets the engine find
 * renamed/misnamed sources, including its own `name.1` backups from an interrupted repair.
 * Leave 0-byte files out, as the CLI does: turbo's scan of an empty extra file returns
 * without setting its match result (an uninitialized read that can dereference NULL), and an
 * empty file can never supply blocks anyway. */
Par2ShimResult par2shim_repair(
    const char *par2_path,
    const char *base_path,
    const char *const *extra_files,
    size_t extra_file_count,
    unsigned threads,
    size_t memory_limit_bytes,
    int dorepair,
    Par2ShimLogLine log_line,
    void *log_context,
    Par2ShimShouldCancel should_cancel,
    void *cancel_context);

/* Called once per run, after the engine has loaded the set and worked out its target files
 * and BEFORE it opens, renames or creates any of them: `base_path` and each target's full
 * path, exactly as the engine will use them (the description names after the engine's own
 * translation and NUL cut, from whichever packets it chose). Return 0 to go on, nonzero to
 * refuse the run. Runs on the calling engine thread; must not call into the shim. */
typedef int (*Par2ShimVetTargets)(
    void *context, const char *base_path, const char *const *paths, size_t count);

/* par2shim_repair with a target vet: `vet_targets` (may be NULL) sees the paths above, and a
 * nonzero answer ends the run with PAR2SHIM_REFUSED before any file is touched. */
Par2ShimResult par2shim_repair_vetted(
    const char *par2_path,
    const char *base_path,
    const char *const *extra_files,
    size_t extra_file_count,
    unsigned threads,
    size_t memory_limit_bytes,
    int dorepair,
    Par2ShimLogLine log_line,
    void *log_context,
    Par2ShimShouldCancel should_cancel,
    void *cancel_context,
    Par2ShimVetTargets vet_targets,
    void *vet_context);

/* Create a recovery set named `par2_path` covering `files` (absolute paths, all within one
 * folder — `base_path` NULL defaults like par2shim_repair). `block_size` must be a positive
 * multiple of 4. `recovery_block_count` is the explicit count (the Swift layer derives it
 * from a redundancy %). `recovery_file_count` 0 = automatic for the scheme; otherwise it
 * must not exceed `recovery_block_count` (PAR2SHIM_INVALID_ARGS), and the LIMITED scheme
 * ignores it and picks its own count (par2's CLI refuses `-n` with `-l`). VARIABLE with an
 * explicit count can write volumes holding no recovery blocks, and overflows above 31, which
 * is why the CLI turns `-n` into UNIFORM; the app does the same (ModernPARCore
 * `RecoveryFileLayout` mirrors the resulting layout for the build window's preview).
 * 0-byte files are accepted and recorded as members with no slices (VENDORED.txt patch 6
 * makes that safe), unlike the CLI, which skips them. Apps should skip them too, as
 * EmbeddedCreate does: PAR2 readers (turbo and par2cmdline alike) cannot tell two empty
 * members of one set apart and report a false "wrong name". A list with no data at all
 * (every file empty or unreadable) fails with PAR2SHIM_INVALID_ARGS. A file whose size
 * changes before the engine has finished reading it fails with PAR2SHIM_FILE_IO_ERROR; a
 * change that keeps the size, or comes after the engine's last read of that file, cannot be
 * detected. */
Par2ShimResult par2shim_create(
    const char *par2_path,
    const char *base_path,
    const char *const *files,
    size_t file_count,
    uint64_t block_size,
    uint32_t recovery_block_count,
    Par2ShimScheme scheme,
    uint32_t recovery_file_count,
    unsigned threads,
    size_t memory_limit_bytes,
    Par2ShimLogLine log_line,
    void *log_context,
    Par2ShimShouldCancel should_cancel,
    void *cancel_context);

#ifdef __cplusplus
}
#endif

#endif /* PAR2SHIM_H */
