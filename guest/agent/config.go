package main

import (
	"encoding/json"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"

	specs "github.com/opencontainers/runtime-spec/specs-go"
)

var volumesDir = configGuestStateDir + "/volumes"

// MountSpec — том контейнера в метаданных и в inspect. Для type=volume
// Source — имя тома (каталог /var/lib/stead/volumes/<имя>), для type=bind —
// абсолютный путь в госте.
type MountSpec struct {
	Type     string `json:"Type"`
	Name     string `json:"Name,omitempty"`
	Source   string `json:"Source,omitempty"`
	Target   string `json:"Target"`
	ReadOnly bool   `json:"ReadOnly"`
}

type RestartPolicySpec struct {
	Name              string `json:"Name"`
	MaximumRetryCount int    `json:"MaximumRetryCount,omitempty"`
}

type LogConfigSpec struct {
	Type   string            `json:"Type"`
	Config map[string]string `json:"Config,omitempty"`
}

// ContainerConfig полностью сохраняется в метке containerd `stead.config`,
// поэтому создать/проинспектировать контейнер можно после перезапуска гостя.
type ContainerConfig struct {
	ImageRef       string              `json:"image"`
	ImageID        string              `json:"image_id,omitempty"`
	Cmd            []string            `json:"cmd,omitempty"`
	Entrypoint     []string            `json:"entrypoint,omitempty"`
	Env            []string            `json:"env,omitempty"`
	User           string              `json:"user,omitempty"`
	Labels         map[string]string   `json:"labels,omitempty"`
	Binds          []string            `json:"binds,omitempty"`
	Mounts         []MountSpec         `json:"mounts,omitempty"`
	Restart        RestartPolicySpec   `json:"restart"`
	ShmSize        int64               `json:"shm_size,omitempty"`
	Memory         int64               `json:"memory,omitempty"`
	NanoCpus       int64               `json:"nano_cpus,omitempty"`
	Privileged     bool                `json:"privileged,omitempty"`
	NetworkMode    string              `json:"network_mode"`
	ExtraHosts     []string            `json:"extra_hosts,omitempty"`
	DNS            []string            `json:"dns,omitempty"`
	DNSSearch      []string            `json:"dns_search,omitempty"`
	DNSOptions     []string            `json:"dns_options,omitempty"`
	CapAdd         []string            `json:"cap_add,omitempty"`
	CapDrop        []string            `json:"cap_drop,omitempty"`
	Devices        []CreateDevice      `json:"devices,omitempty"`
	ReadonlyRootfs bool                `json:"readonly_rootfs,omitempty"`
	PidsLimit      *int64              `json:"pids_limit,omitempty"`
	Ulimits        []CreateUlimit      `json:"ulimits,omitempty"`
	MemorySwap     int64               `json:"memory_swap,omitempty"`
	CPUShares      int64               `json:"cpu_shares,omitempty"`
	StopSignal     string              `json:"stop_signal,omitempty"`
	StopTimeout    *int64              `json:"stop_timeout,omitempty"`
	Healthcheck    *CreateHealthcheck  `json:"healthcheck,omitempty"`
	InitProcess    bool                `json:"init_process,omitempty"`
	ExposedPorts   map[string]struct{} `json:"exposed_ports,omitempty"`
	IpcMode        string              `json:"ipc_mode,omitempty"`
	PidMode        string              `json:"pid_mode,omitempty"`
	LogConfig      LogConfigSpec       `json:"log_config"`
	WorkingDir     string              `json:"working_dir,omitempty"`
	Hostname       string              `json:"hostname,omitempty"`
	Ports          []PortSpec          `json:"ports,omitempty"`
	Tty            bool                `json:"tty,omitempty"`
	OpenStdin      bool                `json:"open_stdin,omitempty"`
	AttachStdin    bool                `json:"attach_stdin,omitempty"`
	AttachStdout   bool                `json:"attach_stdout,omitempty"`
	AttachStderr   bool                `json:"attach_stderr,omitempty"`
}

func normalizeRestartPolicy(name string, maxRetries int) (RestartPolicySpec, error) {
	clean := strings.ToLower(strings.TrimSpace(name))
	if clean == "" {
		clean = "no"
	}
	switch clean {
	case "no", "always", "unless-stopped":
		return RestartPolicySpec{Name: clean}, nil
	case "on-failure":
		if maxRetries < 0 {
			return RestartPolicySpec{}, fmt.Errorf("MaximumRetryCount не может быть отрицательным")
		}
		return RestartPolicySpec{Name: clean, MaximumRetryCount: maxRetries}, nil
	default:
		return RestartPolicySpec{}, fmt.Errorf("неизвестная политика перезапуска %q", name)
	}
}

