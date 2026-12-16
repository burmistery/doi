// Шов между приложением и QEMU.
//
// QEMU не линкуется в бинарник: iOS-сборка UTM кладёт движок в
// libqemu-aarch64-softmmu.dylib, поэтому загружаем его через dlopen из
// каталога приложения и вызываем qemu_init/qemu_main_loop. Это тот же путь,
// которым идёт сам UTM, и он не требует собирать QEMU под наш линковщик.
//
// Библиотеки обязаны лежать рядом с исполняемым файлом: пути внутри dylib
// переписаны на @loader_path (scripts/patch-dylibs.py).

#include "QEMUShim.h"

#include <dlfcn.h>
#if defined(__APPLE__)
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#endif
#include <fcntl.h>
#include <errno.h>
#include <netinet/in.h>
#include <limits.h>
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

#define STEAD_ERROR_MAX 512
#define STEAD_QEMU_LIBRARY "libqemu-aarch64-softmmu.dylib"

static char g_last_error[STEAD_ERROR_MAX];
/// Машинный код последней ошибки: приложение по нему выбирает причину для
/// журнала (`snapshot.save: отказ — код=timeout; ...`), а не разбирает текст.
static char g_last_error_code[64];
static char g_library_dir[PATH_MAX];
static char g_log_path[PATH_MAX];
static void *g_handle;

/// Файл состояния, из которого поднимется следующий запуск.
///
/// Параметр `-incoming` читается `qemu_init` один раз, поэтому путь нельзя
/// передать аргументом функции старта: `stead_qemu_start` остаётся прежним, а
/// решение «восстановиться» принимается вызовом `stead_qemu_set_restore_source`
/// до него.
static char g_restore_path[PATH_MAX];
static int g_restore_armed;

typedef void (*qemu_init_fn)(int argc, char **argv);
typedef int (*qemu_main_loop_fn)(void);

static void set_error(const char *message)
{
    snprintf(g_last_error, sizeof(g_last_error), "%s", message);
}

/// Ошибка с машинным кодом: код стабилен и попадает в журнал, текст — человеку.
static void set_failure(const char *code, const char *message)
{
    snprintf(g_last_error_code, sizeof(g_last_error_code), "%s", code != NULL ? code : "unknown");
    set_error(message);
}

const char *stead_qemu_last_error(void)
{
    return g_last_error;
}

const char *stead_qemu_last_error_code(void)
{
    return g_last_error_code[0] != '\0' ? g_last_error_code : "unknown";
}

void stead_qemu_set_library_dir(const char *directory)
{
    if (directory == NULL) {
        g_library_dir[0] = '\0';
        return;
    }
    snprintf(g_library_dir, sizeof(g_library_dir), "%s", directory);
}

/// Загружает движок один раз. Возвращает NULL и пишет причину в g_last_error.
static void *load_engine(void)
{
    if (g_handle != NULL) {
        return g_handle;
    }
    if (g_library_dir[0] == '\0') {
        set_error("не задан каталог с библиотеками Docker");
        return NULL;
    }

    char path[PATH_MAX];
    snprintf(path, sizeof(path), "%s/%s", g_library_dir, STEAD_QEMU_LIBRARY);

    // RTLD_GLOBAL: glib и pixman из состава движка должны видеть друг друга.
    g_handle = dlopen(path, RTLD_NOW | RTLD_GLOBAL);
    if (g_handle == NULL) {
        const char *reason = dlerror();
        char message[STEAD_ERROR_MAX];
        snprintf(message, sizeof(message), "не удалось загрузить Docker: %s",
                 reason != NULL ? reason : "неизвестная ошибка dlopen");
        set_error(message);
        return NULL;
    }
    return g_handle;
}

/// Версия QEMU, с которой собран движок (`libqemu-aarch64-softmmu.dylib`).
///
/// Константа прослойки, а не вызов в библиотеке: версия нужна экрану «О
/// программе» при выключенной среде, то есть без dlopen и запуска ВМ. При
/// обновлении движка строку обновить здесь.
#define STEAD_QEMU_VERSION "10.0.12"

const char *stead_qemu_version(void)
{
    return STEAD_QEMU_VERSION;
}

int stead_qemu_is_available(void)
{
    void *handle = load_engine();
    if (handle == NULL) {
        return 0;
    }
    return dlsym(handle, "qemu_init") != NULL && dlsym(handle, "qemu_main_loop") != NULL;
}

struct stead_qemu {
    pthread_t thread;
    /// Отметка «поток движка вышел». Нужна ограниченной остановке: `quit` может
    /// не дойти (QMP-монитор уже не принимает), и тогда ждать `pthread_join`
    /// без предела — значит навсегда занять очередь движка.
    pthread_mutex_t lock;
    pthread_cond_t finished_signal;
    int finished;
    char log_path[PATH_MAX];
    int docker_port;
    int monitor_port;
    int started;
    /// Съёмка состояния идёт прямо сейчас. Второй `migrate` в тот же файл
    /// писал бы поверх первого, и `.part` получался бы битым — а причина в
    /// журнале выглядела бы как «кто-то держит файл открытым».
    int saving;
};

/// Предел ожидания остановки движка. Продублирован в SteadCore
/// (`EngineStop.timeout`): там он объяснён человеку, здесь — исполняется.
///
/// 20 с, а не 5: `quit` и остановка гостя под TCI идут секундами, и короткий
/// предел обрывал остановку на живом движке — порты оставались занятыми.
#define STEAD_STOP_TIMEOUT_MS 20000

/// Движок, который ещё жив в этом процессе. Второй QEMU поднимать нельзя: он
/// занял бы те же порты (QMP-монитор и hostfwd Docker API), а на занятом порту
/// QEMU вызывает `exit()` — это смерть приложения, а не ошибка запуска.
static pthread_mutex_t g_running_lock = PTHREAD_MUTEX_INITIALIZER;
static stead_qemu *g_running;

/// `qemu_init` уже вызывался в этом процессе.
///
/// QEMU держит настройки дисков в статической таблице `drive_config_groups`
/// (в сборке 10.0.12 — четыре слота, `qemu_add_drive_opts` в
/// `system/qemu-options.c`). `qemu_init` заполняет все четыре при старте
/// (`qemu_legacy_drive_opts`, `qemu_common_drive_opts`, `qemu_drive_opts`,
/// `bdrv_runtime_opts`), поэтому **второй** `qemu_init` в той же загруженной
/// библиотеке зовёт `error_report("ran out of space in drive_config_groups")`
/// и `exit(1)`. В приложении, где QEMU живёт в одном процессе с интерфейсом,
/// это выглядит как вылет приложения при перезапуске Docker.
///
/// Значит, «сколько дисков можно передать» — вопрос не про наши `-drive`: их у
/// нас два и они всегда одни и те же (root + data). Ограничение одно и оно про
/// число инициализаций: одна на жизнь процесса, пока библиотека загружена.
static int g_qemu_initialised;

/// Статические таблицы QEMU (в том числе `drive_config_groups`) заполнены и
/// ещё находятся в процессе. Сбрасывается только когда образ библиотеки
/// действительно выгружен (`engine_image_loaded() == 0`): `dlclose` на iOS не
/// гарантирует выгрузку, а второй `qemu_init` поверх заполненных таблиц зовёт
/// `exit(1)` («ran out of space in drive_config_groups»).
static int g_static_tables_dirty;

/// Загружена ли ещё библиотека движка.
///
/// `dlclose` на iOS не всегда выгружает образ, а без выгрузки статические
/// таблицы QEMU остаются заполненными. Гадать нельзя: спрашиваем у dyld, есть
/// ли образ в процессе, — это и есть правда о том, можно ли начать заново.
static int engine_image_loaded(void)
{
#if defined(__APPLE__)
    uint32_t count = _dyld_image_count();
    for (uint32_t index = 0; index < count; index++) {
        const char *name = _dyld_get_image_name(index);
        if (name != NULL && strstr(name, STEAD_QEMU_LIBRARY) != NULL) {
            return 1;
        }
    }
    return 0;
#else
    return g_handle != NULL;
#endif
}

