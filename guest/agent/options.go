package main

import (
	"context"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/containerd/containerd/v2/core/containers"
	"github.com/containerd/containerd/v2/pkg/oci"
	specs "github.com/opencontainers/runtime-spec/specs-go"
)

// CreateDevice — проброс устройства (HostConfig.Devices в Docker API).
type CreateDevice struct {
	PathOnHost        string `json:"PathOnHost"`
	PathInContainer   string `json:"PathInContainer,omitempty"`
	CgroupPermissions string `json:"CgroupPermissions,omitempty"`
}

// CreateUlimit — лимит ресурса процесса (HostConfig.Ulimits).
type CreateUlimit struct {
	Name string `json:"Name"`
	Soft int64  `json:"Soft"`
	Hard int64  `json:"Hard"`
}

// CreateHealthcheck — параметры HEALTHCHECK (время в наносекундах, как в
// Docker Engine API).
type CreateHealthcheck struct {
	Test        []string `json:"Test"`
	Interval    int64    `json:"Interval,omitempty"`
	Timeout     int64    `json:"Timeout,omitempty"`
	Retries     int      `json:"Retries,omitempty"`
	StartPeriod int64    `json:"StartPeriod,omitempty"`
}

type runOptions struct {
	hostname        string
	workingDir      string
	extraHosts      []string
	dns             []string
	dnsSearch       []string
	dnsOptions      []string
	capAdd          []string
	capDrop         []string
	devices         []CreateDevice
	resolvedDevices []resolvedDevice
	readonlyRootfs  bool
	pidsLimit       *int64
	ulimits         []CreateUlimit
	memorySwap      int64
	cpuShares       int64
	stopSignal      string
	stopSignalValue syscall.Signal
	stopTimeout     *int64
	healthcheck     *CreateHealthcheck
	initProcess     bool
	exposedPorts    map[string]struct{}
	ipcMode         string
	pidMode         string
}

func normalizeStdin(req *CreateRequest) (tty bool, openStdin bool) {
	return req.Tty, req.OpenStdin || req.Tty
}

type resolvedDevice struct {
	config CreateDevice
	spec   specs.LinuxDevice
	cgroup specs.LinuxDeviceCgroup
}

var knownCapabilities = map[string]bool{
	"CHOWN": true, "DAC_OVERRIDE": true, "DAC_READ_SEARCH": true, "FOWNER": true,
	"FSETID": true, "KILL": true, "SETGID": true, "SETUID": true, "SETPCAP": true,
	"LINUX_IMMUTABLE": true, "NET_BIND_SERVICE": true, "NET_BROADCAST": true,
	"NET_ADMIN": true, "NET_RAW": true, "IPC_LOCK": true, "IPC_OWNER": true,
	"SYS_MODULE": true, "SYS_RAWIO": true, "SYS_CHROOT": true, "SYS_PTRACE": true,
	"SYS_PACCT": true, "SYS_ADMIN": true, "SYS_BOOT": true, "SYS_NICE": true,
	"SYS_RESOURCE": true, "SYS_TIME": true, "SYS_TTY_CONFIG": true, "MKNOD": true,
	"LEASE": true, "AUDIT_WRITE": true, "AUDIT_CONTROL": true, "SETFCAP": true,
	"MAC_OVERRIDE": true, "MAC_ADMIN": true, "SYSLOG": true, "WAKE_ALARM": true,
	"BLOCK_SUSPEND": true, "AUDIT_READ": true, "PERFMON": true, "BPF": true,
	"CHECKPOINT_RESTORE": true,
}

