// Шов между приложением и QEMU.
//
// Две сборки этого файла:
//   DOI_WITH_QEMU определён  — линкуется с QEMU (libqemu-system-aarch64),
//                              собирается на macOS из UTM/QEMU.
//   DOI_WITH_QEMU не определён — заглушка: приложение собирается и работает,
//                              но движок честно сообщает, что его нет.
//
// Реализация с QEMU не проверена на устройстве: она компилируется только в
// сборке с движком. Аргументы командной строки сверять с той версией QEMU,
// которая попадёт в xcframework (docs/qemu.md).

#include "QEMUShim.h"

#include <errno.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

#define DOI_ERROR_MAX 512

static char g_last_error[DOI_ERROR_MAX];

static void set_error(const char *message)
{
    snprintf(g_last_error, sizeof(g_last_error), "%s", message);
}

const char *doi_qemu_last_error(void)
{
    return g_last_error;
}

#ifdef DOI_WITH_QEMU

extern int qemu_main(int argc, char **argv);

struct doi_qemu {
    pthread_t thread;
    char *monitor_path;
    int docker_port;
    int started;
};

static char *dup_string(const char *value)
{
    size_t length = strlen(value) + 1;
    char *copy = malloc(length);
    if (copy != NULL) {
        memcpy(copy, value, length);
    }
    return copy;
}

static void *run_qemu(void *context)
{
    int argc = *(int *)context;
    char **argv = (char **)((char **)context + 1);
    qemu_main(argc, argv);
    return NULL;
}

/// Отправляет одну команду в QMP-монитор и проверяет ответ на "error".
static int qmp_command(const char *monitor_path, const char *command_json)
{
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        set_error("не удалось создать unix-сокет для QMP");
        return -1;
    }

    struct sockaddr_un address;
    memset(&address, 0, sizeof(address));
    address.sun_family = AF_UNIX;
    strncpy(address.sun_path, monitor_path, sizeof(address.sun_path) - 1);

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

doi_qemu *doi_qemu_start(const char *kernel,
                         const char *disk,
                         const char *data_disk,
                         int memory_mb,
                         int cpus,
                         int docker_port)
{
    if (kernel == NULL || disk == NULL || data_disk == NULL) {
        set_error("не заданы ядро или диск");
        return NULL;
    }
    if (memory_mb < 512 || cpus < 1) {
        set_error("некорректные ресурсы среды");
        return NULL;
    }

    doi_qemu *instance = calloc(1, sizeof(doi_qemu));
    if (instance == NULL) {
        set_error("нет памяти под структуру движка");
        return NULL;
    }
    instance->docker_port = docker_port;

    char monitor_path[256];
    snprintf(monitor_path, sizeof(monitor_path),
             "/tmp/doi-qmp-%d.sock", (int)getpid());
    instance->monitor_path = dup_string(monitor_path);

    char memory[32];
    char smp[16];
    char monitor_arg[320];
    char netdev[256];
    char append[128];
    char root_drive[512];
    char data_drive[512];

    snprintf(memory, sizeof(memory), "%d", memory_mb);
    snprintf(smp, sizeof(smp), "%d", cpus);
    snprintf(monitor_arg, sizeof(monitor_arg), "unix:%s,server,nowait", monitor_path);
    snprintf(netdev, sizeof(netdev),
             "user,id=net0,hostfwd=tcp:127.0.0.1:%d-:2375", docker_port);
    snprintf(append, sizeof(append),
             "console=ttyAMA0 root=/dev/vda ro quiet");
    // Формат задаём явно: сырой образ без заголовка QEMU иначе угадывает.
    snprintf(root_drive, sizeof(root_drive),
             "file=%s,if=virtio,format=raw,cache=writeback", disk);
    // Диск данных не входит во внутренние снапшоты: скачанные образы и
    // контейнеры должны пережить откат к снапшоту, иначе запуск из снапшота
    // отматывал бы пользователю только что загруженные образы.
    snprintf(data_drive, sizeof(data_drive),
             "file=%s,if=virtio,format=raw,cache=writeback,snapshot=off", data_disk);

    const char *args[] = {
        "qemu-system-aarch64",
        "-machine", "virt,highmem=off",
        "-cpu", "max",
        "-smp", smp,
        "-m", memory,
        "-kernel", kernel,
        "-append", append,
        "-drive", root_drive,
        "-drive", data_drive,
        "-netdev", netdev,
        "-device", "virtio-net-device,netdev=net0",
        "-qmp", monitor_arg,
        "-nographic",
        "-serial", "none",
        NULL
    };

    int argc = 0;
    while (args[argc] != NULL) {
        argc++;
    }

    // Массив argv и argc упаковываются в один блок, чтобы поток получил копию.
    size_t argv_bytes = sizeof(char *) * (size_t)(argc + 1);
    void *context = calloc(1, sizeof(int) + argv_bytes + (size_t)(argc + 1) * 8);
    if (context == NULL) {
        set_error("нет памяти под аргументы QEMU");
        free(instance->monitor_path);
        free(instance);
        return NULL;
    }

    *(int *)context = argc;
    char **argv = (char **)((char **)context + 1);
    for (int index = 0; index < argc; index++) {
        argv[index] = (char *)args[index];
    }

    if (pthread_create(&instance->thread, NULL, run_qemu, context) != 0) {
        set_error("не удалось запустить поток QEMU");
        free(context);
        free(instance->monitor_path);
        free(instance);
        return NULL;
    }
    instance->started = 1;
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

int doi_qemu_wait_ready(doi_qemu *instance, int timeout_ms)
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

int doi_qemu_add_hostfwd(doi_qemu *instance, const char *rule)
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
    return qmp_command(instance->monitor_path, command);
}

int doi_qemu_savevm(doi_qemu *instance)
{
    if (instance == NULL) {
        set_error("движок не запущен");
        return -1;
    }
    return qmp_command(instance->monitor_path,
                       "{\"execute\":\"human-monitor-command\",\"arguments\":"
                       "{\"command-line\":\"savevm doi\"}}\n");
}

void doi_qemu_stop(doi_qemu *instance)
{
    if (instance == NULL) {
        return;
    }
    if (instance->started) {
        qmp_command(instance->monitor_path,
                    "{\"execute\":\"quit\"}\n");
        pthread_join(instance->thread, NULL);
    }
    unlink(instance->monitor_path);
    free(instance->monitor_path);
    free(instance);
}

int doi_qemu_is_available(void)
{
    return 1;
}

#else /* заглушка */

struct doi_qemu {
    int unused;
};

doi_qemu *doi_qemu_start(const char *kernel,
                         const char *disk,
                         const char *data_disk,
                         int memory_mb,
                         int cpus,
                         int docker_port)
{
    (void)kernel;
    (void)disk;
    (void)data_disk;
    (void)memory_mb;
    (void)cpus;
    (void)docker_port;
    set_error("движок не вкомпилирован: соберите Frameworks/QEMU.xcframework и определите DOI_WITH_QEMU");
    return NULL;
}

int doi_qemu_wait_ready(doi_qemu *instance, int timeout_ms)
{
    (void)instance;
    (void)timeout_ms;
    return -1;
}

int doi_qemu_add_hostfwd(doi_qemu *instance, const char *rule)
{
    (void)instance;
    (void)rule;
    return -1;
}

int doi_qemu_savevm(doi_qemu *instance)
{
    (void)instance;
    return -1;
}

void doi_qemu_stop(doi_qemu *instance)
{
    (void)instance;
}

int doi_qemu_is_available(void)
{
    return 0;
}

#endif