/// Находит в загруженном образе движка даже локальный (неэкспортируемый)
/// символ. На iOS `dlsym` видит только экспорт, а статические таблицы QEMU
/// (`vm_config_groups`, `qemu_opts_reset`) лежат в локальной таблице символов;
/// читаем её из `LC_SYMTAB` образа.
static void *engine_symbol(void *handle, const char *name)
{
    void *exported = dlsym(handle, name);
    if (exported != NULL) {
        return exported;
    }
#if defined(__APPLE__)
    char underscored[192];
    snprintf(underscored, sizeof(underscored), "_%s", name);
    uint32_t count = _dyld_image_count();
    for (uint32_t index = 0; index < count; index++) {
        const char *image_name = _dyld_get_image_name(index);
        if (image_name == NULL || strstr(image_name, STEAD_QEMU_LIBRARY) == NULL) {
            continue;
        }
        const struct mach_header_64 *header =
            (const struct mach_header_64 *)_dyld_get_image_header(index);
        if (header == NULL || header->magic != MH_MAGIC_64) {
            continue;
        }
        const struct load_command *command =
            (const struct load_command *)(header + 1);
        const struct symtab_command *symtab = NULL;
        uint64_t text_vmaddr = 0;
        int has_text = 0;
        for (uint32_t i = 0; i < header->ncmds; i++) {
            if (command->cmd == LC_SEGMENT_64) {
                const struct segment_command_64 *segment =
                    (const struct segment_command_64 *)command;
                if (strcmp(segment->segname, "__TEXT") == 0) {
                    text_vmaddr = segment->vmaddr;
                    has_text = 1;
                }
            } else if (command->cmd == LC_SYMTAB) {
                symtab = (const struct symtab_command *)command;
            }
            command = (const struct load_command *)((const char *)command
                                                    + command->cmdsize);
        }
        if (symtab == NULL || !has_text) {
            continue;
        }
        const struct nlist_64 *symbols =
            (const struct nlist_64 *)((const char *)header + symtab->symoff);
        const char *strings = (const char *)header + symtab->stroff;
        for (uint32_t i = 0; i < symtab->nsyms; i++) {
            uint32_t strx = symbols[i].n_un.n_strx;
            if (strx == 0 || strx >= symtab->strsize || symbols[i].n_value == 0) {
                continue;
            }
            if (strcmp(strings + strx, underscored) == 0) {
                return (void *)((const char *)header
                                + (symbols[i].n_value - text_vmaddr));
            }
        }
    }
#else
    (void)name;
#endif
    return NULL;
}

/// Готовит статику QEMU к повторному `qemu_init` в том же процессе.
///
/// `qemu_init` каждый раз заново регистрирует списки опций в
/// `vm_config_groups[48]`/`drive_config_groups[5]` и без очистки упирается в
/// `abort()` «ran out of space in ...». Возвращает 1, если таблицы очищены.
static int reset_engine_static_tables(void *handle)
{
    if (handle == NULL) {
        return 0;
    }
    typedef void (*qemu_opts_reset_fn)(void *list);
    qemu_opts_reset_fn opts_reset =
        (qemu_opts_reset_fn)engine_symbol(handle, "qemu_opts_reset");
    void **vm_groups = (void **)engine_symbol(handle, "vm_config_groups");
    void **drive_groups = (void **)engine_symbol(handle, "drive_config_groups");
    if (opts_reset == NULL || vm_groups == NULL || drive_groups == NULL) {
        fprintf(stderr, "Stead: не найдены таблицы опций QEMU для перезапуска\n");
        return 0;
    }
    for (int i = 0; i < 48 && vm_groups[i] != NULL; i++) {
        opts_reset(vm_groups[i]);
    }
    for (int i = 0; i < 5 && drive_groups[i] != NULL; i++) {
        opts_reset(drive_groups[i]);
    }
    memset(vm_groups, 0, sizeof(void *) * 48);
    memset(drive_groups, 0, sizeof(void *) * 5);

    // Списки `DeviceOption`/`ObjectOption` из разобранных аргументов QEMU не
    // освобождает после запуска: без очистки второй запуск добавит их повторно.
    void **device_opts = (void **)engine_symbol(handle, "device_opts");
    if (device_opts != NULL) {
        device_opts[0] = NULL;
        device_opts[1] = NULL;
    }
    void **object_opts = (void **)engine_symbol(handle, "object_opts");
    if (object_opts != NULL) {
        object_opts[0] = NULL;
        object_opts[1] = NULL;
    }
    return 1;
}

/// Аргументы потока QEMU вместе с указателем на сам экземпляр: поток должен
/// отметить своё завершение, иначе остановка ждёт его вечно.
struct run_context {
    stead_qemu *instance;
    int argc;
    char *argv[];
};

/// Поток движка вышел — будим ожидающих остановку и снимаем регистрацию.
static void mark_engine_finished(stead_qemu *instance)
{
    if (instance == NULL) {
        return;
    }
    pthread_mutex_lock(&instance->lock);
    instance->finished = 1;
    pthread_cond_broadcast(&instance->finished_signal);
    pthread_mutex_unlock(&instance->lock);

    pthread_mutex_lock(&g_running_lock);
    if (g_running == instance) {
        g_running = NULL;
    }
    pthread_mutex_unlock(&g_running_lock);
}

/// Ждёт выхода потока движка не дольше `timeout_ms`. 1 — вышел, 0 — нет.
static int wait_for_engine_exit(stead_qemu *instance, int timeout_ms)
{
    struct timespec deadline;
    clock_gettime(CLOCK_REALTIME, &deadline);
    deadline.tv_sec += timeout_ms / 1000;
    deadline.tv_nsec += (long)(timeout_ms % 1000) * 1000000L;
    if (deadline.tv_nsec >= 1000000000L) {
        deadline.tv_sec += 1;
        deadline.tv_nsec -= 1000000000L;
    }

    pthread_mutex_lock(&instance->lock);
    while (!instance->finished) {
        int rc = pthread_cond_timedwait(&instance->finished_signal, &instance->lock, &deadline);
        if (rc == ETIMEDOUT) {
            break;
        }
    }
    int finished = instance->finished;
    pthread_mutex_unlock(&instance->lock);
    return finished;
}

/// Каталог для файлов, которые движку нужно писать: сокет QMP и его stderr.
/// Бандл приложения доступен только на чтение, поэтому всё уходит туда же,
/// где лежит консоль гостя (Application Support/Guest).
static void work_directory_for(const char *console_path, char *out, size_t size)
{
    snprintf(out, size, "%s", console_path != NULL ? console_path : ".");
    char *slash = strrchr(out, '/');
    if (slash != NULL) {
        *slash = '\0';
    } else {
        snprintf(out, size, ".");
    }
}

/// Закрывает слушающие сокеты движка на его портах (QMP и hostfwd Docker API).
///
/// Принудительно завершённый поток оставляет свои дескрипторы в таблице
/// процесса; без их закрытия второй QEMU на том же порту позвал бы `exit()`.
/// Дескрипторы общие для процесса, поэтому найти их можно обходом таблицы:
/// `getsockname` + `SO_ACCEPTCONN`.
static void close_listening_ports(int first_port, int second_port)
{
    struct rlimit limit;
    int max_fd = 4096;
    if (getrlimit(RLIMIT_NOFILE, &limit) == 0 && limit.rlim_cur != RLIM_INFINITY) {
        max_fd = limit.rlim_cur > 65536 ? 65536 : (int)limit.rlim_cur;
    }
    for (int fd = 3; fd < max_fd; fd++) {
        struct sockaddr_in local;
        socklen_t length = sizeof(local);
        memset(&local, 0, sizeof(local));
        if (getsockname(fd, (struct sockaddr *)&local, &length) != 0) {
            continue;
        }
        if (local.sin_family != AF_INET) {
            continue;
        }
        int port = ntohs(local.sin_port);
        if (port != first_port && port != second_port) {
            continue;
        }
        int accepting = 0;
        socklen_t accepting_length = sizeof(accepting);
        if (getsockopt(fd, SOL_SOCKET, SO_ACCEPTCONN, &accepting, &accepting_length) != 0
            || !accepting) {
            continue;
        }
        close(fd);
    }
}