var allCapabilities = []string{
	"CAP_CHOWN", "CAP_DAC_OVERRIDE", "CAP_DAC_READ_SEARCH", "CAP_FOWNER", "CAP_FSETID",
	"CAP_KILL", "CAP_SETGID", "CAP_SETUID", "CAP_SETPCAP", "CAP_LINUX_IMMUTABLE",
	"CAP_NET_BIND_SERVICE", "CAP_NET_BROADCAST", "CAP_NET_ADMIN", "CAP_NET_RAW",
	"CAP_IPC_LOCK", "CAP_IPC_OWNER", "CAP_SYS_MODULE", "CAP_SYS_RAWIO", "CAP_SYS_CHROOT",
	"CAP_SYS_PTRACE", "CAP_SYS_PACCT", "CAP_SYS_ADMIN", "CAP_SYS_BOOT", "CAP_SYS_NICE",
	"CAP_SYS_RESOURCE", "CAP_SYS_TIME", "CAP_SYS_TTY_CONFIG", "CAP_MKNOD", "CAP_LEASE",
	"CAP_AUDIT_WRITE", "CAP_AUDIT_CONTROL", "CAP_SETFCAP", "CAP_MAC_OVERRIDE",
	"CAP_MAC_ADMIN", "CAP_SYSLOG", "CAP_WAKE_ALARM", "CAP_BLOCK_SUSPEND",
	"CAP_AUDIT_READ", "CAP_PERFMON", "CAP_BPF", "CAP_CHECKPOINT_RESTORE",
}

var defaultCapabilities = []string{
	"CAP_CHOWN", "CAP_DAC_OVERRIDE", "CAP_FSETID", "CAP_FOWNER", "CAP_MKNOD",
	"CAP_NET_RAW", "CAP_SETGID", "CAP_SETUID", "CAP_SETFCAP", "CAP_SETPCAP",
	"CAP_NET_BIND_SERVICE", "CAP_SYS_CHROOT", "CAP_KILL", "CAP_AUDIT_WRITE",
}

var ulimitNames = map[string]bool{
	"as": true, "core": true, "cpu": true, "data": true, "fsize": true,
	"locks": true, "memlock": true, "msgqueue": true, "nice": true, "nofile": true,
	"nproc": true, "rss": true, "rtprio": true, "sigpending": true, "stack": true,
}

var rlimitByUlimit = map[string]string{
	"as": "RLIMIT_AS", "core": "RLIMIT_CORE", "cpu": "RLIMIT_CPU", "data": "RLIMIT_DATA",
	"fsize": "RLIMIT_FSIZE", "locks": "RLIMIT_LOCKS", "memlock": "RLIMIT_MEMLOCK",
	"msgqueue": "RLIMIT_MSGQUEUE", "nice": "RLIMIT_NICE", "nofile": "RLIMIT_NOFILE",
	"nproc": "RLIMIT_NPROC", "rss": "RLIMIT_RSS", "rtprio": "RLIMIT_RTPRIO",
	"sigpending": "RLIMIT_SIGPENDING", "stack": "RLIMIT_STACK",
}

var signalByName = map[string]syscall.Signal{
	"HUP": syscall.SIGHUP, "INT": syscall.SIGINT, "QUIT": syscall.SIGQUIT,
	"ILL": syscall.SIGILL, "TRAP": syscall.SIGTRAP, "ABRT": syscall.SIGABRT,
	"BUS": syscall.SIGBUS, "FPE": syscall.SIGFPE, "KILL": syscall.SIGKILL,
	"USR1": syscall.SIGUSR1, "SEGV": syscall.SIGSEGV, "USR2": syscall.SIGUSR2,
	"PIPE": syscall.SIGPIPE, "ALRM": syscall.SIGALRM, "TERM": syscall.SIGTERM,
	"STKFLT": syscall.SIGSTKFLT, "CHLD": syscall.SIGCHLD, "CONT": syscall.SIGCONT,
	"STOP": syscall.SIGSTOP, "TSTP": syscall.SIGTSTP, "TTIN": syscall.SIGTTIN,
	"TTOU": syscall.SIGTTOU, "URG": syscall.SIGURG, "XCPU": syscall.SIGXCPU,
	"XFSZ": syscall.SIGXFSZ, "VTALRM": syscall.SIGVTALRM, "PROF": syscall.SIGPROF,
	"WINCH": syscall.SIGWINCH, "IO": syscall.SIGIO, "PWR": syscall.SIGPWR,
	"SYS": syscall.SIGSYS,
}

func clonePortSet(values map[string]struct{}) map[string]struct{} {
	if len(values) == 0 {
		return nil
	}
	out := make(map[string]struct{}, len(values))
	for key := range values {
		out[key] = struct{}{}
	}
	return out
}

func cloneInt64(value *int64) *int64 {
	if value == nil {
		return nil
	}
	copyValue := *value
	return &copyValue
}

