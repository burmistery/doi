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
#include <fcntl.h>
#include <errno.h>
#include <mach-o/dyld.h>
#include <netinet/in.h>
#include <limits.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

#define STEAD_ERROR_MAX 512
#define STEAD_QEMU_LIBRARY "libqemu-aarch64-softmmu.dylib"

static char g_last_error[STEAD_ERROR_MAX];
static char g_library_dir[PATH_MAX];
static char g_volumes_dir[PATH_MAX];
static char g_log_path[PATH_MAX];
static void *g_handle;

/// `qemu_init` уже звался в том образе библиотеки, который сейчас в памяти.
///
/// QEMU рассчитывает свои статические таблицы (`drive_config_groups`,
/// `vm_config_groups` в `util/qemu-config.c`) на один запуск за жизнь образа:
/// второй `qemu_init` на них зовёт `abort()` — крэш 13.12 12:26, стек
/// `qemu_add_drive_opts.cold.1`. Снимает флаг только доказательство, что
/// следующий `dlopen` вернёт другой образ.
static int g_image_dirty;
/// Выгрузка подтверждена: следующий `dlopen` вернёт не тот же образ.
static int g_image_reloadable = 1;
/// Что получилось при последней выгрузке — для журнала запуска.
static char g_unload_report[STEAD_ERROR_MAX];
/// Каталог для журнала перезапуска: рядом с журналом запуска, там же, где QEMU
/// пишет консоль гостя (бандл приложения только для чтения).
static char g_work_dir[PATH_MAX];
/// Запасной образ движка уже загружался: второго в бандле нет, а этот в памяти
/// останется до конца процесса.
static int g_spare_used;
/// Запасной образ движка, который кладётся в бандл рядом с основным при сборке
/// (`scripts/fetch-engine.sh`, `App/xtool.yml`). Каждый такой файл — ещё один
/// шанс поднять среду в этом же процессе приложения: iOS загруженный образ не
/// выгружает, а второй образ dyld со своими статическими таблицами — грузит.
#define STEAD_QEMU_SPARE_LIBRARY "libqemu-aarch64-softmmu-2.dylib"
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
/// Парная уборка к `qemu_init`: в обычном QEMU её зовёт `main()` сразу после
/// `qemu_main_loop`, и без неё закрытые монитор, chardev и сетевые устройства
/// остаются в глобальных таблицах движка (порты заняты, сокеты висят), а
/// следующий запуск в этом процессе упирается в них.
typedef void (*qemu_cleanup_fn)(int, int);

static void set_error(const char *message)
{
    snprintf(g_last_error, sizeof(g_last_error), "%s", message);
}

/// Пишет строку в «журнал перезапуска» рядом с образами среды.
///
/// `qemu.log` при ручном перезапуске удаляется (в нём был лог упавшего движка),
/// а причина отказа `dlopen` нужна после неудачи — поэтому она идёт в отдельный
/// файл, который живёт до следующей очистки логов.
static void append_restart_log(const char *line)
{
    if (g_work_dir[0] == '\0') {
        return;
    }
    char path[PATH_MAX];
    snprintf(path, sizeof(path), "%s/engine-restart.log", g_work_dir);
    int fd = open(path, O_CREAT | O_WRONLY | O_APPEND, 0644);
    if (fd < 0) {
        return;
    }
    write(fd, line, strlen(line));
    write(fd, "\n", 1);
    close(fd);
}

const char *stead_qemu_last_error(void)
{
    return g_last_error;
}

void stead_qemu_set_library_dir(const char *directory)
{
    if (directory == NULL) {
        g_library_dir[0] = '\0';
        return;
    }
    snprintf(g_library_dir, sizeof(g_library_dir), "%s", directory);
}