/// Освобождает загруженную библиотеку движка и разрешает следующий `qemu_init`.
///
/// `qemu_cleanup` зовётся в потоке движка после `qemu_main_loop` (см. `run_qemu`),
/// до `dlclose`: так его `blk_exp_close_all_type` попадает в домашний поток
/// AIO-контекста. Флаг инициализации снимается всегда: прежний отказ «второй Docker
/// в этом процессе не поднять» возвращал тупик «закройте приложение».
static void release_engine_handle(void)
{
    if (g_handle != NULL) {
        dlclose(g_handle);
        g_handle = NULL;
    }
    g_qemu_initialised = 0;
    if (!engine_image_loaded()) {
        g_static_tables_dirty = 0;
    }
}

/// Принудительно завершает поток движка после исчерпанного предела остановки.
///
/// Порядок: отмена потока (он ставит себя в асинхронную отмену при старте),
/// ограниченное ожидание выхода, закрытие его слушающих портов, снятие
/// регистрации `g_running`. Экземпляр не освобождается, если поток ещё жив:
/// он может писать в него при завершении.
/// Возвращает 1, если поток гарантированно завершён, 0 — если он ещё жив.
/// Второй QEMU в этом процессе при живом потоке запускать нельзя: это два
/// одновременно работающих движка (jetsam) и второй `qemu_init`
/// (`drive_config_groups`).
static int force_release_engine(stead_qemu *instance)
{
    if (instance == NULL) {
        return 1;
    }
    int exited = 1;
    if (instance->started) {
        pthread_cancel(instance->thread);
        if (wait_for_engine_exit(instance, 2000)) {
            pthread_join(instance->thread, NULL);
            instance->started = 0;
        } else {
            pthread_detach(instance->thread);
            exited = 0;
        }
        close_listening_ports(instance->monitor_port, instance->docker_port);
    }
    pthread_mutex_lock(&g_running_lock);
    if (g_running == instance) {
        g_running = NULL;
    }
    pthread_mutex_unlock(&g_running_lock);
    if (exited) {
        release_engine_handle();
    } else {
        // Поток ещё жив: выгружать код из-под него нельзя. Флаг снимаем,
        // порты закрыты, но повторный запуск в этом состоянии — последний
        // шанс, а не гарантия.
        g_qemu_initialised = 0;
    }
    if (exited && instance->finished) {
        pthread_cond_destroy(&instance->finished_signal);
        pthread_mutex_destroy(&instance->lock);
        free(instance);
    }
    return exited;
}

static void *run_qemu(void *opaque)
{
    pthread_setcanceltype(PTHREAD_CANCEL_ASYNCHRONOUS, NULL);
    struct run_context *context = (struct run_context *)opaque;
    stead_qemu *instance = context->instance;
    int argc = context->argc;
    char **argv = context->argv;

    void *handle = load_engine();
    if (handle == NULL) {
        // Движок не загрузился: отметить выход обязательно, иначе остановка
        // сочтёт поток застрявшим и откажет в следующем запуске.
        mark_engine_finished(instance);
        return NULL;
    }
    qemu_init_fn qemu_init = (qemu_init_fn)dlsym(handle, "qemu_init");
    qemu_main_loop_fn qemu_main_loop = (qemu_main_loop_fn)dlsym(handle, "qemu_main_loop");
    if (qemu_init == NULL || qemu_main_loop == NULL) {
        set_error("в Docker нет qemu_init/qemu_main_loop");
        mark_engine_finished(instance);
        return NULL;
    }

    // QEMU печатает причины отказа в stderr, а при фатальной ошибке вызывает
    // exit() — процесс исчезает без крэш-лога. Поэтому stdout/stderr уводим
    // в файл рядом с консолью гостя.
    if (g_log_path[0] != '\0') {
        int fd = open(g_log_path, O_CREAT | O_WRONLY | O_APPEND, 0644);
        if (fd >= 0) {
            dup2(fd, STDOUT_FILENO);
            dup2(fd, STDERR_FILENO);
            close(fd);
        }
    }

    // Отметка до вызова: с этого момента таблицы QEMU заполнены, и второй
    // `qemu_init` в этом процессе запрещён (см. `g_qemu_initialised`).
    g_qemu_initialised = 1;
    g_static_tables_dirty = 1;
    qemu_init(argc, argv);
    qemu_main_loop();
    // `qemu_cleanup` обязан идти в том же потоке, что и `qemu_init`: внутри
    // `blk_exp_close_all_type` стоит assert на домашний поток AIO-контекста.
    // Раньше cleanup звали из `release_engine_handle` уже из чужого потока —
    // крэш `in_aio_context_home_thread` при остановке (snapshot.reset, #27).
    typedef void (*qemu_cleanup_fn)(void);
    qemu_cleanup_fn qemu_cleanup = (qemu_cleanup_fn)dlsym(handle, "qemu_cleanup");
    if (qemu_cleanup != NULL) {
        qemu_cleanup();
    }
    mark_engine_finished(instance);
    return NULL;
}

/// Предел подключения к QMP-монитору.
///
/// `connect()` на loopback ждёт, пока соединение примет слушающий сокет, а
/// принимает его главный поток QEMU. Пока поток занят (гость пишет диск,
/// приложение приостановлено системой), подключение висит до системного
/// предела macOS — пауза в фоне возвращалась через 88 с с текстом
/// «QMP-монитор недоступен». Одно подключение ограничено половиной секунды,
/// а повторяем мы его до пяти секунд: перезапуск движка не должен сдаваться
/// после одной секунды, пока главный поток ещё занят.
#define STEAD_QMP_CONNECT_TIMEOUT_MS 500
#define STEAD_QMP_CONNECT_WAIT_MS 5000
#define STEAD_TCP_CONNECT_TIMEOUT_MS 1000

static void sleep_ms(int milliseconds);