func cloneHealthcheck(value *CreateHealthcheck) *CreateHealthcheck {
	if value == nil {
		return nil
	}
	copyValue := *value
	copyValue.Test = append([]string{}, value.Test...)
	return &copyValue
}

func normalizeCapability(raw string) (string, bool) {
	name := strings.ToUpper(strings.TrimSpace(raw))
	if name == "" {
		return "", false
	}
	if name == "ALL" {
		return "ALL", true
	}
	name = strings.TrimPrefix(name, "CAP_")
	if name == "" || !knownCapabilities[name] {
		return "", false
	}
	return "CAP_" + name, true
}

func normalizeCapabilityList(values []string) ([]string, error) {
	if len(values) > 64 {
		return nil, fmt.Errorf("capabilities должно быть не больше 64")
	}
	out := make([]string, 0, len(values))
	for _, raw := range values {
		name, ok := normalizeCapability(raw)
		if !ok {
			return nil, fmt.Errorf("неизвестная capability %q", raw)
		}
		out = append(out, name)
	}
	return out, nil
}

func validDNSName(value string) bool {
	value = strings.TrimSuffix(value, ".")
	if value == "" || len(value) > 253 {
		return false
	}
	for _, label := range strings.Split(value, ".") {
		if label == "" || len(label) > 63 {
			return false
		}
		if label[0] == '-' || label[len(label)-1] == '-' {
			return false
		}
		for _, r := range label {
			if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '-' {
				continue
			}
			return false
		}
	}
	return true
}

func validHostname(value string) bool {
	return validDNSName(value) && !strings.Contains(value, "_")
}

func validateDNSSettings(dns, search, options []string) error {
	if len(dns) > 8 {
		return fmt.Errorf("DNS-серверов должно быть не больше 8")
	}
	for _, item := range dns {
		if net.ParseIP(strings.TrimSpace(item)) == nil {
			return fmt.Errorf("DNS-сервер должен быть IP-адресом: %q", item)
		}
	}
	if len(search) > 8 {
		return fmt.Errorf("доменов поиска DNS должно быть не больше 8")
	}
	for _, item := range search {
		if !validDNSName(strings.TrimSpace(item)) {
			return fmt.Errorf("недопустимый домен поиска DNS: %q", item)
		}
	}
	if len(options) > 16 {
		return fmt.Errorf("опций DNS должно быть не больше 16")
	}
	for _, item := range options {
		opt := strings.TrimSpace(item)
		if opt == "" || len(opt) > 64 {
			return fmt.Errorf("недопустимая опция DNS: %q", item)
		}
		parts := strings.Split(opt, ":")
		if len(parts) > 2 || parts[0] == "" || (len(parts) == 2 && parts[1] == "") {
			return fmt.Errorf("недопустимая опция DNS: %q", item)
		}
		for _, r := range opt {
			if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') ||
				r == '_' || r == '-' || r == ':' || r == '.' {
				continue
			}
			return fmt.Errorf("недопустимая опция DNS: %q", item)
		}
	}
	return nil
}

func devMajor(dev uint64) int64 {
	return int64((dev>>8)&0xfff | (dev>>32)&^uint64(0xfff))
}

func devMinor(dev uint64) int64 {
	return int64(dev&0xff | (dev>>12)&^uint64(0xff))
}