/// Путь к запасному образу движка в бандле: `libqemu-aarch64-softmmu-2.dylib`.
///
/// Запасной образ — та же библиотека, положенная рядом при сборке и подписанная
/// вместе с приложением (`scripts/fetch-engine.sh`, `App/xtool.yml`). Он нужен
/// потому, что iOS загруженный образ не выгружает: `dlclose` возвращает 0, а
/// образ остаётся в памяти (в нём есть ObjC-класс; замер на устройстве 13.12 —
/// «dlclose 0, образов 1465→1465, qemu_init на месте»), и копию в контейнере
/// приложения система грузить отказывается («code signature invalid»). Второй
/// файл в бандле для dyld — другой образ, со своими статическими таблицами,
/// поэтому `qemu_init` в нём начинается с чистых, и среда поднимается без
/// перезапуска приложения.
///
/// Возвращает 0 и путь к запасному образу в `out`; -1 — образа нет или он уже
/// использован (причина в `g_unload_report`).
static int prepare_spare_image(char *out, size_t size)
{
    if (g_spare_used) {
        snprintf(g_unload_report, sizeof(g_unload_report),
                 "запасной образ движка уже использован в этом запуске приложения");
        return -1;
    }
    if (g_library_dir[0] == '\0') {
        snprintf(g_unload_report, sizeof(g_unload_report),
                 "не задан каталог с библиотеками движка");
        return -1;
    }
    char path[PATH_MAX];
    snprintf(path, sizeof(path), "%s/%s", g_library_dir, STEAD_QEMU_SPARE_LIBRARY);
    if (access(path, R_OK) != 0) {
        snprintf(g_unload_report, sizeof(g_unload_report),
                 "в бандле нет запасного образа движка (%s)", STEAD_QEMU_SPARE_LIBRARY);
        return -1;
    }
    g_spare_used = 1;
    snprintf(out, size, "%s", path);
    append_restart_log(path);
    return 0;
}

/// Каталог томов приложения: один общий проброс в гостя (`-virtfs`, 9p).
///
/// Путь задаёт Swift (каталог `Store/volumes` в песочнице), а не shim: на
/// iPhone путь к песочнице знает только приложение. NULL — проброса нет, и
/// QEMU запускается без него (гость тогда поднимется, но томов не увидит).
void stead_qemu_set_volumes_dir(const char *directory)
{
    if (directory == NULL) {
        g_volumes_dir[0] = '\0';
        return;
    }
    snprintf(g_volumes_dir, sizeof(g_volumes_dir), "%s", directory);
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
    // Образ из бандла годится, пока в нём не звался `qemu_init` или пока
    // прошлую выгрузку удалось подтвердить. Иначе — запасной образ из бандла:
    // это другой файл, то есть для dyld другой образ со своими таблицами.
    if (g_image_reloadable) {
        snprintf(path, sizeof(path), "%s/%s", g_library_dir, STEAD_QEMU_LIBRARY);
    } else if (prepare_spare_image(path, sizeof(path)) != 0) {
        char message[STEAD_ERROR_MAX];
        snprintf(message, sizeof(message),
                 "движок нельзя запустить заново: %s", g_unload_report);
        set_error(message);
        return NULL;
    }

    // RTLD_GLOBAL: glib и pixman из состава движка должны видеть друг друга.
    g_handle = dlopen(path, RTLD_NOW | RTLD_GLOBAL);
    if (g_handle == NULL) {
        const char *reason = dlerror();
        // dyld пишет причину в конце своей строки («… (code signature invalid)»),
        // а путь к копии длиной в 150 знаков съедает весь буфер. Поэтому в
        // сообщение идёт хвост, а полный текст — в stderr.
        const char *tail = reason != NULL ? reason : "неизвестная ошибка dlopen";
        size_t length = strlen(tail);
        if (length > 360) {
            tail += length - 360;
        }
        fprintf(stderr, "Stead: dlopen %s — %s\n", path, reason != NULL ? reason : "?");
        append_restart_log(reason != NULL ? reason : "dlopen: неизвестная ошибка");
        char message[STEAD_ERROR_MAX];
        snprintf(message, sizeof(message), "не удалось загрузить движок: …%s", tail);
        set_error(message);
        return NULL;
    }
    // Свежий образ dyld: статические таблицы QEMU в нём пусты, `qemu_init`
    // можно звать. Флаг снова снимает только следующий `dlopen`/выгрузка.
    g_image_dirty = 0;
    return g_handle;
}

int stead_qemu_can_start_again(void)
{
    if (!g_image_dirty) {
        return 1;
    }
    if (g_image_reloadable) {
        return 1;
    }
    return g_spare_used ? 0 : 1;
}

const char *stead_qemu_last_unload_report(void)
{
    return g_unload_report;
}

