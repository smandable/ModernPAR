// MODERNPAR PATCH (see VENDORED.txt): a file of ModernPAR's own, not part of par2cmdline-turbo.
// SPDX-License-Identifier: GPL-2.0-or-later
//
// The embedding app vets the paths the engine will use. Par2Repairer::Process calls the hook
// once per run, after the source file list and target names are built and before any target
// is opened, renamed or created, with `basepath` and each target file's full path exactly as
// the engine holds them. A nonzero return refuses the run (Process returns eLogicError).
// Process-wide: the embedding shim sets it under its one-operation-at-a-time lock and clears
// it when the run ends. Null (the default) means no vet, as in upstream.
#ifndef MODERNPAR_VET_H
#define MODERNPAR_VET_H

#include <stddef.h>

typedef int (*ModernparTargetVet)(void *context, const char *basepath,
                                  const char *const *paths, size_t count);
extern ModernparTargetVet modernpar_target_vet;
extern void *modernpar_target_vet_context;

#endif // MODERNPAR_VET_H