/// Подключение к монитору с пределом ожидания: неблокирующий `connect`+`poll`.
/// Возвращает дескриптор в блокирующем режиме (дальше работают SO_RCVTIMEO и
/// SO_SNDTIMEO) или -1.
static int qmp_connect(int port, int timeout_ms)
{
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        return -1;
    }
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0) {
        close(fd);
        return -1;
    }

    struct sockaddr_in address;
    memset(&address, 0, sizeof(address));
    address.sin_family = AF_INET;
    address.sin_port = htons((uint16_t)port);
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

    if (connect(fd, (struct sockaddr *)&address, sizeof(address)) != 0) {
        if (errno != EINPROGRESS && errno != EWOULDBLOCK) {
            close(fd);
            return -1;
        }
        struct pollfd waiting = { fd, POLLOUT, 0 };
        int ready = poll(&waiting, 1, timeout_ms);
        if (ready <= 0) {
            close(fd);
            return -1;
        }
        int failure = 0;
        socklen_t length = sizeof(failure);
        if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &failure, &length) != 0 || failure != 0) {
            close(fd);
            return -1;
        }
    }
    // Обратно в блокирующий режим: ответы читаются с SO_RCVTIMEO.
    if (fcntl(fd, F_SETFL, flags) < 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static int64_t monotonic_ms(void)
{
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (int64_t)now.tv_sec * 1000 + now.tv_nsec / 1000000;
}

/// Ждёт отвечающий QMP-монитор до пяти секунд с повторами, в том числе начало
/// `qemu_init`: пока QEMU настраивает машину, слушающего сокета ещё нет, и
/// `connect` получает отказ. Возвращает годный дескриптор или -1 с причиной.
static int qmp_connect_with_retry(int port)
{
    int64_t deadline = monotonic_ms() + STEAD_QMP_CONNECT_WAIT_MS;
    int attempts = 0;
    while (1) {
        attempts++;
        int fd = qmp_connect(port, STEAD_QMP_CONNECT_TIMEOUT_MS);
        if (fd >= 0) {
            return fd;
        }
        int64_t now = monotonic_ms();
        if (now >= deadline) {
            break;
        }
        int64_t left = deadline - now;
        int pause = left < 100 ? (int)left : 100;
        if (pause > 0) {
            sleep_ms(pause);
        }
    }
    (void)attempts;
    set_failure("monitor-gone", "QMP-монитор не принял подключение за 5 с");
    return -1;
}

/// Читает из монитора одну строку JSON (до `\n`). Возвращает её длину, 0 — EOF
/// или таймаут, -1 — строка не влезла в буфер.
static int qmp_read_line(int fd, char *buffer, size_t size)
{
    size_t used = 0;
    while (used + 1 < size) {
        char byte = 0;
        ssize_t got = read(fd, &byte, 1);
        if (got <= 0) {
            break;
        }
        if (byte == '\n') {
            buffer[used] = '\0';
            return (int)used;
        }
        if (byte == '\r') {
            continue;
        }
        buffer[used++] = byte;
    }
    buffer[used] = '\0';
    if (used + 1 >= size) {
        return -1;
    }
    return (int)used;
}

/// Значение строкового поля ответа QMP; 0 — поля нет.
static int qmp_string_field(const char *json, const char *field, char *out, size_t size)
{
    char key[64];
    snprintf(key, sizeof(key), "\"%s\"", field);
    const char *position = strstr(json, key);
    if (position == NULL) {
        return 0;
    }
    const char *colon = strchr(position + strlen(key), ':');
    if (colon == NULL) {
        return 0;
    }
    const char *open = strchr(colon, '"');
    if (open == NULL) {
        return 0;
    }
    const char *close = strchr(open + 1, '"');
    if (close == NULL) {
        return 0;
    }
    size_t length = (size_t)(close - open - 1);
    if (length + 1 > size) {
        length = size - 1;
    }
    memcpy(out, open + 1, length);
    out[length] = '\0';
    return 1;
}

/// Код причины по тексту отказа движка: место на диске и права — единственное,
/// что различается словами самого QEMU.
static const char *code_for_text(const char *text)
{
    if (text == NULL) {
        return "engine-refused";
    }
    if (strstr(text, "No space left on device") != NULL || strstr(text, "ENOSPC") != NULL) {
        return "no-space";
    }
    if (strstr(text, "Permission denied") != NULL || strstr(text, "EACCES") != NULL) {
        return "write-failed";
    }
    if (strstr(text, "does not support snapshots") != NULL
        || strstr(text, "non-migratable") != NULL) {
        return "need-qcow2";
    }
    return "engine-refused";
}

/// Ошибка QMP: текст берётся из поля `desc`, если оно есть.
static void set_error_from_reply(const char *line)
{
    char desc[STEAD_ERROR_MAX];
    if (qmp_string_field(line, "desc", desc, sizeof(desc))) {
        set_failure(code_for_text(desc), desc);
        return;
    }
    set_failure(code_for_text(line), line);
}

/// Ждёт строку-ответ на отправленную команду, пропуская события QMP.
///
/// Событие (`"event"`) — не ответ: у него нет ни `return`, ни `error`. Пока
/// этого не было, `stop` и `migrate` оставляли в потоке `STOP`, а клиент
/// принимал за ответ следующий за ним мусор.
static int qmp_read_reply(int fd, char *buffer, size_t size)
{
    for (int attempt = 0; attempt < 32; attempt++) {
        int length = qmp_read_line(fd, buffer, size);
        if (length == 0) {
            set_failure("engine-refused", "QMP-монитор закрыл соединение, не ответив");
            return -1;
        }
        if (length < 0) {
            set_failure("engine-refused", "ответ QMP не влез в буфер");
            return -1;
        }
        if (strstr(buffer, "\"event\"") != NULL && strstr(buffer, "\"return\"") == NULL
            && strstr(buffer, "\"error\"") == NULL) {
            continue;
        }
        if (strstr(buffer, "\"error\"") != NULL) {
            set_error_from_reply(buffer);
            return -1;
        }
        if (strstr(buffer, "\"return\"") != NULL) {
            return 0;
        }
        // Не ответ и не событие — например, часть приветствия: пропускаем.
    }
    set_failure("engine-refused", "QMP не ответил на команду");
    return -1;
}

/// Отправляет одну команду в QMP-монитор и возвращает её ответ.
///
/// Монитор — TCP на loopback: unix-сокет не годится, у песочницы iOS путь
/// длиннее 104 байт, а это жёсткий предел sockaddr_un.
///
/// Разговор с QEMU состоит из трёх шагов, и путать их нельзя: монитор
/// здоровается сам, потом отвечает на `qmp_capabilities`, и только третья
/// строка — ответ на команду. Раньше клиент читал ровно одну строку после
/// рукопожатия и принимал её за ответ: `query-migrate` всегда возвращал пустое
/// подтверждение рукопожатия, съёмка состояния не видела ни `completed`, ни
/// `failed`, ждала три минуты и удаляла недописанный файл. Поэтому `vmstate.bin`
/// не появлялся никогда.
///
/// `out` (может быть NULL) получает сырой ответ целиком: по нему читается
/// статус миграции (`query-migrate`), а не только факт отказа.
static int qmp_exchange(int monitor_port, const char *command_json, char *out, size_t out_size)
{
    // Подключение — с пределом в секунду и одной быстрой повторной попыткой:
    // зависший `connect()` держал очередь движка почти полторы минуты, и всё
    // это время ни пауза, ни остановка не выполнялись.
    int fd = qmp_connect_with_retry(monitor_port);
    if (fd < 0) {
        return -1;
    }

    // Ответ монитора обязан прийти за секунды. Без этого подвисший QEMU
    // держал бы очередь движка вечно: пауза в фоне и остановка среды
    // вызываются оттуда, а не из UI-потока.
    struct timeval timeout = { 5, 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));

    char buffer[4096];

    // 1. Приветствие: монитор говорит первым, до любой команды.
    if (qmp_read_line(fd, buffer, sizeof(buffer)) <= 0 || strstr(buffer, "QMP") == NULL) {
        close(fd);
        set_failure("engine-refused", "QMP-монитор не поздоровался");
        return -1;
    }

    // 2. Рукопожатие: без него монитор не принимает команд. Ответ на него
    //    обязан быть прочитан здесь, иначе он станет «ответом на команду».
    const char *handshake = "{\"execute\":\"qmp_capabilities\"}\n";
    if (write(fd, handshake, strlen(handshake)) < 0) {
        close(fd);
        set_failure("engine-refused", "не удалось отправить QMP handshake");
        return -1;
    }
    if (qmp_read_reply(fd, buffer, sizeof(buffer)) != 0) {
        close(fd);
        return -1;
    }

    // 3. Команда и её ответ.
    if (write(fd, command_json, strlen(command_json)) < 0) {
        close(fd);
        set_failure("engine-refused", "не удалось отправить команду QMP");
        return -1;
    }
    int rc = qmp_read_reply(fd, buffer, sizeof(buffer));
    close(fd);
    if (out != NULL && out_size > 0) {
        snprintf(out, out_size, "%s", buffer);
    }
    return rc;
}

static int qmp_command(int monitor_port, const char *command_json)
{
    return qmp_exchange(monitor_port, command_json, NULL, 0);
}