/// Выгружает библиотеку движка и проверяет, что она действительно ушла.
///
/// `dlclose` на iOS умеет выгружать приложенческие dylib'ы, но полагаться на
/// одно лишь возвращаемое значение нельзя: пока образ (и его glib) остаются в
/// памяти, второй `qemu_init` работает со старыми статическими таблицами.
/// Поэтому после `dlclose` смотрим число образов dyld и ищем символ движка в
/// глобальной области видимости — по ним видно, ушёл образ или нет.
///
/// Возвращает 0, когда можно грузить заново, -1 — когда образ остался.
static int unload_engine(void)
{
    if (g_handle == NULL) {
        return 0;
    }
    uint32_t images_before = _dyld_image_count();
    int closed = dlclose(g_handle);
    uint32_t images_after = _dyld_image_count();
    g_handle = NULL;
    // RTLD_DEFAULT отвечает по загруженным образам, а не по нашему дескриптору:
    // символ на месте — значит библиотека всё ещё в памяти.
    int still_loaded = dlsym(RTLD_DEFAULT, "qemu_init") != NULL;

    if (closed != 0 || still_loaded || images_after >= images_before) {
        g_image_reloadable = 0;
        snprintf(g_unload_report, sizeof(g_unload_report),
                 "выгрузка не удалась: dlclose %d, образов %u→%u, qemu_init %s",
                 closed, images_before, images_after, still_loaded ? "на месте" : "нет");
        fprintf(stderr, "Stead: движок не выгружен — %s\n", g_unload_report);
        append_restart_log(g_unload_report);
        return -1;
    }

    g_image_dirty = 0;
    g_image_reloadable = 1;
    snprintf(g_unload_report, sizeof(g_unload_report),
             "выгружен: образов dyld %u→%u", images_before, images_after);
    fprintf(stderr, "Stead: движок %s\n", g_unload_report);
    append_restart_log(g_unload_report);
    return 0;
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
};

/// Предел ожидания остановки движка. Продублирован в SteadCore
/// (`EngineStop.timeout`): там он объяснён человеку, здесь — исполняется.
#define STEAD_STOP_TIMEOUT_MS 5000

/// Движок, который ещё жив в этом процессе. Второй QEMU поднимать нельзя: он
/// занял бы те же порты (QMP-монитор и hostfwd Docker API), а на занятом порту
/// QEMU вызывает `exit()` — это смерть приложения, а не ошибка запуска.
static pthread_mutex_t g_running_lock = PTHREAD_MUTEX_INITIALIZER;
static stead_qemu *g_running;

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

static void *run_qemu(void *opaque)
{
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

    qemu_init(argc, argv);
    qemu_main_loop();
    // Уборка движка после выхода из цикла — как в `main()` самого QEMU. Без неё
    // поток vCPU и занятые порты остаются от прошлого запуска, и поднять среду
    // заново в этом процессе нельзя даже со свежим образом библиотеки.
    qemu_cleanup_fn qemu_cleanup = (qemu_cleanup_fn)dlsym(handle, "qemu_cleanup");
    if (qemu_cleanup != NULL) {
        qemu_cleanup(0, 0);
    }
    mark_engine_finished(instance);
    return NULL;
}

/// Отправляет одну команду в QMP-монитор и проверяет ответ на "error".
///
/// Монитор — TCP на loopback: unix-сокет не годится, у песочницы iOS путь
/// длиннее 104 байт, а это жёсткий предел sockaddr_un.
///
/// `out` (может быть NULL) получает сырой ответ целиком: по нему читается
/// статус миграции (`query-migrate`), а не только факт отказа.
static int qmp_exchange(int monitor_port, const char *command_json, char *out, size_t out_size)
{
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        set_error("не удалось создать сокет для QMP");
        return -1;
    }

    // Ответ монитора обязан прийти за секунды. Без этого подвисший QEMU
    // держал бы очередь движка вечно: пауза в фоне и остановка среды
    // вызываются оттуда, а не из UI-потока.
    struct timeval timeout = { 5, 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));

    struct sockaddr_in address;
    memset(&address, 0, sizeof(address));
    address.sin_family = AF_INET;
    address.sin_port = htons((uint16_t)monitor_port);
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

    if (connect(fd, (struct sockaddr *)&address, sizeof(address)) != 0) {
        close(fd);
        set_error("QMP-монитор недоступен");
        return -1;
    }

    const char *handshake = "{\"execute\":\"qmp_capabilities\"}\n";
    if (write(fd, handshake, strlen(handshake)) < 0) {
        close(fd);
        set_error("не удалось отправить QMP handshake");
        return -1;
    }

    char buffer[4096];
    ssize_t got = read(fd, buffer, sizeof(buffer) - 1);
    if (got <= 0) {
        close(fd);
        set_error("QMP не ответил на handshake");
        return -1;
    }

    if (write(fd, command_json, strlen(command_json)) < 0) {
        close(fd);
        set_error("не удалось отправить команду QMP");
        return -1;
    }

    // Ответ может прийти частями: QMP отдаёт строку JSON, и читаем до перевода
    // строки, а не «сколько пришло за один read». `query-migrate` отвечает
    // полутора килобайтами, и обрезанный ответ выглядел бы как «миграция идёт»
    // до самого тайм-аута.
    size_t used = 0;
    while (used < sizeof(buffer) - 1) {
        ssize_t got = read(fd, buffer + used, sizeof(buffer) - 1 - used);
        if (got <= 0) {
            break;
        }
        used += (size_t)got;
        if (buffer[used - 1] == '\n') {
            break;
        }
    }
    close(fd);
    if (used == 0) {
        set_error("QMP не ответил на команду");
        return -1;
    }
    buffer[used] = '\0';
    if (out != NULL && out_size > 0) {
        snprintf(out, out_size, "%s", buffer);
    }

    if (strstr(buffer, "\"error\"") != NULL) {
        set_error(buffer);
        return -1;
    }
    return 0;
}