func normalizeLogConfig(cfg *CreateLogConfig) LogConfigSpec {
	if cfg == nil || strings.TrimSpace(cfg.Type) == "" {
		return LogConfigSpec{Type: "json-file"}
	}
	out := LogConfigSpec{Type: strings.TrimSpace(cfg.Type), Config: map[string]string{}}
	for key, value := range cfg.Config {
		if strings.TrimSpace(key) != "" {
			out.Config[key] = value
		}
	}
	if len(out.Config) == 0 {
		out.Config = nil
	}
	return out
}

func validVolumeName(name string) bool {
	if name == "" || name == "." || name == ".." || len(name) > 128 {
		return false
	}
	for _, r := range name {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') ||
			r == '-' || r == '_' || r == '.' {
			continue
		}
		return false
	}
	return true
}

func validContainerTarget(target string) bool {
	if !strings.HasPrefix(target, "/") || len(target) < 2 {
		return false
	}
	clean := filepath.Clean(target)
	if !strings.HasPrefix(clean, "/") || strings.Contains(clean, "/../") {
		return false
	}
	switch clean {
	case "/etc/hosts", "/etc/hostname", "/etc/resolv.conf":
		return false
	}
	return true
}

// parseMounts разбирает HostConfig.Binds (`source:target[:ro]`) и
// HostConfig.Mounts в единый список. Named source без ведущего `/` — том
// `/var/lib/stead/volumes/<имя>`; абсолютный путь — bind в госте.
func parseMounts(binds []string, mounts []CreateMount) ([]MountSpec, error) {
	var out []MountSpec
	seenTargets := map[string]bool{}
	addMount := func(m MountSpec) error {
		if !validContainerTarget(m.Target) {
			return fmt.Errorf("недопустимый путь монтирования %q", m.Target)
		}
		target := filepath.Clean(m.Target)
		m.Target = target
		if seenTargets[target] {
			return fmt.Errorf("путь %s смонтирован дважды", target)
		}
		seenTargets[target] = true
		switch m.Type {
		case "volume":
			if !validVolumeName(m.Name) {
				return fmt.Errorf("недопустимое имя тома %q", m.Name)
			}
			m.Source = ""
		case "bind":
			if !strings.HasPrefix(m.Source, "/") {
				return fmt.Errorf("bind-монтирование %s: исходный путь должен быть абсолютным", m.Source)
			}
			m.Source = filepath.Clean(m.Source)
			m.Name = ""
		default:
			return fmt.Errorf("тип монтирования %q не поддерживается (том или bind)", m.Type)
		}
		out = append(out, m)
		return nil
	}
	for _, raw := range binds {
		parts := strings.Split(strings.TrimSpace(raw), ":")
		if len(parts) < 2 || len(parts) > 3 || parts[0] == "" || parts[1] == "" {
			return nil, fmt.Errorf("неверный формат Binds %q (нужно source:target[:ro])", raw)
		}
		source, target := parts[0], parts[1]
		readOnly := len(parts) == 3 && strings.Contains(parts[2], "ro")
		m := MountSpec{Type: "volume", Name: source, Target: target, ReadOnly: readOnly}
		if strings.HasPrefix(source, "/") {
			m.Type = "bind"
			m.Source = source
			m.Name = ""
		}
		if err := addMount(m); err != nil {
			return nil, err
		}
	}
	for _, raw := range mounts {
		m := MountSpec{
			Type:     strings.ToLower(strings.TrimSpace(raw.Type)),
			Name:     strings.TrimSpace(raw.Source),
			Source:   strings.TrimSpace(raw.Source),
			Target:   strings.TrimSpace(raw.Target),
			ReadOnly: raw.ReadOnly,
		}
		if m.Type == "" {
			m.Type = "volume"
		}
		if err := addMount(m); err != nil {
			return nil, err
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Target < out[j].Target })
	return out, nil
}

func resolveMountSource(m MountSpec) string {
	if m.Type == "bind" {
		return m.Source
	}
	return filepath.Join(volumesDir, m.Name)
}

func ensureMountDirs(mounts []MountSpec) error {
	for _, m := range mounts {
		source := resolveMountSource(m)
		if err := os.MkdirAll(source, 0o755); err != nil {
			return fmt.Errorf("каталог тома %s: %w", source, err)
		}
	}
	return nil
}