stead_qemu *stead_qemu_start(const char *kernel,
                         const char *initramfs,
                         const char *disk,
                         const char *data_disk,
                         const char *images_disk,
                         const char *console_path,
                         int memory_mb,
                         int cpus,
                         int docker_port)
{
    if (kernel == NULL || initramfs == NULL || disk == NULL || data_disk == NULL
        || images_disk == NULL) {
        set_error("не переданы пути к ядру, initramfs или дискам");
        return NULL;
    }
    if (!stead_qemu_is_available()) {
        return NULL;
    }

    // Движок от прошлой попытки не вышел за предел остановки: поступаем с ним
    // так же, как `stead_qemu_stop` при таймауте — завершаем поток и
    // освобождаем порты. Второй Docker в этом процессе обязан подниматься,
    // тупика «закройте приложение» больше нет.
    pthread_mutex_lock(&g_running_lock);
    stead_qemu *running = g_running;
    pthread_mutex_unlock(&g_running_lock);
    if (running != NULL) {
        if (!force_release_engine(running)) {
            set_failure("engine-busy",
                        "Docker: предыдущий запуск ещё не завершился — второй запуск запрещён");
            return NULL;
        }
    }

    // Повторный запуск в том же процессе: образ движка iOS не выгружает,
    // поэтому чистим статические таблицы опций QEMU и списки аргументов, а
    // затем разрешаем новый `qemu_init`.
    if (g_qemu_initialised && engine_image_loaded()) {
        fprintf(stderr, "Stead: освобождаю движок перед повторным запуском\n");
        release_engine_handle();
    }
    if (g_static_tables_dirty && engine_image_loaded()) {
        void *handle = load_engine();
        if (handle == NULL) {
            return NULL;
        }
        if (!reset_engine_static_tables(handle)) {
            set_failure("engine-stale",
                        "движок не удалось подготовить к повторному запуску");
            return NULL;
        }
        g_static_tables_dirty = 0;
        g_qemu_initialised = 0;
        fprintf(stderr, "Stead: статика QEMU очищена для перезапуска\n");
    }

    stead_qemu *instance = calloc(1, sizeof(stead_qemu));
    if (instance == NULL) {
        set_error("нет памяти под состояние Docker");
        return NULL;
    }
    if (pthread_mutex_init(&instance->lock, NULL) != 0) {
        set_error("не удалось создать замок состояния Docker");
        free(instance);
        return NULL;
    }
    if (pthread_cond_init(&instance->finished_signal, NULL) != 0) {
        set_error("не удалось создать сигнал завершения Docker");
        pthread_mutex_destroy(&instance->lock);
        free(instance);
        return NULL;
    }
    instance->docker_port = docker_port;
    char work_dir[PATH_MAX];
    work_directory_for(console_path, work_dir, sizeof(work_dir));
    snprintf(instance->log_path, sizeof(instance->log_path), "%s/qemu.log", work_dir);
    snprintf(g_log_path, sizeof(g_log_path), "%s", instance->log_path);
    instance->monitor_port = docker_port + 1;

    char root_arg[PATH_MAX + 64];
    char data_arg[PATH_MAX + 64];
    char images_arg[PATH_MAX + 64];
    char kernel_arg[PATH_MAX + 16];
    char monitor_arg[PATH_MAX + 32];
    char netdev_arg[256];
    char serial_arg[PATH_MAX + 32];
    char incoming_arg[PATH_MAX + 64];
    char memory_arg[32];
    char smp_arg[32];

    snprintf(root_arg, sizeof(root_arg),
             "file=%s,if=virtio,format=raw,cache=writeback,id=root", disk);
    // Диск данных не входит во внутренние снапшоты: скачанные образы должны
    // пережить откат к снапшоту.
    snprintf(data_arg, sizeof(data_arg),
             "file=%s,if=virtio,format=raw,cache=writeback,snapshot=off,id=data", data_disk);
    // Диск образов (/var/lib/containerd в госте) — отдельный ext4-файл iPhone:
    // в снапшот ВМ не входит, правится с iPhone при остановленном Docker.
    snprintf(images_arg, sizeof(images_arg),
             "file=%s,if=virtio,format=raw,cache=writeback,snapshot=off,id=images", images_disk);
    snprintf(kernel_arg, sizeof(kernel_arg), "%s", kernel);
    snprintf(monitor_arg, sizeof(monitor_arg), "tcp:127.0.0.1:%d,server,nowait", instance->monitor_port);
    snprintf(netdev_arg, sizeof(netdev_arg),
             "user,id=net0,hostfwd=tcp:127.0.0.1:%d-:2375,hostfwd=tcp:127.0.0.1:%d-:2376",
             docker_port, docker_port + 2);
    snprintf(serial_arg, sizeof(serial_arg), "file:%s",
             console_path != NULL ? console_path : "/dev/null");
    snprintf(memory_arg, sizeof(memory_arg), "%d", memory_mb);
    snprintf(smp_arg, sizeof(smp_arg), "%d", cpus);

    const char *args[48];
    int argc = 0;
    args[argc++] = "qemu-system-aarch64";
    args[argc++] = "-M";
    args[argc++] = "virt";
    args[argc++] = "-cpu";
    args[argc++] = "max";
    args[argc++] = "-accel";
    args[argc++] = "tcg,thread=single";
    args[argc++] = "-smp";
    args[argc++] = smp_arg;
    args[argc++] = "-m";
    args[argc++] = memory_arg;
    args[argc++] = "-kernel";
    args[argc++] = kernel_arg;
    args[argc++] = "-initrd";
    args[argc++] = initramfs;
    args[argc++] = "-append";
    // Консоль ядра не подавляем: `quiet` скрывал и обычные сообщения, и
    // причину паники/перезагрузки, а журнал запусков видел только вывод OpenRC.
    args[argc++] = "console=ttyAMA0 root=/dev/vda rw loglevel=7";
    args[argc++] = "-drive";
    args[argc++] = root_arg;
    args[argc++] = "-drive";
    args[argc++] = data_arg;
    args[argc++] = "-drive";
    args[argc++] = images_arg;
    args[argc++] = "-netdev";
    args[argc++] = netdev_arg;
    args[argc++] = "-device";
    args[argc++] = "virtio-net-pci,netdev=net0";
    args[argc++] = "-display";
    args[argc++] = "none";
    args[argc++] = "-serial";
    args[argc++] = serial_arg;
    // Каталог с rom-файлами (efi-virtio.rom и прочие) — корень бандла:
    // QEMU без них отказывается создавать virtio-pci устройства.
    args[argc++] = "-L";
    args[argc++] = g_library_dir;
    args[argc++] = "-qmp";
    args[argc++] = monitor_arg;
    // Восстановление из файла состояния: гость продолжает с того места, на
    // котором его сняли. Диски открываются те же и в том же виде — в файл
    // состояния они не входят, поэтому данные не подменяются.
    if (g_restore_armed) {
        snprintf(incoming_arg, sizeof(incoming_arg), "file:%s", g_restore_path);
        args[argc++] = "-incoming";
        args[argc++] = incoming_arg;
    }
    // `-no-reboot` здесь ставить нельзя: с ним QMP `system_reset` (сброс среды в
    // текущем процессе) не перезагружает гостя, а завершает QEMU. Тогда сброс
    // оставляет приложение с мёртвым движком до перезапуска.
    args[argc] = NULL;

    // argv и сами строки копируются в один блок: поток получает свои данные и
    // не зависит от стека вызывающего. Строки важны не меньше указателей:
    // часть из них лежит в локальных буферах этой функции, и без копирования
    // QEMU читал бы освобождённый стек.
    size_t argv_bytes = sizeof(char *) * (size_t)(argc + 1);
    size_t strings_bytes = 0;
    for (int index = 0; index < argc; index++) {
        strings_bytes += strlen(args[index]) + 1;
    }
    void *context = calloc(1, sizeof(struct run_context) + argv_bytes + strings_bytes);
    if (context == NULL) {
        set_error("нет памяти под аргументы QEMU");
        pthread_cond_destroy(&instance->finished_signal);
        pthread_mutex_destroy(&instance->lock);
        free(instance);
        return NULL;
    }

    struct run_context *run = (struct run_context *)context;
    run->instance = instance;
    run->argc = argc;
    char **argv = run->argv;
    char *cursor = (char *)context + sizeof(struct run_context) + argv_bytes;
    for (int index = 0; index < argc; index++) {
        size_t length = strlen(args[index]) + 1;
        memcpy(cursor, args[index], length);
        argv[index] = cursor;
        cursor += length;
    }

    if (pthread_create(&instance->thread, NULL, run_qemu, context) != 0) {
        set_error("не удалось запустить поток QEMU");
        free(context);
        pthread_cond_destroy(&instance->finished_signal);
        pthread_mutex_destroy(&instance->lock);
        free(instance);
        return NULL;
    }
    instance->started = 1;
    pthread_mutex_lock(&g_running_lock);
    g_running = instance;
    pthread_mutex_unlock(&g_running_lock);
    return instance;
}

static int tcp_reachable(int port)
{
    // Тот же предел, что и у QMP: застой главного потока не должен вешать
    // проверку на системном пределе `connect()`.
    int fd = qmp_connect(port, STEAD_TCP_CONNECT_TIMEOUT_MS);
    if (fd < 0) {
        return 0;
    }
    close(fd);
    return 1;
}

int stead_qemu_wait_ready(stead_qemu *instance, int timeout_ms)
{
    if (instance == NULL) {
        set_error("Docker не запущен");
        return -1;
    }
    const int step_ms = 200;
    int waited = 0;
    while (waited < timeout_ms) {
        if (tcp_reachable(instance->docker_port)) {
            return 0;
        }
        struct timespec pause = { step_ms / 1000, (step_ms % 1000) * 1000000L };
        nanosleep(&pause, NULL);
        waited += step_ms;
    }
    set_error("dockerd не ответил за отведённое время");
    return -1;
}