func resolveDevices(devices []CreateDevice) ([]CreateDevice, []resolvedDevice, error) {
	if len(devices) > 64 {
		return nil, nil, fmt.Errorf("устройств должно быть не больше 64")
	}
	seen := map[string]bool{}
	configs := make([]CreateDevice, 0, len(devices))
	resolved := make([]resolvedDevice, 0, len(devices))
	for _, raw := range devices {
		hostPath := strings.TrimSpace(raw.PathOnHost)
		if !strings.HasPrefix(hostPath, "/dev/") || strings.Contains(hostPath, "..") ||
			strings.ContainsAny(hostPath, " \t\r\n") {
			return nil, nil, fmt.Errorf("устройство должно быть путём в /dev: %q", raw.PathOnHost)
		}
		containerPath := strings.TrimSpace(raw.PathInContainer)
		if containerPath == "" {
			containerPath = hostPath
		}
		if !strings.HasPrefix(containerPath, "/") || strings.Contains(containerPath, "..") ||
			strings.ContainsAny(containerPath, " \t\r\n") {
			return nil, nil, fmt.Errorf("путь устройства в контейнере должен быть абсолютным: %q", raw.PathInContainer)
		}
		permissions := strings.ToLower(strings.TrimSpace(raw.CgroupPermissions))
		if permissions == "" {
			permissions = "rwm"
		}
		if len(permissions) > 3 {
			return nil, nil, fmt.Errorf("права устройства — сочетание r, w, m")
		}
		for _, r := range permissions {
			if r != 'r' && r != 'w' && r != 'm' {
				return nil, nil, fmt.Errorf("права устройства — сочетание r, w, m")
			}
		}
		if seen[hostPath] {
			return nil, nil, fmt.Errorf("устройство %s указано дважды", hostPath)
		}
		seen[hostPath] = true
		info, err := os.Stat(hostPath)
		if err != nil {
			return nil, nil, fmt.Errorf("устройство %s недоступно в госте: %v", hostPath, err)
		}
		if info.Mode()&os.ModeDevice == 0 {
			return nil, nil, fmt.Errorf("%s не является устройством", hostPath)
		}
		stat, ok := info.Sys().(*syscall.Stat_t)
		if !ok {
			return nil, nil, fmt.Errorf("не удалось прочитать параметры устройства %s", hostPath)
		}
		devType := "b"
		if info.Mode()&os.ModeCharDevice != 0 {
			devType = "c"
		}
		major := devMajor(uint64(stat.Rdev))
		minor := devMinor(uint64(stat.Rdev))
		access := permissions
		mode := info.Mode().Perm()
		cfg := CreateDevice{
			PathOnHost:        hostPath,
			PathInContainer:   containerPath,
			CgroupPermissions: permissions,
		}
		configs = append(configs, cfg)
		resolved = append(resolved, resolvedDevice{
			config: cfg,
			spec: specs.LinuxDevice{
				Path:     containerPath,
				Type:     devType,
				Major:    major,
				Minor:    minor,
				FileMode: &mode,
			},
			cgroup: specs.LinuxDeviceCgroup{
				Allow:  true,
				Type:   devType,
				Major:  &major,
				Minor:  &minor,
				Access: access,
			},
		})
	}
	return configs, resolved, nil
}

func normalizeUlimits(ulimits []CreateUlimit) ([]CreateUlimit, []specs.POSIXRlimit, error) {
	if len(ulimits) > 32 {
		return nil, nil, fmt.Errorf("лимитов ресурсов (ulimits) должно быть не больше 32")
	}
	seen := map[string]bool{}
	out := make([]CreateUlimit, 0, len(ulimits))
	rlimits := make([]specs.POSIXRlimit, 0, len(ulimits))
	for _, raw := range ulimits {
		name := strings.ToLower(strings.TrimSpace(raw.Name))
		if !ulimitNames[name] {
			return nil, nil, fmt.Errorf("неизвестный лимит ресурсов %q", raw.Name)
		}
		if raw.Soft < 0 || raw.Hard < 0 {
			return nil, nil, fmt.Errorf("лимит %s: значения не могут быть отрицательными", name)
		}
		if raw.Soft > raw.Hard {
			return nil, nil, fmt.Errorf("лимит %s: мягкий предел больше жёсткого", name)
		}
		if seen[name] {
			return nil, nil, fmt.Errorf("лимит %s указан дважды", name)
		}
		seen[name] = true
		normalized := CreateUlimit{Name: name, Soft: raw.Soft, Hard: raw.Hard}
		out = append(out, normalized)
		rlimits = append(rlimits, specs.POSIXRlimit{
			Type: rlimitByUlimit[name],
			Soft: uint64(raw.Soft),
			Hard: uint64(raw.Hard),
		})
	}
	return out, rlimits, nil
}

func parseStopSignal(raw string) (string, syscall.Signal, error) {
	clean := strings.ToUpper(strings.TrimSpace(raw))
	if clean == "" {
		return "", syscall.SIGTERM, nil
	}
	if num, err := strconv.Atoi(clean); err == nil {
		if num < 1 || num > 64 {
			return "", 0, fmt.Errorf("неизвестный сигнал остановки %q", raw)
		}
		return strconv.Itoa(num), syscall.Signal(num), nil
	}
	name := strings.TrimPrefix(clean, "SIG")
	sig, ok := signalByName[name]
	if !ok {
		return "", 0, fmt.Errorf("неизвестный сигнал остановки %q", raw)
	}
	return "SIG" + name, sig, nil
}

