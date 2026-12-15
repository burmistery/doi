#ifndef QEMUS_HIM_H
#define QEMUS_HIM_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Opaque handle to a running QEMU instance.
typedef struct stead_qemu stead_qemu;

/// Starts the guest and returns immediately.
///
/// `kernel` is the guest `vmlinuz`, `initramfs` is the initramfs that carries
/// the virtio_blk/ext4 modules (linux-virt keeps them as modules), `disk`
/// holds the root filesystem, `data_disk` is mounted at /var/lib/docker by
/// the guest and holds images and containers, `docker_port` is the loopback
/// port for the Docker API.
/// Returns NULL on failure; call `stead_qemu_last_error` for the reason.
/// Sets the directory that holds the engine dylibs (the app bundle).
void stead_qemu_set_library_dir(const char *directory);

stead_qemu *stead_qemu_start(const char *kernel,
                         const char *initramfs,
                         const char *disk,
                         const char *data_disk,
                         const char *console_path,
                         int memory_mb,
                         int cpus,
                         int docker_port);

/// Waits until `dockerd` answers inside the guest.
/// Returns 0 when ready, negative on timeout or failure.
int stead_qemu_wait_ready(stead_qemu *instance, int timeout_ms);

/// Жив ли поток движка: 1 — работает, 0 — завершился (или экземпляра нет).
///
/// Нужен сторожу подъёма: смерть движка — это отказ, а не медленная загрузка.
/// Без этой пробы приложение видело только «демон не отвечает» и продолжало
/// крутить секунды (владелец: «больше 10 минут и никаких ошибок»).
int stead_qemu_is_alive(stead_qemu *instance);

/// Adds a TCP forward from the app's loopback to a port inside the guest.
/// `rule` uses QEMU's hostfwd syntax, e.g. `tcp:127.0.0.1:8082-:80`.
int stead_qemu_add_hostfwd(stead_qemu *instance, const char *rule);

/// Снимает TCP-проброс с телефона (`hostfwd_remove`).
/// `rule` — адрес на телефоне без гостевой части: `tcp:0.0.0.0:5230`.
int stead_qemu_remove_hostfwd(stead_qemu *instance, const char *rule);

/// Saves the machine state (QEMU `savevm`) and pauses.
int stead_qemu_savevm(stead_qemu *instance);

/// Снимает состояние машины в файл (QEMU `migrate` в `file:`), VCPU на время
/// снятия стоят. После съёмки гость остаётся в том состоянии, в котором его
/// застали: работал — продолжает, стоял на паузе в фоне — стоит до возврата на
/// экран (`ScenePark` снимает паузу сам). Возвращает 0 при успехе, -1 с
/// причиной в `stead_qemu_last_error`.
///
/// Файл состояния — единственный способ пережить перезапуск приложения:
/// второй `qemu_init` в том же процессе QEMU не переживает, а холодная
/// загрузка под интерпретатором идёт десятками секунд. Диски в файл не входят
/// — они открываются те же и в том же виде, поэтому данные не подменяются.
int stead_qemu_save_state(stead_qemu *instance, const char *path);

/// Следующий `stead_qemu_start` поднимется из файла состояния (`-incoming`).
void stead_qemu_set_restore_source(const char *path);

/// Путь к ISO 9660 `Store/oci.iso`: гость получает его как отдельный
/// read-only virtio-blk (`-drive ...,if=virtio,format=raw,readonly=on`).
/// NULL или "" — диска образов нет. Шина снимки не блокирует.
void stead_qemu_set_image_iso(const char *path);

/// Отменяет восстановление: следующий старт будет обычной загрузкой.
void stead_qemu_clear_restore_source(void);

/// Похож ли файл на состояние QEMU (первые байты `QEVM`). 1 — да.
///
/// `-incoming` с посторонним файлом QEMU завершает `exit()`'ом, поэтому файл
/// проверяется до запуска движка.
int stead_qemu_state_file_valid(const char *path);

/// Перезагружает гостя, не пересоздавая движок (QMP `system_reset`).
///
/// Это путь «Перезапустить среду», когда процесс движка жив: второй `qemu_init`
/// в том же процессе QEMU не переживает (abort на drive_config_groups).
/// Возвращает 0 при успехе, -1 если движок уже завершился или QMP молчит.
int stead_qemu_reset(stead_qemu *instance);

/// Ставит гостя на паузу и подтверждает её по `query-status`: VCPU стоят
/// (`paused`), память, диски и контейнеры остаются как были. Возвращает 0
/// только при подтверждённой паузе. `resume` возвращает гостя к работе без
/// холодной загрузки.
int stead_qemu_pause(stead_qemu *instance);

/// Снимает паузу, поставленную `stead_qemu_pause`.
int stead_qemu_resume(stead_qemu *instance);

/// Состояние гостя по QMP (`query-status`): `running`, `paused`, `inmigrate`…
///
/// Нужен после восстановления: `-incoming` поднимает машину в том состоянии,
/// в каком её сняли, а снимок снимается с поставленной на паузу машины.
/// Возвращает 0 и слово состояния в `out`, -1 — если монитор не ответил.
int stead_qemu_guest_status(stead_qemu *instance, char *out, size_t out_size);

/// Сбрасывает кэш диска данных `data` на диск (HMP `qemu-io "data" "flush"`).
///
/// Диск данных подключён с `cache=writeback`, поэтому перед записью в его
/// файл с iPhone-стороны (lwext4) нужно остановить VCPU (`stead_qemu_pause`)
/// и сбросить кэш QEMU. Возвращает 0 при успехе, -1 с причиной в
/// `stead_qemu_last_error`.
int stead_qemu_flush_data_disk(stead_qemu *instance);

/// Stops the guest and releases resources.
///
/// The engine thread is waited for at most `STEAD_STOP_TIMEOUT_MS` (20 s).
/// After the timeout the thread is cancelled, its listening ports (QMP and
/// hostfwd) are closed and the engine library is released, so a second Docker
/// can start in the same process. Returns 0 when the engine is gone.
int stead_qemu_stop(stead_qemu *instance);

/// Last error message for the calling thread.
const char *stead_qemu_last_error(void);

/// Машинный код последней ошибки: `timeout`, `no-space`, `engine-refused`,
/// `engine-gone`, `write-failed`, `need-qcow2`, `monitor-gone`, `cancelled`,
/// `unknown`.
///
/// `monitor-gone` — QMP-монитор не принял подключение за 5 с (главный поток
/// QEMU стоит): это не ответ движка «нельзя», а отсутствие ответа вовсе. По
/// нему приложение повторяет попытку и, если её нет, честно останавливает
/// среду с причиной.
///
/// Причину выбирает по нему приложение: разбирать текст движка регулярками —
/// значит терять причину при каждом изменении формулировки в QEMU.
const char *stead_qemu_last_error_code(void);

/// Версия QEMU, с которой собран движок: константа из QEMU-прослойки, не
/// требует dlopen и запуска ВМ.
const char *stead_qemu_version(void);

/// True when the engine dylibs load and export qemu_init/qemu_main_loop.
int stead_qemu_is_available(void);

#ifdef __cplusplus
}
#endif

#endif /* QEMUS_HIM_H */