int stead_qemu_is_alive(stead_qemu *instance)
{
    if (instance == NULL) {
        return 0;
    }
    pthread_mutex_lock(&instance->lock);
    int alive = !instance->finished;
    pthread_mutex_unlock(&instance->lock);
    return alive;
}

int stead_qemu_add_hostfwd(stead_qemu *instance, const char *rule)
{
    if (instance == NULL || rule == NULL) {
        set_error("некорректный вызов hostfwd");
        return -1;
    }
    char command[512];
    snprintf(command, sizeof(command),
             "{\"execute\":\"human-monitor-command\",\"arguments\":"
             "{\"command-line\":\"hostfwd_add net0 %s\"}}\n",
             rule);
    char reply[4096];
    int rc = qmp_exchange(instance->monitor_port, command, reply, sizeof(reply));
    if (rc != 0) {
        return rc;
    }
    // HMP сообщает об ошибке (порт уже занят, правило уже есть) текстом в
    // поле return, а не JSON-ошибкой QMP. Без этой проверки UI считал бы
    // проброс добавленным, хотя порт на телефоне не слушается.
    if (strstr(reply, "could not set up") != NULL || strstr(reply, "invalid") != NULL
        || strstr(reply, "failed") != NULL) {
        set_failure("hostfwd", reply);
        return -1;
    }
    return 0;
}

int stead_qemu_savevm(stead_qemu *instance)
{
    if (instance == NULL) {
        set_error("Docker не запущен");
        return -1;
    }
    return qmp_command(instance->monitor_port,
                       "{\"execute\":\"human-monitor-command\",\"arguments\":"
                       "{\"command-line\":\"savevm stead\"}}\n");
}

/// Предел снятия состояния.
///
/// Не «сколько жалко ждать», а сколько его **есть**: съёмка идёт в фоне, а iOS
/// снимает с приложения фоновое время примерно через тридцать секунд после
/// ухода в фон. Ждать дольше — значит заведомо получить оборванный `.part`,
/// который придётся выбросить. Гигабайт памяти пишется секунды, поэтому 25 с —
/// запас, а не потолок: не уложились — честная причина `timeout`, а не пустой
/// каталог.
#define STEAD_SNAPSHOT_TIMEOUT_MS 25000

static void sleep_ms(int milliseconds)
{
    struct timespec pause = { milliseconds / 1000, (long)(milliseconds % 1000) * 1000000L };
    nanosleep(&pause, NULL);
}

/// Статус миграции: 1 — закончена, 0 — идёт, -1 — отказ.
static int migration_status(int monitor_port)
{
    char response[4096];
    if (qmp_exchange(monitor_port, "{\"execute\":\"query-migrate\"}\n",
                     response, sizeof(response)) != 0) {
        return -1;
    }
    char status[32];
    if (!qmp_string_field(response, "status", status, sizeof(status))) {
        // До первой миграции статуса нет вовсе: `query-migrate` отвечает `{}`.
        return 0;
    }
    if (strcmp(status, "completed") == 0) {
        return 1;
    }
    if (strcmp(status, "failed") == 0 || strcmp(status, "cancelled") == 0) {
        // Причина отказа уже в ответе: её и показываем, а не «не удалось».
        char reason[STEAD_ERROR_MAX];
        if (qmp_string_field(response, "error-desc", reason, sizeof(reason))) {
            set_failure(code_for_text(reason), reason);
        } else {
            set_failure("write-failed", response);
        }
        return -1;
    }
    return 0;
}

/// Слово состояния гостя из ответа `query-status`: `running`, `paused`,
/// `inmigrate`… Возвращает 1, если слово найдено.
///
/// Разбор один на все вопросы о состоянии: `machine_running` решает по нему
/// «работала ли машина», а снятие паузы после восстановления — «пора ли
/// посылать `cont`». Два разбора одного ответа разошлись бы формулировками.
static int guest_status_word(const char *response, char *out, size_t out_size)
{
    const char *key = strstr(response, "\"status\"");
    if (key == NULL) {
        return 0;
    }
    const char *colon = strchr(key, ':');
    if (colon == NULL) {
        return 0;
    }
    colon++;
    while (*colon == ' ') {
        colon++;
    }
    if (*colon != '"') {
        return 0;
    }
    colon++;
    const char *end = strchr(colon, '"');
    if (end == NULL) {
        return 0;
    }
    size_t length = (size_t)(end - colon);
    if (length + 1 > out_size) {
        length = out_size - 1;
    }
    memcpy(out, colon, length);
    out[length] = '\0';
    return 1;
}

/// Работала ли машина до съёмки.
///
/// `stop` перед миграцией останавливает VCPU, но вернуть `cont` нужно только
/// тогда, когда гость не стоял на паузе сам: в фоне его уже поставили на
/// паузу, и `cont` после съёмки снова заставлял бы эмулятор жечь CPU в
/// фоне — за это система убивает приложение по watchdog (`0x8BADF00D`).
///
/// Ответ: 1 — работала, 0 — стояла, -1 — спросить не удалось.
static int machine_running(int monitor_port)
{
    char response[4096];
    if (qmp_exchange(monitor_port, "{\"execute\":\"query-status\"}\n",
                     response, sizeof(response)) != 0) {
        return -1;
    }
    char word[32];
    if (!guest_status_word(response, word, sizeof(word))) {
        return -1;
    }
    if (strcmp(word, "running") == 0) {
        return 1;
    }
    static const char *stopped[] = {
        "paused", "inmigrate", "prelaunch",
        "postmigrate", "finish-migrate", "save-vm",
    };
    for (size_t index = 0; index < sizeof(stopped) / sizeof(stopped[0]); index++) {
        if (strcmp(word, stopped[index]) == 0) {
            return 0;
        }
    }
    return -1;
}

/// Просит гостя сбросить изменённые данные на диск (`sync` по каналу
/// управления на порту 2376, проброшенном через hostfwd). Best-effort:
/// вызывается перед остановкой VCPU (пауза/снимок/остановка), чтобы на vdb не
/// оставался грязный журнал после жёсткой остановки. Ошибка не срывает
/// остановку — только строка в stderr.
static int request_guest_sync(stead_qemu *instance)
{
    if (instance == NULL) {
        return -1;
    }
    int fd = qmp_connect(instance->docker_port + 2, 500);
    if (fd < 0) {
        fprintf(stderr, "Stead: канал sync недоступен перед остановкой гостя\n");
        return -1;
    }
    const char request[] = "sync\n";
    if (write(fd, request, sizeof(request) - 1) != (ssize_t)(sizeof(request) - 1)) {
        close(fd);
        fprintf(stderr, "Stead: не удалось отправить sync гостю\n");
        return -1;
    }
    struct pollfd waiting = { fd, POLLIN, 0 };
    char reply[32] = { 0 };
    int ok = 0;
    if (poll(&waiting, 1, 2000) > 0) {
        ssize_t got = read(fd, reply, sizeof(reply) - 1);
        if (got > 0 && strstr(reply, "ok") != NULL) {
            ok = 1;
        }
    }
    close(fd);
    if (!ok) {
        fprintf(stderr, "Stead: гость не подтвердил sync перед остановкой\n");
        return -1;
    }
    return 0;
}