func normalizeHealthcheck(raw *CreateHealthcheck) (*CreateHealthcheck, error) {
	if raw == nil {
		return nil, nil
	}
	if len(raw.Test) == 0 {
		return nil, fmt.Errorf("healthcheck: укажите команду CMD/CMD-SHELL или NONE")
	}
	test := append([]string{}, raw.Test...)
	mode := strings.ToUpper(strings.TrimSpace(test[0]))
	test[0] = mode
	switch mode {
	case "NONE":
		if len(test) != 1 {
			return nil, fmt.Errorf("healthcheck NONE не принимает аргументов")
		}
		return nil, nil
	case "CMD":
		if len(test) < 2 || strings.TrimSpace(test[1]) == "" {
			return nil, fmt.Errorf("healthcheck CMD: укажите команду")
		}
	case "CMD-SHELL":
		if len(test) != 2 || strings.TrimSpace(test[1]) == "" {
			return nil, fmt.Errorf("healthcheck CMD-SHELL: укажите одну команду оболочки")
		}
	default:
		return nil, fmt.Errorf("healthcheck: первым элементом должно быть CMD, CMD-SHELL или NONE")
	}
	const day = int64(24 * time.Hour)
	interval := raw.Interval
	if interval == 0 {
		interval = int64(30 * time.Second)
	}
	if interval < int64(time.Second) || interval > day {
		return nil, fmt.Errorf("healthcheck: интервал должен быть от 1 до 86400 секунд")
	}
	timeout := raw.Timeout
	if timeout == 0 {
		timeout = int64(30 * time.Second)
	}
	if timeout < int64(time.Second) || timeout > day {
		return nil, fmt.Errorf("healthcheck: таймаут должен быть от 1 до 86400 секунд")
	}
	retries := raw.Retries
	if retries == 0 {
		retries = 3
	}
	if retries < 1 || retries > 100 {
		return nil, fmt.Errorf("healthcheck: число попыток должно быть от 1 до 100")
	}
	if raw.StartPeriod < 0 || raw.StartPeriod > day {
		return nil, fmt.Errorf("healthcheck: начальный период должен быть от 0 до 86400 секунд")
	}
	return &CreateHealthcheck{
		Test:        test,
		Interval:    interval,
		Timeout:     timeout,
		Retries:     retries,
		StartPeriod: raw.StartPeriod,
	}, nil
}