static int qmp_command(int monitor_port, const char *command_json)
{
    return qmp_exchange(monitor_port, command_json, NULL, 0);
}

stead_qemu *stead_qemu_start(const char *kernel,
                         const char *initramfs,
                         const char *disk,
                         const char *data_disk,
                         const char *console_path,
                         int memory_mb,
                         int cpus,
                         int docker_port)
{
    if (kernel == NULL || initramfs == NULL || disk == NULL || data_disk == NULL) {
        set_error("не переданы пути к ядру, initramfs или дискам");
        return NULL;
    }
    if (!stead_qemu_is_available()) {
        return NULL;
    }

    // Движок от прошлой попытки не вышел за предел остановки: второй QEMU в
    // этом процессе поднимать нельзя — он занял бы те же порты, а на занятом
    // порту QEMU вызывает exit(). Честный отказ, а не смерть приложения.
    pthread_mutex_lock(&g_running_lock);
    stead_qemu *running = g_running;
    pthread_mutex_unlock(&g_running_lock);
    if (running != NULL) {
        char message[STEAD_ERROR_MAX];
        snprintf(message, sizeof(message),
                 "Docker не остановился (таймаут %d с) — закройте приложение и откройте заново",
                 STEAD_STOP_TIMEOUT_MS / 1000);
        set_error(message);
        return NULL;
    }

    // Свежего образа больше нет: образы кончились или копию не сделать.
    // Честный отказ вместо `abort()` посреди `qemu_init`.
    if (!stead_qemu_can_start_again()) {
        char message[STEAD_ERROR_MAX];
        snprintf(message, sizeof(message),
                 "движок нельзя запустить заново: %s — закройте приложение и откройте его заново",
                 g_unload_report[0] != '\0' ? g_unload_report : "нет свежего образа движка");
        set_error(message);
        return NULL;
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
    // Сюда же идёт журнал перезапуска: если библиотеку не удалось выгрузить, в
    // нём остаётся причина, читаемая и после неудачного запуска (qemu.log при
    // ручном перезапуске удаляется).
    snprintf(g_work_dir, sizeof(g_work_dir), "%s", work_dir);
    snprintf(instance->log_path, sizeof(instance->log_path), "%s/qemu.log", work_dir);
    snprintf(g_log_path, sizeof(g_log_path), "%s", instance->log_path);
    instance->monitor_port = docker_port + 1;

    char root_arg[PATH_MAX + 64];
    char data_arg[PATH_MAX + 64];
    char kernel_arg[PATH_MAX + 16];
    char monitor_arg[PATH_MAX + 32];
    char netdev_arg[256];
    char serial_arg[PATH_MAX + 32];
    char volumes_arg[PATH_MAX + 128];
    char incoming_arg[PATH_MAX + 64];
    char memory_arg[32];
    char smp_arg[32];

    snprintf(root_arg, sizeof(root_arg),
             "file=%s,if=virtio,format=raw,cache=writeback,id=root", disk);
    // Диск данных не входит во внутренние снапшоты: скачанные образы должны
    // пережить откат к снапшоту.
    snprintf(data_arg, sizeof(data_arg),
             "file=%s,if=virtio,format=raw,cache=writeback,snapshot=off,id=data", data_disk);
    snprintf(kernel_arg, sizeof(kernel_arg), "%s", kernel);
    snprintf(monitor_arg, sizeof(monitor_arg), "tcp:127.0.0.1:%d,server,nowait", instance->monitor_port);
    snprintf(netdev_arg, sizeof(netdev_arg),
             "user,id=net0,hostfwd=tcp:127.0.0.1:%d-:2375", docker_port);
    snprintf(serial_arg, sizeof(serial_arg), "file:%s",
             console_path != NULL ? console_path : "/dev/null");
    snprintf(memory_arg, sizeof(memory_arg), "%d", memory_mb);
    snprintf(smp_arg, sizeof(smp_arg), "%d", cpus);

    const char *args[52];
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
    args[argc++] = "console=ttyAMA0 root=/dev/vda rw quiet";
    args[argc++] = "-drive";
    args[argc++] = root_arg;
    args[argc++] = "-drive";
    args[argc++] = data_arg;
    // Тома приложения — один общий проброс в гостя, а не устройство на том:
    // гость монтирует его как /mnt/stead-volumes (guest/init/stead-volumes),
    // и контейнеры получают тома подкаталогами. security_model=none — внутри
    // песочницы iPhone владелец файлов один и тот же, xattr-модели не нужны.
    if (g_volumes_dir[0] != '\0') {
        snprintf(volumes_arg, sizeof(volumes_arg),
                 "local,path=%s,mount_tag=steadvol,security_model=none,multidevs=remap",
                 g_volumes_dir);
        args[argc++] = "-virtfs";
        args[argc++] = volumes_arg;
    }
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
    args[argc++] = "-no-reboot";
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
    // Образ библиотеки с этого момента использован: второй qemu_init в нём
    // невозможен до подтверждённой выгрузки.
    g_image_dirty = 1;
    instance->started = 1;
    pthread_mutex_lock(&g_running_lock);
    g_running = instance;
    pthread_mutex_unlock(&g_running_lock);
    return instance;
}

static int tcp_reachable(int port)
{
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        return 0;
    }
    struct sockaddr_in address;
    memset(&address, 0, sizeof(address));
    address.sin_family = AF_INET;
    address.sin_port = htons((uint16_t)port);
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

    int result = connect(fd, (struct sockaddr *)&address, sizeof(address));
    close(fd);
    return result == 0;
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
    return qmp_command(instance->monitor_port, command);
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

/// Предел снятия состояния: гигабайт памяти под интерпретатором пишется
/// десятками секунд, а таймаут в 10 с обрывал бы удачную запись на середине.
#define STEAD_SNAPSHOT_TIMEOUT_MS 180000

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
    if (strstr(response, "\"completed\"") != NULL) {
        return 1;
    }
    if (strstr(response, "\"failed\"") != NULL || strstr(response, "\"cancelled\"") != NULL) {
        // Причина отказа уже в ответе: её и показываем, а не «не удалось».
        set_error(response);
        return -1;
    }
    return 0;
}