/// Съёмка состояния после всех проверок: пауза, `migrate` в файл, ожидание.
///
/// Вызывается только из `stead_qemu_save_state` — она держит отметку «съёмка
/// идёт» и снимает её на любом выходе, включая отказы.
static int save_state_body(stead_qemu *instance, const char *path)
{
    // Файл от прошлой попытки мог остаться, и его мог держать открытым кто
    // угодно (прошлый QEMU, недописанный `migrate`, внешний инструмент).
    // `unlink` здесь не просто «убрать мусор»: удалённый файл перестаёт быть
    // общим — старый дескриптор продолжает писать в освобождённый inode, а наш
    // новый файл с этим именем никто не тронет. Поэтому «кто-то держит файл
    // открытым на запись» больше не может испортить новую попытку.
    unlink(path);

    // Прошлая миграция могла оставить машину в состоянии «paused due to
    // previous migration» — QEMU отказывает в новом migrate. Снимаем остаток
    // миграции до паузы и съёмки.
    (void)qmp_command(instance->monitor_port, "{\"execute\":\"migrate_cancel\"}\n");
    g_last_error_code[0] = '\0';
    g_last_error[0] = '\0';

    // Запоминаем, стоял ли гость на паузе до съёмки: от этого зависит, надо ли
    // возвращать его в работу. В фоне он уже на паузе, и `cont` был бы ошибкой.
    const int was_running = machine_running(instance->monitor_port);
    // До остановки VCPU просим гостя сбросить данные на носитель: снимок
    // пишется с остановленной машиной, и без sync на vdb оставался грязный
    // журнал, который потом чинился ext4lazyinit'ом десятки секунд.
    if (was_running != 0) {
        (void)request_guest_sync(instance);
    }

    // VCPU останавливаем до миграции: иначе в файл попадает память, которую
    // гость продолжает менять, — восстановление из такого снимка это лотерея.
    //
    // Побочное следствие: вместе с памятью QEMU пишет и состояние машины
    // (`paused`), а `-incoming` поднимает её в нём же. Поэтому после
    // восстановления паузу снимают явно (`cont`): без этого гость стоит,
    // VCPU не запускаются, и `dockerd` не отвечает никогда.
    if (qmp_command(instance->monitor_port, "{\"execute\":\"stop\"}\n") != 0) {
        return -1;
    }

    // Состояние машины в файл, а не в образ диска: `savevm` требует qcow2, а
    // диски здесь raw, и менять формат ради снимка — отдельное решение.
    char command[PATH_MAX + 128];
    snprintf(command, sizeof(command),
             "{\"execute\":\"migrate\",\"arguments\":{\"uri\":\"file:%s\"}}\n", path);
    if (qmp_command(instance->monitor_port, command) != 0) {
        // Отказ migrate тоже мог оставить машину в migration-paused: снимаем
        // остаток миграции, иначе следующий снимок упадёт так же.
        (void)qmp_command(instance->monitor_port, "{\"execute\":\"migrate_cancel\"}\n");
        if (was_running != 0) {
            qmp_command(instance->monitor_port, "{\"execute\":\"cont\"}\n");
        }
        unlink(path);
        return -1;
    }

    int waited = 0;
    int status = 0;
    while (waited < STEAD_SNAPSHOT_TIMEOUT_MS) {
        status = migration_status(instance->monitor_port);
        if (status != 0) {
            break;
        }
        sleep_ms(250);
        waited += 250;
    }
    if (status != 1) {
        qmp_command(instance->monitor_port, "{\"execute\":\"migrate_cancel\"}\n");
        if (was_running != 0) {
            qmp_command(instance->monitor_port, "{\"execute\":\"cont\"}\n");
        }
        unlink(path);
        if (status == 0) {
            // Своего кода у молчания движка нет: файл недописан, а причина —
            // время. Причину отказа (`status == -1`) уже выставил `query-migrate`.
            set_failure("timeout",
                        "состояние снимается дольше 25 с — недописанный файл удалён");
        }
        return -1;
    }

    // Гость остаётся в том состоянии, в котором его застали: работал — работаем
    // дальше, стоял на паузе в фоне — стоит до возврата на экран (паузу
    // снимет приложение, когда понадобится).
    if (was_running != 0) {
        qmp_command(instance->monitor_port, "{\"execute\":\"cont\"}\n");
    }
    return 0;
}

/// Снимает проброс порта с телефона (`hostfwd_remove`).
///
/// Удалённый контейнер не должен держать номер на телефоне: QEMU слушает порт
/// сам, и новый сервис на тот же номер получал бы «порт занят», хотя в Docker
/// такого контейнера уже нет. `rule` — `tcp:0.0.0.0:5230`, без гостевой части:
/// снимаем по адресу на телефоне.
int stead_qemu_remove_hostfwd(stead_qemu *instance, const char *rule)
{
    if (instance == NULL || rule == NULL) {
        set_error("некорректный вызов hostfwd");
        return -1;
    }
    char command[512];
    snprintf(command, sizeof(command),
             "{\"execute\":\"human-monitor-command\",\"arguments\":"
             "{\"command-line\":\"hostfwd_remove net0 %s\"}}\n",
             rule);
    return qmp_command(instance->monitor_port, command);
}

/// Снимает состояние машины в файл: одно состояние, один файл, одна съёмка.
///
/// Проверки перед работой отвечают на вопрос «кто вообще пишет этот файл»:
/// движок прошлого запуска, ещё не остановленный (тогда правильный порядок —
/// сначала `stead_qemu_stop`), или параллельная съёмка в тот же файл. Обе
/// причины называют себя кодом, а не превращаются в «не удалось».
int stead_qemu_save_state(stead_qemu *instance, const char *path)
{
    // Код прошлой ошибки не должен пережить эту попытку: иначе удачная съёмка
    // оставит рядом с собой чужую причину.
    g_last_error_code[0] = '\0';
    if (instance == NULL || path == NULL) {
        set_failure("engine-gone", "не передано состояние Docker или файл для него");
        return -1;
    }
    // Второй QEMU в этом процессе жить не может (`stead_qemu_start` отказывает),
    // но экземпляр прошлого запуска мог не выйти за предел остановки. Тогда
    // писать файл будет не тот движок, которому мы послали паузу.
    pthread_mutex_lock(&g_running_lock);
    stead_qemu *running = g_running;
    pthread_mutex_unlock(&g_running_lock);
    if (running != NULL && running != instance) {
        set_failure("engine-stale",
                    "Docker прошлого запуска ещё не остановлен — состояние не снять");
        return -1;
    }
    if (!stead_qemu_is_alive(instance)) {
        set_failure("engine-gone", "Docker завершился — состояние не снять");
        return -1;
    }

    pthread_mutex_lock(&instance->lock);
    int busy = instance->saving;
    if (!busy) {
        instance->saving = 1;
    }
    pthread_mutex_unlock(&instance->lock);
    if (busy) {
        set_failure("busy", "прошлая съёмка состояния ещё идёт");
        return -1;
    }

    int result = save_state_body(instance, path);

    pthread_mutex_lock(&instance->lock);
    instance->saving = 0;
    pthread_mutex_unlock(&instance->lock);
    return result;
}

void stead_qemu_set_restore_source(const char *path);
void stead_qemu_clear_restore_source(void);

void stead_qemu_set_restore_source(const char *path)
{
    if (path == NULL) {
        stead_qemu_clear_restore_source();
        return;
    }
    snprintf(g_restore_path, sizeof(g_restore_path), "%s", path);
    g_restore_armed = 1;
}

void stead_qemu_clear_restore_source(void)
{
    g_restore_armed = 0;
    g_restore_path[0] = '\0';
}

/// Похож ли файл на состояние QEMU: первые четыре байта — `QEVM`.
///
/// Проверка дешёвая, но нужная: `-incoming` с посторонним файлом QEMU не
/// отвергает словами, а вызывает `exit()` — приложение исчезло бы без строки
/// на экране. Не сошлось — честный холодный старт.
int stead_qemu_state_file_valid(const char *path)
{
    if (path == NULL) {
        set_error("не передан файл состояния");
        return 0;
    }
    FILE *file = fopen(path, "rb");
    if (file == NULL) {
        set_error("файла состояния нет");
        return 0;
    }
    unsigned char magic[4] = { 0, 0, 0, 0 };
    size_t got = fread(magic, 1, sizeof(magic), file);
    fclose(file);
    if (got != sizeof(magic) || magic[0] != 'Q' || magic[1] != 'E'
        || magic[2] != 'V' || magic[3] != 'M') {
        set_error("файл состояния повреждён");
        return 0;
    }
    return 1;
}

/// Перезагрузка гостя без пересоздания движка: `system_reset` в QMP.
///
/// Нужна «Перезапустить среду» из состояния `failed`, когда движок жив:
/// второй `qemu_init` в том же процессе невозможен — QEMU вызывает `abort()`
/// («ran out of space in drive_config_groups»), а сброс машины начинает
/// загрузку с того же процесса и того же образа.
int stead_qemu_reset(stead_qemu *instance)
{
    if (instance == NULL) {
        set_error("Docker не запущен");
        return -1;
    }
    if (!stead_qemu_is_alive(instance)) {
        set_error("Docker уже завершился — перезагрузка невозможна");
        return -1;
    }
    return qmp_command(instance->monitor_port, "{\"execute\":\"system_reset\"}\n");
}