func normalizeRunOptions(req *CreateRequest, hostCfg *CreateHostConfig) (*runOptions, error) {
	opts := &runOptions{
		hostname:       strings.TrimSpace(req.Hostname),
		workingDir:     strings.TrimSpace(req.WorkingDir),
		extraHosts:     append([]string{}, hostCfg.ExtraHosts...),
		dns:            append([]string{}, hostCfg.DNS...),
		dnsSearch:      append([]string{}, hostCfg.DNSSearch...),
		dnsOptions:     append([]string{}, hostCfg.DNSOptions...),
		readonlyRootfs: hostCfg.ReadonlyRootfs,
		memorySwap:     hostCfg.MemorySwap,
		cpuShares:      hostCfg.CPUShares,
		initProcess:    hostCfg.Init,
	}
	exposedPorts, err := normalizeExposedPorts(req.ExposedPorts)
	if err != nil {
		return nil, err
	}
	opts.exposedPorts = exposedPorts
	opts.ipcMode = strings.ToLower(strings.TrimSpace(hostCfg.IpcMode))
	if opts.ipcMode != "" && opts.ipcMode != "private" && opts.ipcMode != "default" {
		return nil, fmt.Errorf("режим IPC %q недоступен на iOS: только private", hostCfg.IpcMode)
	}
	opts.pidMode = strings.ToLower(strings.TrimSpace(hostCfg.PidMode))
	if opts.pidMode != "" && opts.pidMode != "private" && opts.pidMode != "default" {
		return nil, fmt.Errorf("режим PID %q недоступен на iOS: только private", hostCfg.PidMode)
	}
	if opts.hostname != "" && !validHostname(opts.hostname) {
		return nil, fmt.Errorf("недопустимое имя хоста %q", req.Hostname)
	}
	if opts.workingDir != "" {
		if !strings.HasPrefix(opts.workingDir, "/") || strings.ContainsAny(opts.workingDir, "\x00\r\n") {
			return nil, fmt.Errorf("рабочий каталог должен быть абсолютным путём (начинаться с «/»)")
		}
	}
	if len(req.Entrypoint) > 0 && strings.TrimSpace(req.Entrypoint[0]) == "" {
		return nil, fmt.Errorf("команда запуска (entrypoint) не должна начинаться с пустого аргумента")
	}
	if err := validateExtraHosts(opts.extraHosts); err != nil {
		return nil, err
	}
	if err := validateDNSSettings(opts.dns, opts.dnsSearch, opts.dnsOptions); err != nil {
		return nil, err
	}
	capAdd, err := normalizeCapabilityList(hostCfg.CapAdd)
	if err != nil {
		return nil, err
	}
	capDrop, err := normalizeCapabilityList(hostCfg.CapDrop)
	if err != nil {
		return nil, err
	}
	opts.capAdd = capAdd
	opts.capDrop = capDrop
	devices, resolved, err := resolveDevices(hostCfg.Devices)
	if err != nil {
		return nil, err
	}
	opts.devices = devices
	opts.resolvedDevices = resolved
	if hostCfg.PidsLimit != nil {
		limit := *hostCfg.PidsLimit
		if limit < 1 || limit > 4_194_304 {
			return nil, fmt.Errorf("лимит процессов (pids limit) должен быть от 1 до 4194304")
		}
		opts.pidsLimit = &limit
	}
	ulimits, _, err := normalizeUlimits(hostCfg.Ulimits)
	if err != nil {
		return nil, err
	}
	opts.ulimits = ulimits
	if opts.memorySwap != 0 {
		if hostCfg.Memory == 0 {
			return nil, fmt.Errorf("лимит swap задаётся вместе с лимитом памяти")
		}
		if opts.memorySwap == -1 {
			// -1 — без ограничения swap.
		} else if opts.memorySwap < 0 || opts.memorySwap < hostCfg.Memory {
			return nil, fmt.Errorf("лимит swap не может быть меньше лимита памяти")
		}
	}
	if opts.cpuShares != 0 && (opts.cpuShares < 2 || opts.cpuShares > 262_144) {
		return nil, fmt.Errorf("вес CPU (cpu shares) должен быть от 2 до 262144")
	}
	normalizedSignal, sig, err := parseStopSignal(req.StopSignal)
	if err != nil {
		return nil, err
	}
	opts.stopSignal = normalizedSignal
	opts.stopSignalValue = sig
	if req.StopTimeout != nil {
		value := *req.StopTimeout
		if value < 0 || value > 300 {
			return nil, fmt.Errorf("таймаут остановки должен быть от 0 до 300 секунд")
		}
		opts.stopTimeout = &value
	}
	healthcheck, err := normalizeHealthcheck(req.Healthcheck)
	if err != nil {
		return nil, err
	}
	opts.healthcheck = healthcheck
	return opts, nil
}

func normalizeExposedPorts(values map[string]any) (map[string]struct{}, error) {
	if len(values) > 64 {
		return nil, fmt.Errorf("портов expose должно быть не больше 64")
	}
	out := make(map[string]struct{}, len(values))
	for key := range values {
		raw := strings.TrimSpace(key)
		if raw == "" {
			return nil, fmt.Errorf("пустой порт в ExposedPorts")
		}
		portPart := raw
		proto := "tcp"
		if idx := strings.Index(raw, "/"); idx >= 0 {
			portPart = raw[:idx]
			proto = strings.ToLower(raw[idx+1:])
		}
		port, err := strconv.Atoi(portPart)
		if err != nil || port < 1 || port > 65535 {
			return nil, fmt.Errorf("порт expose должен быть от 1 до 65535: %q", key)
		}
		if proto != "tcp" && proto != "udp" {
			return nil, fmt.Errorf("протокол expose должен быть tcp или udp: %q", key)
		}
		out[fmt.Sprintf("%d/%s", port, proto)] = struct{}{}
	}
	return out, nil
}