/// Работала ли машина до съёмки.
///
/// `stop` перед миграцией останавливает VCPU, но вернуть `cont` нужно только
/// тогда, когда гость не стоял на паузе сам: в фоне его уже поставил на паузу
/// `ScenePark`, и `cont` после съёмки снова заставлял бы эмулятор жечь CPU в
/// фоне — ровно то, из-за чего сторож сцен убивал приложение (`0x8BADF00D`).
///
/// Ответ: 1 — работала, 0 — стояла, -1 — спросить не удалось.
static int machine_running(int monitor_port)
{
    char response[4096];
    if (qmp_exchange(monitor_port, "{\"execute\":\"query-status\"}\n",
                     response, sizeof(response)) != 0) {
        return -1;
    }
    const char *key = strstr(response, "\"status\"");
    if (key == NULL) {
        return -1;
    }
    const char *colon = strchr(key, ':');
    if (colon == NULL) {
        return -1;
    }
    colon++;
    while (*colon == ' ') {
        colon++;
    }
    // Значение статуса сравниваем по началу: `"running": false` в том же
    // ответе — другое поле и совпадением не считается.
    if (strncmp(colon, "\"running\"", strlen("\"running\"")) == 0) {
        return 1;
    }
    static const char *stopped[] = {
        "\"paused\"", "\"inmigrate\"", "\"prelaunch\"",
        "\"postmigrate\"", "\"finish-migrate\"", "\"save-vm\"",
    };
    for (size_t index = 0; index < sizeof(stopped) / sizeof(stopped[0]); index++) {
        if (strncmp(colon, stopped[index], strlen(stopped[index])) == 0) {
            return 0;
        }
    }
    return -1;
}