/// Ставит гостя на паузу и **подтверждает** её по `query-status`.
///
/// Ответ `return` на `stop` — ещё не доказательство, что VCPU встали: без
/// подтверждённого `paused` приложение считает гостя на паузе, система
/// усыпляет процесс, а гость остаётся с остановленным CPU — это и даёт
/// `soft lockup` при возврате. Поэтому после `stop` спрашиваем состояние и
/// повторяем команду, пока не увидим `paused`.
int stead_qemu_pause(stead_qemu *instance)
{
    if (instance == NULL) {
        set_error("Docker не запущен");
        return -1;
    }
    // Сначала sync гостя, потом stop VCPU: пауза не должна оставлять
    // недописанные блоки на диске данных (см. request_guest_sync).
    if (machine_running(instance->monitor_port) != 0) {
        (void)request_guest_sync(instance);
    }
    for (int attempt = 0; attempt < 3; attempt++) {
        if (qmp_command(instance->monitor_port, "{\"execute\":\"stop\"}\n") != 0) {
            return -1;
        }
        for (int check = 0; check < 4; check++) {
            char response[4096];
            if (qmp_exchange(instance->monitor_port,
                             "{\"execute\":\"query-status\"}\n",
                             response, sizeof(response)) == 0) {
                char word[32];
                if (guest_status_word(response, word, sizeof(word))) {
                    if (strcmp(word, "paused") == 0) {
                        return 0;
                    }
                    if (strcmp(word, "running") != 0) {
                        break;
                    }
                }
            }
            sleep_ms(50);
        }
    }
    set_failure("pause-unconfirmed", "гость не подтвердил паузу после stop");
    return -1;
}

/// Снимает паузу (`cont`) и **подтверждает** `running` по `query-status`.
///
/// Возврат из фона не должен считать гостя ожившим по одному `return` на
/// `cont`: если VCPU не пошли, приложение обязано узнать это здесь, а не
/// получить «Docker не отвечает» через минуту. Уже работающий гость — не
/// ошибка (после `system_reset` или повторного `cont`).
int stead_qemu_resume(stead_qemu *instance)
{
    if (instance == NULL) {
        set_error("Docker не запущен");
        return -1;
    }
    for (int attempt = 0; attempt < 3; attempt++) {
        char response[4096];
        char word[32];
        if (qmp_exchange(instance->monitor_port,
                         "{\"execute\":\"query-status\"}\n",
                         response, sizeof(response)) != 0) {
            return -1;
        }
        if (guest_status_word(response, word, sizeof(word))
            && strcmp(word, "running") == 0) {
            return 0;
        }
        (void)qmp_command(instance->monitor_port, "{\"execute\":\"cont\"}\n");
        for (int check = 0; check < 10; check++) {
            if (qmp_exchange(instance->monitor_port,
                             "{\"execute\":\"query-status\"}\n",
                             response, sizeof(response)) != 0) {
                return -1;
            }
            if (guest_status_word(response, word, sizeof(word))
                && strcmp(word, "running") == 0) {
                return 0;
            }
            sleep_ms(50);
        }
    }
    set_failure("resume-unconfirmed", "гость не подтвердил запуск после cont");
    return -1;
}

/// Состояние гостя по QMP: `running`, `paused`, `inmigrate`…
///
/// Сама команда не решает, что делать, — она только отвечает, что видит.
/// Решение «пора ли посылать `cont`» принимает правило `RestoreResume` в ядре:
/// там его видно в тестах, здесь — только монитор.
///
/// Возвращает 0 и слово состояния, -1 — если монитор не ответил.
int stead_qemu_guest_status(stead_qemu *instance, char *out, size_t out_size)
{
    if (instance == NULL) {
        set_error("Docker не запущен");
        return -1;
    }
    if (out == NULL || out_size == 0) {
        set_error("некуда положить состояние гостя");
        return -1;
    }
    char response[4096];
    if (qmp_exchange(instance->monitor_port, "{\"execute\":\"query-status\"}\n",
                     response, sizeof(response)) != 0) {
        return -1;
    }
    if (!guest_status_word(response, out, out_size)) {
        set_error("QMP не назвал состояние гостя");
        return -1;
    }
    return 0;
}

/// Сбрасывает кэш диска данных `data` на диск после остановки VCPU.
///
/// Диск `data` подключён с `cache=writeback` (shim.c, `-drive ... id=data`),
/// поэтому данные, которые гость успел записать, могут лежать в кэше QEMU.
/// Пока их не сбросить, запись в файл диска с iPhone-стороны (lwext4)
/// конкурирует с кэшем QEMU. Вызывать только когда гость стоит на паузе
/// (`stead_qemu_pause`). Через HMP `qemu-io "data" "flush"`: пустой `return` —
/// успех, непустой `return` — текст ошибки qemu-io.
int stead_qemu_flush_disk(stead_qemu *instance, const char *disk_id)
{
    if (instance == NULL) {
        set_error("Docker не запущен");
        return -1;
    }
    if (disk_id == NULL || disk_id[0] == '\0') {
        set_error("не указан диск для сброса кэша");
        return -1;
    }
    if (!stead_qemu_is_alive(instance)) {
        set_error("Docker уже завершился — сброс диска данных невозможен");
        return -1;
    }
    char command[512];
    snprintf(command, sizeof(command),
             "{\"execute\":\"human-monitor-command\",\"arguments\":"
             "{\"command-line\":\"qemu-io \\\"%s\\\" \\\"flush\\\"\"}}\n",
             disk_id);
    char response[4096];
    if (qmp_exchange(instance->monitor_port, command, response, sizeof(response)) != 0) {
        return -1;
    }
    char value[STEAD_ERROR_MAX];
    if (qmp_string_field(response, "return", value, sizeof(value)) && value[0] != '\0') {
        set_failure(code_for_text(value), value);
        return -1;
    }
    return 0;
}

int stead_qemu_flush_data_disk(stead_qemu *instance)
{
    return stead_qemu_flush_disk(instance, "data");
}

int stead_qemu_flush_images_disk(stead_qemu *instance)
{
    return stead_qemu_flush_disk(instance, "images");
}

int stead_qemu_stop(stead_qemu *instance)
{
    if (instance == NULL) {
        return 0;
    }
    if (instance->started) {
        // Перед остановкой движка просим гостя сбросить диск данных: `quit`
        // завершает QEMU сразу, без гостевого shutdown.
        if (machine_running(instance->monitor_port) != 0) {
            (void)request_guest_sync(instance);
        }
        // `quit` может не дойти: QMP-монитор уже не принимает подключение, и
        // тогда поток QEMU не выйдет сам. Ждём его с пределом — без предела
        // `pthread_join` занимал очередь движка навсегда, и приложение не могло
        // ни остановиться, ни загрузиться заново.
        qmp_command(instance->monitor_port, "{\"execute\":\"quit\"}\n");
        if (!wait_for_engine_exit(instance, STEAD_STOP_TIMEOUT_MS)) {
            char message[STEAD_ERROR_MAX];
            snprintf(message, sizeof(message),
                     "Docker не остановился (таймаут %d с) — завершаю поток принудительно",
                     STEAD_STOP_TIMEOUT_MS / 1000);
            set_failure("stop-forced", message);
            fprintf(stderr, "Stead: %s\n", message);
            // Принудительное завершение: отмена потока, закрытие его портов и
            // освобождение библиотеки. Возвращаем успех — движок остановлен,
            // следующий запуск в этом же процессе обязан работать.
            force_release_engine(instance);
            return 0;
        }
        pthread_join(instance->thread, NULL);
    }
    pthread_mutex_lock(&g_running_lock);
    if (g_running == instance) {
        g_running = NULL;
    }
    pthread_mutex_unlock(&g_running_lock);
    pthread_cond_destroy(&instance->finished_signal);
    pthread_mutex_destroy(&instance->lock);
    free(instance);
    // Движок выгружается: его статические таблицы (например
    // drive_config_groups в vl.c) рассчитаны на один `qemu_init` за жизнь
    // процесса, и второй запуск в той же загруженной библиотеке зовёт
    // abort() при нажатии «Перезапустить среду».
    // `qemu_cleanup` + dlclose дают следующему запуску чистые глобальные
    // переменные; если образ всё же остался в процессе, флаг снимается:
    // второй Docker в этом процессе должен подниматься.
    release_engine_handle();
    return 0;
}