const guestAgentBinaryPath = "/usr/local/bin/stead-agent"

// initSpecOpt превращает контейнер в `docker run --init`: тот же статический
// бинарник агента монтируется как /dev/init и запускается PID 1 с маркером
// STEAD_INIT=1; он пересылает сигналы и собирает зомби, а команда контейнера
// идёт дочерним процессом.
func initSpecOpt() oci.SpecOpts {
	return func(_ context.Context, _ oci.Client, _ *containers.Container, s *specs.Spec) error {
		if s.Process == nil {
			s.Process = &specs.Process{}
		}
		args := append([]string{"/dev/init", "--"}, s.Process.Args...)
		s.Process.Args = args
		env := append([]string{}, s.Process.Env...)
		env = append(env, "STEAD_INIT=1")
		s.Process.Env = env
		s.Mounts = append(s.Mounts, specs.Mount{
			Destination: "/dev/init",
			Type:        "bind",
			Source:      guestAgentBinaryPath,
			Options:     []string{"rbind", "ro"},
		})
		return nil
	}
}

func resolvConfContent(dns, search, options []string) string {
	var b strings.Builder
	if len(dns) == 0 {
		b.WriteString("nameserver " + guestDNS + "\n")
	} else {
		for _, server := range dns {
			b.WriteString("nameserver " + strings.TrimSpace(server) + "\n")
		}
	}
	if len(search) > 0 {
		b.WriteString("search " + strings.Join(search, " ") + "\n")
	}
	if len(options) > 0 {
		b.WriteString("options " + strings.Join(options, " ") + "\n")
	}
	return b.String()
}

func capabilitySpecOpt(add, drop []string) oci.SpecOpts {
	return func(_ context.Context, _ oci.Client, _ *containers.Container, s *specs.Spec) error {
		if len(add) == 0 && len(drop) == 0 {
			return nil
		}
		if s.Process == nil {
			s.Process = &specs.Process{}
		}
		caps := s.Process.Capabilities
		if caps == nil || (len(caps.Bounding) == 0 && len(caps.Effective) == 0 && len(caps.Permitted) == 0) {
			caps = &specs.LinuxCapabilities{
				Bounding:    append([]string{}, defaultCapabilities...),
				Effective:   append([]string{}, defaultCapabilities...),
				Inheritable: append([]string{}, defaultCapabilities...),
				Permitted:   append([]string{}, defaultCapabilities...),
			}
		}
		if len(drop) > 0 {
			dropSet := map[string]bool{}
			dropAll := false
			for _, name := range drop {
				if name == "ALL" {
					dropAll = true
					break
				}
				dropSet[name] = true
			}
			if dropAll {
				caps = &specs.LinuxCapabilities{}
			} else {
				filter := func(list []string) []string {
					out := make([]string, 0, len(list))
					for _, name := range list {
						if !dropSet[name] {
							out = append(out, name)
						}
					}
					return out
				}
				caps.Bounding = filter(caps.Bounding)
				caps.Effective = filter(caps.Effective)
				caps.Inheritable = filter(caps.Inheritable)
				caps.Permitted = filter(caps.Permitted)
				caps.Ambient = filter(caps.Ambient)
			}
		}
		for _, name := range add {
			values := []string{name}
			if name == "ALL" {
				values = append([]string{}, allCapabilities...)
			}
			for _, capName := range values {
				caps.Bounding = appendUnique(caps.Bounding, capName)
				caps.Effective = appendUnique(caps.Effective, capName)
				caps.Inheritable = appendUnique(caps.Inheritable, capName)
				caps.Permitted = appendUnique(caps.Permitted, capName)
			}
		}
		s.Process.Capabilities = caps
		return nil
	}
}

func appendUnique(list []string, value string) []string {
	for _, existing := range list {
		if existing == value {
			return list
		}
	}
	return append(list, value)
}