int stead_qemu_save_state(stead_qemu *instance, const char *path)
{
    if (instance == NULL || path == NULL) {
        set_error("не передано состояние движка или файл для него");
        return -1;
    }
    if (!stead_qemu_is_alive(instance)) {
        set_error("движок завершился — состояние не снять");
        return -1;
    }

    // Файл от прошлой попытки мог остаться: QEMU пишет с начала и обрезает в
    // конце, но пусть лучше его не будет вовсе, чем он будет недописанным.
    unlink(path);

    // Запоминаем, стоял ли гость на паузе до съёмки: от этого зависит, надо ли
    // возвращать его в работу. В фоне он уже на паузе, и `cont` был бы ошибкой.
    const int was_running = machine_running(instance->monitor_port);

    // VCPU останавливаем до миграции: иначе в файл попадает память, которую
    // гость продолжает менять, — восстановление из такого снимка это лотерея.
    if (qmp_command(instance->monitor_port, "{\"execute\":\"stop\"}\n") != 0) {
        return -1;
    }

    // Состояние машины в файл, а не в образ диска: `savevm` требует qcow2, а
    // диски здесь raw, и менять формат ради снимка — отдельное решение.
    char command[PATH_MAX + 128];
    snprintf(command, sizeof(command),
             "{\"execute\":\"migrate\",\"arguments\":{\"uri\":\"file:%s\"}}\n", path);
    if (qmp_command(instance->monitor_port, command) != 0) {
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
            set_error("состояние снимается дольше трёх минут — недописанный файл удалён");
        }
        return -1;
    }

    // Гость остаётся в том состоянии, в котором его застали: работал — работаем
    // дальше, стоял на паузе в фоне — стоит до возврата на экран (`ScenePark`
    // снимет паузу сам).
    if (was_running != 0) {
        qmp_command(instance->monitor_port, "{\"execute\":\"cont\"}\n");
    }
    return 0;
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
/// («ran out of space in drive_config_groups», крэш 13.12 12:26), а сброс
/// машины начинает загрузку с того же процесса и того же образа.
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

int stead_qemu_pause(stead_qemu *instance)
{
    if (instance == NULL) {
        set_error("Docker не запущен");
        return -1;
    }
    return qmp_command(instance->monitor_port, "{\"execute\":\"stop\"}\n");
}

int stead_qemu_resume(stead_qemu *instance)
{
    if (instance == NULL) {
        set_error("Docker не запущен");
        return -1;
    }
    return qmp_command(instance->monitor_port, "{\"execute\":\"cont\"}\n");
}

int stead_qemu_stop(stead_qemu *instance)
{
    if (instance == NULL) {
        return 0;
    }
    if (instance->started) {
        // `quit` может не дойти: QMP-монитор уже не принимает подключение, и
        // тогда поток QEMU не выйдет сам. Ждём его с пределом — без предела
        // `pthread_join` занимал очередь движка навсегда, и приложение не могло
        // ни остановиться, ни загрузиться заново (замер 13.12).
        qmp_command(instance->monitor_port, "{\"execute\":\"quit\"}\n");
        if (!wait_for_engine_exit(instance, STEAD_STOP_TIMEOUT_MS)) {
            char message[STEAD_ERROR_MAX];
            snprintf(message, sizeof(message), "Docker не остановился (таймаут %d с)",
                     STEAD_STOP_TIMEOUT_MS / 1000);
            set_error(message);
            fprintf(stderr, "Stead: %s\n", message);
            // Экземпляр не освобождаем: поток всё ещё может в него писать.
            // Переиспользовать его нельзя — второй движок не поднять (порты).
            return -1;
        }
        pthread_join(instance->thread, NULL);
    }
    pthread_cond_destroy(&instance->finished_signal);
    pthread_mutex_destroy(&instance->lock);
    free(instance);
    // Движок выгружается: его статические таблицы (drive_config_groups в
    // util/qemu-config.c) рассчитаны на один `qemu_init` за жизнь образа
    // библиотеки, и второй запуск в нём зовёт abort() — крэш 13.12 12:26 при
    // нажатии «Перезапустить среду». iOS образ с ObjC-классами не выгружает,
    // поэтому неудачная выгрузка — не отказ остановки: следующий запуск возьмёт
    // запасной образ из бандла (prepare_spare_image), а если и его не будет —
    // честно откажет словами. Движка здесь уже нет, поток соединён и освобождён.
    if (unload_engine() != 0) {
        set_error(g_unload_report);
    }
    return 0;
}
