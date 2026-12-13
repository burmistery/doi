#ifndef QEMUS_HIM_H
#define QEMUS_HIM_H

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

/// Sets the directory of app-owned volumes (one shared 9p export).
///
/// Passed by the app (`Store/volumes` in the sandbox): the guest sees the whole
/// directory as `/mnt/stead-volumes`, each volume is a subdirectory. NULL (or a
/// never-set value) starts QEMU without `-virtfs`: the guest still boots, it
/// just has no volumes.
void stead_qemu_set_volumes_dir(const char *directory);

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

/// Останавливает VCPU гостя: память остаётся занятой, работа не идёт.
///
/// Это нужно для фона: пока процесс жив, эмулятор с двумя ядрами жжёт CPU,
/// телефон греется и троттлит, а сторожа сцен iOS убивает приложение за то,
/// что оно не успело отрисовать кадр (`0x8BADF00D`). `resume` возвращает
/// гостя к работе без холодной загрузки.
int stead_qemu_pause(stead_qemu *instance);

/// Снимает паузу, поставленную `stead_qemu_pause`.
int stead_qemu_resume(stead_qemu *instance);

/// Stops the guest and releases resources.
///
/// The engine thread is waited for at most `STEAD_STOP_TIMEOUT_MS` (5 s): a
/// QEMU that no longer answers QMP never exits by itself, and an endless
/// `pthread_join` would block the engine queue forever — no stop, no restart.
/// Returns 0 when the engine is gone, -1 when the wait timed out (the instance
/// stays allocated and a second engine is refused for this process).
int stead_qemu_stop(stead_qemu *instance);

/// Last error message for the calling thread.
const char *stead_qemu_last_error(void);

/// True when the engine dylibs load and export qemu_init/qemu_main_loop.
int stead_qemu_is_available(void);

/// Можно ли звать `qemu_init` прямо сейчас: 1 — да, 0 — нельзя.
///
/// QEMU не переживает второй `qemu_init` в том же образе библиотеки: его
/// статические таблицы (`drive_config_groups`) рассчитаны на один запуск, и
/// повторный зовёт `abort()` — крэш 13.12 12:26 при нажатии «Перезапустить
/// среду». Поэтому запуск спрашивает шов заранее. Ответ «да» означает, что шов
/// может начать с чистых таблиц: либо библиотеку удалось выгрузить, либо он
/// загрузит запасной образ движка из бандла (`libqemu-aarch64-softmmu-2.dylib`,
/// кладётся при сборке). Ответ «нет» — запасного образа нет или он уже
/// использован: тогда человеку честно говорят «закройте приложение и откройте
/// заново».
int stead_qemu_can_start_again(void);

/// Что получилось при последней выгрузке библиотеки движка или при выборе
/// запасного образа — строка для журнала запуска. Пустая — ничего не было.
const char *stead_qemu_last_unload_report(void);

#ifdef __cplusplus
}
#endif

#endif /* QEMUS_HIM_H */
