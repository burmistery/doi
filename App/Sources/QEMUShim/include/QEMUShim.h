#ifndef QEMUS_HIM_H
#define QEMUS_HIM_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Opaque handle to a running QEMU instance.
typedef struct doi_qemu doi_qemu;

/// Starts the guest and returns immediately.
///
/// `kernel` is the guest `vmlinuz`, `disk` holds the root filesystem,
/// `data_disk` is mounted at /var/lib/docker by the guest and holds images and
/// containers, `docker_port` is the loopback port for the Docker API.
/// Returns NULL on failure; call `doi_qemu_last_error` for the reason.
doi_qemu *doi_qemu_start(const char *kernel,
                         const char *disk,
                         const char *data_disk,
                         int memory_mb,
                         int cpus,
                         int docker_port);

/// Waits until `dockerd` answers inside the guest.
/// Returns 0 when ready, negative on timeout or failure.
int doi_qemu_wait_ready(doi_qemu *instance, int timeout_ms);

/// Adds a TCP forward from the app's loopback to a port inside the guest.
/// `rule` uses QEMU's hostfwd syntax, e.g. `tcp:127.0.0.1:8082-:80`.
int doi_qemu_add_hostfwd(doi_qemu *instance, const char *rule);

/// Saves the machine state (QEMU `savevm`) and pauses.
int doi_qemu_savevm(doi_qemu *instance);

/// Stops the guest and releases resources.
void doi_qemu_stop(doi_qemu *instance);

/// Last error message for the calling thread.
const char *doi_qemu_last_error(void);

/// True when the binary was built with QEMU linked in.
int doi_qemu_is_available(void);

#ifdef __cplusplus
}
#endif

#endif /* QEMUS_HIM_H */
