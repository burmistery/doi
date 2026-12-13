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

typedef void (*qemu_init_fn)(int argc, char **argv);
typedef int (*qemu_main_loop_fn)(void);

static void set_error(const char *message)
{
    snprintf(g_last_error, sizeof(g_last_error), "%s", message);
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
        set_error("не задан каталог с библиотеками движка");
        return NULL;
    }

    char path[PATH_MAX];
    snprintf(path, sizeof(path), "%s/%s", g_library_dir, STEAD_QEMU_LIBRARY);

    // RTLD_GLOBAL: glib и pixman из состава движка должны видеть друг друга.
    g_handle = dlopen(path, RTLD_NOW | RTLD_GLOBAL);
    if (g_handle == NULL) {
        const char *reason = dlerror();
        char message[STEAD_ERROR_MAX];
        snprintf(message, sizeof(message), "не удалось загрузить движок: %s",
                 reason != NULL ? reason : "неизвестная ошибка dlopen");
        set_error(message);
        return NULL;
    }
    return g_handle;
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
        set_error("в движке нет qemu_init/qemu_main_loop");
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
    mark_engine_finished(instance);
    return NULL;
}

/// Отправляет одну команду в QMP-монитор и проверяет ответ на "error".
///
/// Монитор — TCP на loopback: unix-сокет не годится, у песочницы iOS путь
/// длиннее 104 байт, а это жёсткий предел sockaddr_un.
static int qmp_command(int monitor_port, const char *command_json)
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

    char buffer[2048];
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

    got = read(fd, buffer, sizeof(buffer) - 1);
    close(fd);
    if (got <= 0) {
        set_error("QMP не ответил на команду");
        return -1;
    }
    buffer[got] = '\0';

    if (strstr(buffer, "\"error\"") != NULL) {
        set_error(buffer);
        return -1;
    }
    return 0;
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
                 "движок не остановился (таймаут %d с) — закройте приложение и откройте заново",
                 STEAD_STOP_TIMEOUT_MS / 1000);
        set_error(message);
        return NULL;
    }

    stead_qemu *instance = calloc(1, sizeof(stead_qemu));
    if (instance == NULL) {
        set_error("нет памяти под состояние движка");
        return NULL;
    }
    if (pthread_mutex_init(&instance->lock, NULL) != 0) {
        set_error("не удалось создать замок состояния движка");
        free(instance);
        return NULL;
    }
    if (pthread_cond_init(&instance->finished_signal, NULL) != 0) {
        set_error("не удалось создать сигнал завершения движка");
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
    char kernel_arg[PATH_MAX + 16];
    char monitor_arg[PATH_MAX + 32];
    char netdev_arg[256];
    char serial_arg[PATH_MAX + 32];
    char volumes_arg[PATH_MAX + 128];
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
        set_error("движок не запущен");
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
        set_error("движок не запущен");
        return -1;
    }
    return qmp_command(instance->monitor_port,
                       "{\"execute\":\"human-monitor-command\",\"arguments\":"
                       "{\"command-line\":\"savevm stead\"}}\n");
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
        set_error("движок не запущен");
        return -1;
    }
    if (!stead_qemu_is_alive(instance)) {
        set_error("движок уже завершился — перезагрузка невозможна");
        return -1;
    }
    return qmp_command(instance->monitor_port, "{\"execute\":\"system_reset\"}\n");
}

int stead_qemu_pause(stead_qemu *instance)
{
    if (instance == NULL) {
        set_error("движок не запущен");
        return -1;
    }
    return qmp_command(instance->monitor_port, "{\"execute\":\"stop\"}\n");
}

int stead_qemu_resume(stead_qemu *instance)
{
    if (instance == NULL) {
        set_error("движок не запущен");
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
            snprintf(message, sizeof(message), "движок не остановился (таймаут %d с)",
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
    // Движок выгружается: его статические таблицы (например
    // drive_config_groups в vl.c) рассчитаны на один `qemu_init` за жизнь
    // процесса, и второй запуск в той же загруженной библиотеке зовёт
    // abort() — крэш 13.12 12:26 при нажатии «Перезапустить среду».
    // dlclose даёт следующему dlopen чистые глобальные переменные, поэтому
    // запуск после отказа честно работает.
    if (g_handle != NULL) {
        dlclose(g_handle);
        g_handle = NULL;
    }
    return 0;
}