func ociMountsFor(mounts []MountSpec) []specs.Mount {
	out := make([]specs.Mount, 0, len(mounts))
	for _, m := range mounts {
		options := []string{"rbind", "rw"}
		if m.ReadOnly {
			options = []string{"rbind", "ro"}
		}
		out = append(out, specs.Mount{
			Type:        "bind",
			Source:      resolveMountSource(m),
			Destination: m.Target,
			Options:     options,
		})
	}
	return out
}

func mergeEnv(base, extra []string) []string {
	out := append([]string{}, base...)
	index := map[string]int{}
	for i, item := range out {
		key := item
		if eq := strings.IndexByte(item, '='); eq >= 0 {
			key = item[:eq]
		}
		index[key] = i
	}
	for _, item := range extra {
		key := item
		if eq := strings.IndexByte(item, '='); eq >= 0 {
			key = item[:eq]
		}
		if i, ok := index[key]; ok {
			out[i] = item
		} else {
			index[key] = len(out)
			out = append(out, item)
		}
	}
	return out
}

func validateExtraHosts(extra []string) error {
	for _, raw := range extra {
		item := strings.TrimSpace(raw)
		idx := strings.Index(item, ":")
		if idx <= 0 || idx >= len(item)-1 {
			return fmt.Errorf("неверный формат ExtraHosts %q (нужно имя:адрес)", raw)
		}
		host := strings.TrimSpace(item[:idx])
		address := strings.TrimSpace(item[idx+1:])
		if host == "" || strings.ContainsAny(host, " 	\r\n") {
			return fmt.Errorf("неверный формат ExtraHosts %q (нужно имя:адрес)", raw)
		}
		if net.ParseIP(address) == nil || strings.ContainsAny(address, " 	\r\n") {
			return fmt.Errorf("неверный адрес в ExtraHosts %q", raw)
		}
	}
	return nil
}

func hostsFileContent(name, ip string, extraHosts []string) string {
	if ip == "" {
		ip = "127.0.0.1"
	}
	var b strings.Builder
	b.WriteString("127.0.0.1\tlocalhost\n")
	b.WriteString("::1\tlocalhost\n")
	b.WriteString(fmt.Sprintf("%s\t%s\n", ip, shortHostname(name)))
	for _, item := range extraHosts {
		idx := strings.Index(item, ":")
		if idx <= 0 || idx >= len(item)-1 {
			continue
		}
		host := strings.TrimSpace(item[:idx])
		addr := strings.TrimSpace(item[idx+1:])
		if host == "" || addr == "" {
			continue
		}
		b.WriteString(fmt.Sprintf("%s\t%s\n", addr, host))
	}
	return b.String()
}

// hostsFileContentWithPeers добавляет к /etc/hosts имена и адреса
// контейнеров той же сети/группы: так участники группы резолвят друг друга
// без отдельного DNS-сервера.
func hostsFileContentWithPeers(name, ip string, extraHosts []string, peers []hostPeer) string {
	return hostsFileContentWithPeersAndHost(name, shortHostname(name), ip, extraHosts, peers)
}

func hostsFileContentWithPeersAndHost(name, hostname, ip string, extraHosts []string, peers []hostPeer) string {
	if ip == "" {
		ip = "127.0.0.1"
	}
	if strings.TrimSpace(hostname) == "" {
		hostname = shortHostname(name)
	}
	var b strings.Builder
	b.WriteString("127.0.0.1	localhost\n")
	b.WriteString("::1	localhost\n")
	b.WriteString(fmt.Sprintf("%s	%s\n", ip, hostname))
	seen := map[string]bool{hostname: true}
	if short := shortHostname(name); short != hostname {
		b.WriteString(fmt.Sprintf("%s	%s\n", ip, short))
		seen[short] = true
	}
	sorted := append([]hostPeer{}, peers...)
	sort.Slice(sorted, func(i, j int) bool { return sorted[i].Name < sorted[j].Name })
	for _, peer := range sorted {
		if peer.Name == "" || peer.IP == "" || seen[peer.Name] {
			continue
		}
		seen[peer.Name] = true
		b.WriteString(fmt.Sprintf("%s\t%s\n", peer.IP, peer.Name))
	}
	for _, item := range extraHosts {
		idx := strings.Index(item, ":")
		if idx <= 0 || idx >= len(item)-1 {
			continue
		}
		host := strings.TrimSpace(item[:idx])
		addr := strings.TrimSpace(item[idx+1:])
		if host == "" || addr == "" || seen[host] {
			continue
		}
		seen[host] = true
		b.WriteString(fmt.Sprintf("%s\t%s\n", addr, host))
	}
	return b.String()
}