func devicesSpecOpt(resolved []resolvedDevice) oci.SpecOpts {
	return func(_ context.Context, _ oci.Client, _ *containers.Container, s *specs.Spec) error {
		if len(resolved) == 0 {
			return nil
		}
		if s.Linux == nil {
			s.Linux = &specs.Linux{}
		}
		if s.Linux.Resources == nil {
			s.Linux.Resources = &specs.LinuxResources{}
		}
		for _, dev := range resolved {
			s.Linux.Devices = append(s.Linux.Devices, dev.spec)
			s.Linux.Resources.Devices = append(s.Linux.Resources.Devices, dev.cgroup)
		}
		return nil
	}
}

func ulimitsSpecOpt(rlimits []specs.POSIXRlimit) oci.SpecOpts {
	return func(_ context.Context, _ oci.Client, _ *containers.Container, s *specs.Spec) error {
		if len(rlimits) == 0 {
			return nil
		}
		if s.Process == nil {
			s.Process = &specs.Process{}
		}
		byType := map[string]specs.POSIXRlimit{}
		var order []string
		for _, existing := range s.Process.Rlimits {
			if _, ok := byType[existing.Type]; !ok {
				order = append(order, existing.Type)
			}
			byType[existing.Type] = existing
		}
		for _, limit := range rlimits {
			if _, ok := byType[limit.Type]; !ok {
				order = append(order, limit.Type)
			}
			byType[limit.Type] = limit
		}
		out := make([]specs.POSIXRlimit, 0, len(order))
		for _, name := range order {
			out = append(out, byType[name])
		}
		s.Process.Rlimits = out
		return nil
	}
}

func limitsSpecOpt(pidsLimit *int64, memorySwap int64, cpuShares int64) oci.SpecOpts {
	return func(_ context.Context, _ oci.Client, _ *containers.Container, s *specs.Spec) error {
		if pidsLimit == nil && memorySwap == 0 && cpuShares == 0 {
			return nil
		}
		if s.Linux == nil {
			s.Linux = &specs.Linux{}
		}
		if s.Linux.Resources == nil {
			s.Linux.Resources = &specs.LinuxResources{}
		}
		if pidsLimit != nil {
			limit := *pidsLimit
			s.Linux.Resources.Pids = &specs.LinuxPids{Limit: limit}
		}
		if memorySwap != 0 {
			if s.Linux.Resources.Memory == nil {
				s.Linux.Resources.Memory = &specs.LinuxMemory{}
			}
			swap := memorySwap
			s.Linux.Resources.Memory.Swap = &swap
		}
		if cpuShares != 0 {
			if s.Linux.Resources.CPU == nil {
				s.Linux.Resources.CPU = &specs.LinuxCPU{}
			}
			shares := uint64(cpuShares)
			s.Linux.Resources.CPU.Shares = &shares
		}
		return nil
	}
}

func workingDirSpecOpt(dir string) oci.SpecOpts {
	return func(_ context.Context, _ oci.Client, _ *containers.Container, s *specs.Spec) error {
		if dir == "" {
			return nil
		}
		if s.Process == nil {
			s.Process = &specs.Process{}
		}
		s.Process.Cwd = dir
		return nil
	}
}

func readonlyRootfsSpecOpt(readonly bool) oci.SpecOpts {
	return func(_ context.Context, _ oci.Client, _ *containers.Container, s *specs.Spec) error {
		if !readonly || s.Root == nil {
			return nil
		}
		s.Root.Readonly = true
		return nil
	}
}

func runOptionsSpecOpts(opts *runOptions) []oci.SpecOpts {
	out := []oci.SpecOpts{
		capabilitySpecOpt(opts.capAdd, opts.capDrop),
		devicesSpecOpt(opts.resolvedDevices),
		limitsSpecOpt(opts.pidsLimit, opts.memorySwap, opts.cpuShares),
		workingDirSpecOpt(opts.workingDir),
		readonlyRootfsSpecOpt(opts.readonlyRootfs),
	}
	_, rlimits, _ := normalizeUlimits(opts.ulimits)
	if len(rlimits) > 0 {
		out = append(out, ulimitsSpecOpt(rlimits))
	}
	return out
}

// validateContainerDevicePath нужна тестам и проверке относительных путей.
func validateContainerDevicePath(path string) bool {
	if !strings.HasPrefix(path, "/") || strings.Contains(path, "..") {
		return false
	}
	return filepath.Clean(path) == path
}