func formatDockerTime(raw string) string {
	if strings.TrimSpace(raw) == "" {
		return "0001-01-01T00:00:00Z"
	}
	if t, err := time.Parse(time.RFC3339Nano, raw); err == nil {
		return t.UTC().Format(time.RFC3339Nano)
	}
	return raw
}

func nowRFC3339Nano() string {
	return time.Now().UTC().Format(time.RFC3339Nano)
}

func parseContainerConfig(labels map[string]string) (ContainerConfig, bool) {
	raw := labels["stead.config"]
	if strings.TrimSpace(raw) == "" {
		return ContainerConfig{}, false
	}
	var cfg ContainerConfig
	if err := json.Unmarshal([]byte(raw), &cfg); err != nil {
		return ContainerConfig{}, false
	}
	return cfg, true
}

func boolToLabel(value bool) string {
	if value {
		return "1"
	}
	return "0"
}

func parseNanoCPUs(value int64) (specs.LinuxResources, error) {
	if value < 0 {
		return specs.LinuxResources{}, fmt.Errorf("NanoCpus не может быть отрицательным")
	}
	return specs.LinuxResources{}, nil
}

func formatPortBindings(ports []PortSpec) map[string]any {
	out := map[string]any{}
	for _, port := range ports {
		key := fmt.Sprintf("%d/%s", port.PrivatePort, port.Type)
		if port.PublicPort == nil {
			out[key] = nil
			continue
		}
		hostIP := port.HostIP
		if hostIP == "" {
			hostIP = "0.0.0.0"
		}
		out[key] = []map[string]string{{"HostIp": hostIP, "HostPort": strconv.Itoa(*port.PublicPort)}}
	}
	return out
}

func inspectMounts(mounts []MountSpec) []map[string]any {
	out := make([]map[string]any, 0, len(mounts))
	for _, m := range mounts {
		entry := map[string]any{
			"Type":        m.Type,
			"Source":      resolveMountSource(m),
			"Destination": m.Target,
			"Mode":        "",
			"RW":          !m.ReadOnly,
			"Propagation": "rprivate",
		}
		if m.Type == "volume" {
			entry["Name"] = m.Name
		}
		out = append(out, entry)
	}
	return out
}

// portConflictError — понятная ошибка занятости опубликованного порта.
type portConflictError struct {
	message string
}

func (e *portConflictError) Error() string { return e.message }

// checkStartPortConflict запрещает запуск контейнера, если его опубликованный
// порт уже слушает другой работающий контейнер или служебный порт агента.
func (a *Agent) checkStartPortConflict(mc *managedContainer) error {
	for _, port := range mc.Ports {
		if port.PublicPort == nil {
			continue
		}
		hostPort := *port.PublicPort
		proto := strings.ToLower(port.Type)
		if proto == "" {
			proto = "tcp"
		}
		if hostPort == configGuestDockerPort || hostPort == configGuestControlPort {
			return &portConflictError{message: fmt.Sprintf("порт %d занят служебным портом ядра", hostPort)}
		}
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	for _, other := range a.containers {
		if other.ID == mc.ID || other.State != "running" {
			continue
		}
		for _, port := range mc.Ports {
			if port.PublicPort == nil {
				continue
			}
			proto := strings.ToLower(port.Type)
			if proto == "" {
				proto = "tcp"
			}
			for _, used := range other.Ports {
				if used.PublicPort == nil || *used.PublicPort != *port.PublicPort {
					continue
				}
				usedProto := strings.ToLower(used.Type)
				if usedProto == "" {
					usedProto = "tcp"
				}
				if usedProto == proto {
					return &portConflictError{message: fmt.Sprintf(
						"порт %d уже занят контейнером «%s»", *port.PublicPort, other.Name)}
				}
			}
		}
	}
	return nil
}

// removeContainerVolumes удаляет каталоги именованных томов контейнера, если
// их больше не использует ни один другой контейнер.
func (a *Agent) removeContainerVolumes(mc *managedContainer) {
	names := map[string]bool{}
	for _, m := range mc.Mounts {
		if m.Type == "volume" && m.Name != "" {
			names[m.Name] = true
		}
	}
	if len(names) == 0 {
		return
	}
	a.mu.Lock()
	used := map[string]bool{}
	for _, other := range a.containers {
		if other.ID == mc.ID {
			continue
		}
		for _, m := range other.Mounts {
			if m.Type == "volume" && m.Name != "" {
				used[m.Name] = true
			}
		}
	}
	a.mu.Unlock()
	for name := range names {
		if used[name] {
			continue
		}
		path := filepath.Join(volumesDir, name)
		if err := os.RemoveAll(path); err == nil {
			say("том %s удалён вместе с контейнером %s", name, mc.Name)
		}
	}
}
