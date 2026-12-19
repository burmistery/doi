package main

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	specs "github.com/opencontainers/runtime-spec/specs-go"
)

func i64(value int64) *int64 { return &value }

func fullRunRequest() (*CreateRequest, *CreateHostConfig) {
	req := &CreateRequest{
		Entrypoint:  []string{"/entry.sh"},
		Hostname:    "web-1.example",
		WorkingDir:  "/srv/app",
		StopSignal:  "TERM",
		StopTimeout: i64(20),
		ExposedPorts: map[string]any{
			"8080/tcp": map[string]any{},
			"53/udp":   map[string]any{},
		},
		Healthcheck: &CreateHealthcheck{
			Test:        []string{"cmd", "/bin/check"},
			Interval:    int64(15 * time.Second),
			Timeout:     int64(4 * time.Second),
			Retries:     4,
			StartPeriod: int64(3 * time.Second),
		},
	}
	hc := &CreateHostConfig{
		ExtraHosts: []string{"db:172.20.0.3", "v6:::1"},
		DNS:        []string{"1.1.1.1", "2606:4700:4700::1111"},
		DNSSearch:  []string{"example.com", "local."},
		DNSOptions: []string{"ndots:2", "edns0"},
		CapAdd:     []string{"NET_ADMIN", "CAP_SYS_NICE"},
		CapDrop:    []string{"CAP_NET_RAW"},
		Devices: []CreateDevice{{
			PathOnHost:        "/dev/null",
			PathInContainer:   "/dev/custom-null",
			CgroupPermissions: "rm",
		}},
		ReadonlyRootfs: true,
		PidsLimit:      i64(128),
		Ulimits: []CreateUlimit{
			{Name: "NOFILE", Soft: 1024, Hard: 4096},
			{Name: "nproc", Soft: 100, Hard: 100},
		},
		Memory:     256 << 20,
		MemorySwap: 512 << 20,
		CPUShares:  256,
		Init:       true,
		IpcMode:    "private",
		PidMode:    "private",
	}
	return req, hc
}

func TestNormalizeRunOptionsAcceptsFullSet(t *testing.T) {
	req, hc := fullRunRequest()
	opts, err := normalizeRunOptions(req, hc)
	if err != nil {
		t.Fatalf("ожидали успех: %v", err)
	}
	if opts.hostname != "web-1.example" || opts.workingDir != "/srv/app" {
		t.Fatalf("hostname/workingDir: %+v", opts)
	}
	if strings.Join(opts.capAdd, ",") != "CAP_NET_ADMIN,CAP_SYS_NICE" {
		t.Fatalf("capAdd: %v", opts.capAdd)
	}
	if strings.Join(opts.capDrop, ",") != "CAP_NET_RAW" {
		t.Fatalf("capDrop: %v", opts.capDrop)
	}
	if opts.stopSignal != "SIGTERM" || opts.stopSignalValue != syscall.SIGTERM {
		t.Fatalf("stopSignal: %q %v", opts.stopSignal, opts.stopSignalValue)
	}
	if opts.stopTimeout == nil || *opts.stopTimeout != 20 {
		t.Fatalf("stopTimeout: %v", opts.stopTimeout)
	}
	if opts.memorySwap != 512<<20 || opts.cpuShares != 256 {
		t.Fatalf("limits: %+v", opts)
	}
	if len(opts.resolvedDevices) != 1 {
		t.Fatalf("devices: %+v", opts.resolvedDevices)
	}
	dev := opts.resolvedDevices[0]
	if dev.spec.Path != "/dev/custom-null" || dev.spec.Type != "c" {
		t.Fatalf("device spec: %+v", dev.spec)
	}
	if dev.cgroup.Access != "rm" || !dev.cgroup.Allow {
		t.Fatalf("device cgroup: %+v", dev.cgroup)
	}
	if opts.healthcheck == nil || opts.healthcheck.Test[0] != "CMD" ||
		opts.healthcheck.Interval != int64(15*time.Second) {
		t.Fatalf("healthcheck: %+v", opts.healthcheck)
	}
	if !opts.initProcess {
		t.Errorf("initProcess не установлен")
	}
	if len(opts.exposedPorts) != 2 {
		t.Errorf("exposedPorts: %+v", opts.exposedPorts)
	}
	if _, ok := opts.exposedPorts["8080/tcp"]; !ok {
		t.Errorf("нет 8080/tcp: %+v", opts.exposedPorts)
	}
	initSpec := &specs.Spec{
		Process: &specs.Process{Args: []string{"/entry.sh", "nginx"}, Env: []string{"A=1"}},
	}
	if err := initSpecOpt()(context.Background(), nil, nil, initSpec); err != nil {
		t.Fatal(err)
	}
	if strings.Join(initSpec.Process.Args, "|") != "/dev/init|--|/entry.sh|nginx" {
		t.Errorf("init args: %v", initSpec.Process.Args)
	}
	if len(initSpec.Mounts) != 1 || initSpec.Mounts[0].Destination != "/dev/init" ||
		initSpec.Mounts[0].Source != guestAgentBinaryPath {
		t.Errorf("init mount: %+v", initSpec.Mounts)
	}
	if len(initSpec.Process.Env) != 2 || initSpec.Process.Env[1] != "STEAD_INIT=1" {
		t.Errorf("init env: %v", initSpec.Process.Env)
	}

	spec := &specs.Spec{
		Process: &specs.Process{},
		Root:    &specs.Root{},
		Linux:   &specs.Linux{},
	}
	for _, opt := range runOptionsSpecOpts(opts) {
		if err := opt(context.Background(), nil, nil, spec); err != nil {
			t.Fatalf("spec opt: %v", err)
		}
	}
	if spec.Process.Cwd != "/srv/app" {
		t.Errorf("Cwd = %q", spec.Process.Cwd)
	}
	if !spec.Root.Readonly {
		t.Errorf("Root.Readonly не установлен")
	}
	if spec.Linux.Resources == nil || spec.Linux.Resources.Pids == nil ||
		spec.Linux.Resources.Pids.Limit != 128 {
		t.Errorf("PidsLimit: %+v", spec.Linux.Resources)
	}
	if spec.Linux.Resources.Memory == nil || spec.Linux.Resources.Memory.Swap == nil ||
		*spec.Linux.Resources.Memory.Swap != 512<<20 {
		t.Errorf("Memory.Swap: %+v", spec.Linux.Resources.Memory)
	}
	if spec.Linux.Resources.CPU == nil || spec.Linux.Resources.CPU.Shares == nil ||
		*spec.Linux.Resources.CPU.Shares != 256 {
		t.Errorf("CPU.Shares: %+v", spec.Linux.Resources.CPU)
	}
	if len(spec.Linux.Devices) != 1 || spec.Linux.Devices[0].Path != "/dev/custom-null" ||
		spec.Linux.Devices[0].Major != 1 || spec.Linux.Devices[0].Minor != 3 {
		t.Errorf("Devices: %+v", spec.Linux.Devices)
	}
	if len(spec.Linux.Resources.Devices) != 1 || spec.Linux.Resources.Devices[0].Access != "rm" {
		t.Errorf("Resources.Devices: %+v", spec.Linux.Resources.Devices)
	}
	caps := spec.Process.Capabilities
	if caps == nil {
		t.Fatalf("Capabilities не заданы")
	}
	has := func(list []string, want string) bool {
		for _, item := range list {
			if item == want {
				return true
			}
		}
		return false
	}
	for _, list := range [][]string{caps.Bounding, caps.Effective, caps.Permitted, caps.Inheritable} {
		if !has(list, "CAP_NET_ADMIN") || has(list, "CAP_NET_RAW") {
			t.Errorf("capabilities: %v", list)
		}
	}
	if len(spec.Process.Rlimits) != 2 {
		t.Errorf("Rlimits: %+v", spec.Process.Rlimits)
	}
	for _, limit := range spec.Process.Rlimits {
		if limit.Type == "RLIMIT_NOFILE" && (limit.Soft != 1024 || limit.Hard != 4096) {
			t.Errorf("RLIMIT_NOFILE: %+v", limit)
		}
	}
}

func TestNormalizeRunOptionsRejectsInvalidValues(t *testing.T) {
	cases := []struct {
		name string
		mod  func(*CreateRequest, *CreateHostConfig)
	}{
		{"имя хоста с пробелом", func(r *CreateRequest, h *CreateHostConfig) { r.Hostname = "bad host" }},
		{"имя хоста с подчёркиванием", func(r *CreateRequest, h *CreateHostConfig) { r.Hostname = "web_1" }},
		{"относительный рабочий каталог", func(r *CreateRequest, h *CreateHostConfig) { r.WorkingDir = "app" }},
		{"extra host без адреса", func(r *CreateRequest, h *CreateHostConfig) { h.ExtraHosts = []string{"db"} }},
		{"extra host с не-IP", func(r *CreateRequest, h *CreateHostConfig) { h.ExtraHosts = []string{"db:not-ip"} }},
		{"DNS не IP", func(r *CreateRequest, h *CreateHostConfig) { h.DNS = []string{"dns.local"} }},
		{"DNS search с пробелом", func(r *CreateRequest, h *CreateHostConfig) { h.DNSSearch = []string{"bad domain"} }},
		{"DNS option с пробелом", func(r *CreateRequest, h *CreateHostConfig) { h.DNSOptions = []string{"bad option"} }},
		{"неизвестная capability", func(r *CreateRequest, h *CreateHostConfig) { h.CapAdd = []string{"CAP_NOPE"} }},
		{"устройство не из /dev", func(r *CreateRequest, h *CreateHostConfig) {
			h.Devices = []CreateDevice{{PathOnHost: "/etc/passwd"}}
		}},
		{"несуществующее устройство", func(r *CreateRequest, h *CreateHostConfig) {
			h.Devices = []CreateDevice{{PathOnHost: "/dev/stead-no-such-device"}}
		}},
		{"права устройства", func(r *CreateRequest, h *CreateHostConfig) {
			h.Devices = []CreateDevice{{PathOnHost: "/dev/null", CgroupPermissions: "rwx"}}
		}},
		{"дубль устройства", func(r *CreateRequest, h *CreateHostConfig) {
			h.Devices = []CreateDevice{{PathOnHost: "/dev/null"}, {PathOnHost: "/dev/null"}}
		}},
		{"pids 0", func(r *CreateRequest, h *CreateHostConfig) { h.PidsLimit = i64(0) }},
		{"неизвестный ulimit", func(r *CreateRequest, h *CreateHostConfig) {
			h.Ulimits = []CreateUlimit{{Name: "nonsense", Soft: 1, Hard: 1}}
		}},
		{"ulimit soft > hard", func(r *CreateRequest, h *CreateHostConfig) {
			h.Ulimits = []CreateUlimit{{Name: "nofile", Soft: 10, Hard: 5}}
		}},
		{"дубль ulimit", func(r *CreateRequest, h *CreateHostConfig) {
			h.Ulimits = []CreateUlimit{{Name: "nofile", Soft: 1, Hard: 2}, {Name: "NOFILE", Soft: 1, Hard: 2}}
		}},
		{"swap без памяти", func(r *CreateRequest, h *CreateHostConfig) { h.Memory = 0; h.MemorySwap = 1 << 20 }},
		{"swap меньше памяти", func(r *CreateRequest, h *CreateHostConfig) {
			h.Memory = 512 << 20
			h.MemorySwap = 256 << 20
		}},
		{"swap отрицательный", func(r *CreateRequest, h *CreateHostConfig) { h.Memory = 256 << 20; h.MemorySwap = -2 }},
		{"cpu shares 1", func(r *CreateRequest, h *CreateHostConfig) { h.CPUShares = 1 }},
		{"cpu shares слишком много", func(r *CreateRequest, h *CreateHostConfig) { h.CPUShares = 262145 }},
		{"неизвестный сигнал", func(r *CreateRequest, h *CreateHostConfig) { r.StopSignal = "SIGNOPE" }},
		{"сигнал 99", func(r *CreateRequest, h *CreateHostConfig) { r.StopSignal = "99" }},
		{"таймаут остановки", func(r *CreateRequest, h *CreateHostConfig) { r.StopTimeout = i64(301) }},
		{"пустой entrypoint", func(r *CreateRequest, h *CreateHostConfig) { r.Entrypoint = []string{" ", "sh"} }},
		{"healthcheck без команды", func(r *CreateRequest, h *CreateHostConfig) {
			r.Healthcheck = &CreateHealthcheck{Test: []string{"CMD"}}
		}},
		{"healthcheck неизвестный режим", func(r *CreateRequest, h *CreateHostConfig) {
			r.Healthcheck = &CreateHealthcheck{Test: []string{"EXEC", "true"}}
		}},
		{"healthcheck interval 0ns", func(r *CreateRequest, h *CreateHostConfig) {
			r.Healthcheck = &CreateHealthcheck{Test: []string{"CMD", "true"}, Interval: 100}
		}},
		{"healthcheck retries 101", func(r *CreateRequest, h *CreateHostConfig) {
			r.Healthcheck = &CreateHealthcheck{Test: []string{"CMD", "true"}, Retries: 101}
		}},
		{"expose bad key", func(r *CreateRequest, h *CreateHostConfig) {
			r.ExposedPorts = map[string]any{"abc": map[string]any{}}
		}},
		{"expose port 0", func(r *CreateRequest, h *CreateHostConfig) {
			r.ExposedPorts = map[string]any{"0/tcp": map[string]any{}}
		}},
		{"expose protocol", func(r *CreateRequest, h *CreateHostConfig) {
			r.ExposedPorts = map[string]any{"80/sctp": map[string]any{}}
		}},
		{"ipc host", func(r *CreateRequest, h *CreateHostConfig) { h.IpcMode = "host" }},
		{"ipc shareable", func(r *CreateRequest, h *CreateHostConfig) { h.IpcMode = "shareable" }},
		{"pid host", func(r *CreateRequest, h *CreateHostConfig) { h.PidMode = "host" }},
		{"pid container", func(r *CreateRequest, h *CreateHostConfig) { h.PidMode = "container:abc" }},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			req, hc := fullRunRequest()
			tc.mod(req, hc)
			if _, err := normalizeRunOptions(req, hc); err == nil {
				t.Fatalf("ожидали ошибку для %s", tc.name)
			}
		})
	}
}

func TestCapabilitiesDropAllAndAdd(t *testing.T) {
	spec := &specs.Spec{
		Process: &specs.Process{
			Capabilities: &specs.LinuxCapabilities{
				Bounding:  []string{"CAP_CHOWN", "CAP_KILL"},
				Effective: []string{"CAP_CHOWN", "CAP_KILL"},
				Ambient:   []string{"CAP_KILL"},
			},
		},
	}
	opt := capabilitySpecOpt([]string{"CAP_NET_ADMIN"}, []string{"ALL"})
	if err := opt(context.Background(), nil, nil, spec); err != nil {
		t.Fatal(err)
	}
	caps := spec.Process.Capabilities
	for _, list := range [][]string{caps.Bounding, caps.Effective, caps.Permitted, caps.Inheritable} {
		if len(list) != 1 || list[0] != "CAP_NET_ADMIN" {
			t.Errorf("capabilities после drop ALL + add NET_ADMIN: %v", list)
		}
	}
	if len(caps.Ambient) != 0 {
		t.Errorf("Ambient должен быть пуст: %v", caps.Ambient)
	}
}

func TestUlimitsMergeAndLimitsWithoutPids(t *testing.T) {
	spec := &specs.Spec{
		Process: &specs.Process{
			Rlimits: []specs.POSIXRlimit{{Type: "RLIMIT_NOFILE", Soft: 1, Hard: 2}},
		},
	}
	opt := ulimitsSpecOpt([]specs.POSIXRlimit{
		{Type: "RLIMIT_NOFILE", Soft: 10, Hard: 20},
		{Type: "RLIMIT_NPROC", Soft: 5, Hard: 5},
	})
	if err := opt(context.Background(), nil, nil, spec); err != nil {
		t.Fatal(err)
	}
	if len(spec.Process.Rlimits) != 2 {
		t.Fatalf("Rlimits: %+v", spec.Process.Rlimits)
	}
	if spec.Process.Rlimits[0].Type != "RLIMIT_NOFILE" || spec.Process.Rlimits[0].Soft != 10 {
		t.Errorf("не перекрыт RLIMIT_NOFILE: %+v", spec.Process.Rlimits)
	}
	if spec.Process.Rlimits[1].Type != "RLIMIT_NPROC" {
		t.Errorf("нет RLIMIT_NPROC: %+v", spec.Process.Rlimits)
	}

	spec = &specs.Spec{Process: &specs.Process{}, Linux: &specs.Linux{}}
	opt = limitsSpecOpt(nil, -1, 0)
	if err := opt(context.Background(), nil, nil, spec); err != nil {
		t.Fatal(err)
	}
	if spec.Linux.Resources == nil || spec.Linux.Resources.Memory == nil ||
		spec.Linux.Resources.Memory.Swap == nil || *spec.Linux.Resources.Memory.Swap != -1 {
		t.Errorf("swap -1: %+v", spec.Linux.Resources)
	}
	if spec.Linux.Resources.Pids != nil || spec.Linux.Resources.CPU != nil {
		t.Errorf("не должно быть pids/cpu: %+v", spec.Linux.Resources)
	}
}

func TestResolvConfAndContainerFiles(t *testing.T) {
	if got := resolvConfContent(nil, nil, nil); got != "nameserver "+guestDNS+"\n" {
		t.Errorf("default resolv: %q", got)
	}
	got := resolvConfContent([]string{"1.1.1.1", "8.8.8.8"}, []string{"example.com"}, []string{"ndots:2", "edns0"})
	for _, want := range []string{"nameserver 1.1.1.1\n", "nameserver 8.8.8.8\n", "search example.com\n", "options ndots:2 edns0\n"} {
		if !strings.Contains(got, want) {
			t.Errorf("в resolv нет %q:\n%s", want, got)
		}
	}

	oldState := stateDir
	stateDir = t.TempDir()
	defer func() { stateDir = oldState }()
	a := &Agent{}
	a.writeContainerFilesOptions(containerFileOptions{
		ID:         "id1",
		Name:       "web",
		Hostname:   "web-custom",
		Mode:       "bridge",
		DNS:        []string{"1.1.1.1"},
		DNSSearch:  []string{"example.com"},
		DNSOptions: []string{"ndots:2"},
		ExtraHosts: []string{"db:172.20.0.3"},
	})
	dir := filepath.Join(stateDir, "containers", "id1")
	resolv, err := os.ReadFile(filepath.Join(dir, "resolv.conf"))
	if err != nil || !strings.Contains(string(resolv), "nameserver 1.1.1.1") {
		t.Fatalf("resolv.conf: %v %q", err, resolv)
	}
	hostname, _ := os.ReadFile(filepath.Join(dir, "hostname"))
	if strings.TrimSpace(string(hostname)) != "web-custom" {
		t.Errorf("hostname: %q", hostname)
	}
	hosts, _ := os.ReadFile(filepath.Join(dir, "hosts"))
	for _, want := range []string{"web-custom", "web\n", "172.20.0.3\tdb"} {
		if !strings.Contains(string(hosts), want) {
			t.Errorf("в hosts нет %q:\n%s", want, hosts)
		}
	}
	mounts := containerMounts("id1")
	if len(mounts) != 3 || mounts[2].Source != filepath.Join(dir, "resolv.conf") {
		t.Errorf("containerMounts: %+v", mounts)
	}
}

func TestStopSignalParsing(t *testing.T) {
	cases := map[string]syscall.Signal{
		"TERM": syscall.SIGTERM, "SIGINT": syscall.SIGINT, "15": syscall.SIGTERM, "": syscall.SIGTERM,
	}
	for raw, want := range cases {
		if _, got, err := parseStopSignal(raw); err != nil || got != want {
			t.Errorf("%q: got %v err %v, want %v", raw, got, err, want)
		}
	}
	if _, _, err := parseStopSignal("65"); err == nil {
		t.Error("ожидали ошибку для 65")
	}
	if _, _, err := parseStopSignal("SIGNOPE"); err == nil {
		t.Error("ожидали ошибку для SIGNOPE")
	}
}

func TestNormalizeHealthcheckDefaultsAndNone(t *testing.T) {
	if hc, err := normalizeHealthcheck(&CreateHealthcheck{Test: []string{"NONE"}}); err != nil || hc != nil {
		t.Fatalf("NONE: %v %v", hc, err)
	}
	hc, err := normalizeHealthcheck(&CreateHealthcheck{Test: []string{"cmd", "/bin/true"}})
	if err != nil {
		t.Fatal(err)
	}
	if hc.Test[0] != "CMD" || hc.Interval != int64(30*time.Second) ||
		hc.Timeout != int64(30*time.Second) || hc.Retries != 3 {
		t.Errorf("defaults: %+v", hc)
	}
	if _, err := normalizeHealthcheck(&CreateHealthcheck{Test: []string{"NONE", "x"}}); err == nil {
		t.Error("NONE с аргументом должен быть ошибкой")
	}
	if _, err := normalizeHealthcheck(&CreateHealthcheck{Test: []string{"CMD-SHELL", "true", "extra"}}); err == nil {
		t.Error("CMD-SHELL с лишним аргументом должен быть ошибкой")
	}
}

func TestApplyHealthResultTransitions(t *testing.T) {
	now := time.Now()
	state := &healthState{Status: "starting"}
	// Неудача в начальном периоде: остаёмся starting, счётчик растёт.
	applyHealthResult(state, 1, "fail", now, now, 2, true)
	if state.Status != "starting" || state.FailingStreak != 1 {
		t.Fatalf("start period failure: %+v", state)
	}
	applyHealthResult(state, 1, "fail", now, now, 2, true)
	if state.Status != "starting" || state.FailingStreak != 2 {
		t.Fatalf("start period failure 2: %+v", state)
	}
	// Успех: healthy и счётчик сброшен.
	applyHealthResult(state, 0, "ok", now, now, 2, false)
	if state.Status != "healthy" || state.FailingStreak != 0 || len(state.Log) != 3 {
		t.Fatalf("success: %+v", state)
	}
	// После периода: retries неудач подряд → unhealthy.
	applyHealthResult(state, 1, "fail", now, now, 2, false)
	if state.Status != "healthy" || state.FailingStreak != 1 {
		t.Fatalf("первая неудача: %+v", state)
	}
	applyHealthResult(state, 1, "fail", now, now, 2, false)
	if state.Status != "unhealthy" || state.FailingStreak != 2 {
		t.Fatalf("вторая неудача: %+v", state)
	}
	// Журнал ограничен 5 последними записями.
	for i := 0; i < 10; i++ {
		applyHealthResult(state, 0, "ok", now, now, 2, false)
	}
	if len(state.Log) != 5 {
		t.Errorf("журнал healthcheck: %d записей", len(state.Log))
	}
	if args, err := healthcheckArgs([]string{"CMD-SHELL", "echo ok"}); err != nil ||
		strings.Join(args, "|") != "/bin/sh|-c|echo ok" {
		t.Errorf("CMD-SHELL: %v %v", args, err)
	}
	if args, err := healthcheckArgs([]string{"CMD", "a", "b"}); err != nil || strings.Join(args, "|") != "a|b" {
		t.Errorf("CMD: %v %v", args, err)
	}
	if _, err := healthcheckArgs([]string{"NONE"}); err == nil {
		t.Error("NONE не должен запускаться как команда")
	}
	buf := &healthOutputBuffer{limit: 4}
	_, _ = buf.Write([]byte("abcdef"))
	if buf.String() != "abcd" {
		t.Errorf("healthOutputBuffer: %q", buf.String())
	}
}

func TestContainerConfigRoundTripsNewFields(t *testing.T) {
	mc := &managedContainer{
		Name:            "web",
		ImageRef:        "nginx",
		Hostname:        "web-custom",
		WorkingDir:      "/srv",
		DNS:             []string{"1.1.1.1"},
		DNSSearch:       []string{"example.com"},
		DNSOptions:      []string{"ndots:2"},
		CapAdd:          []string{"CAP_NET_ADMIN"},
		CapDrop:         []string{"CAP_NET_RAW"},
		Devices:         []CreateDevice{{PathOnHost: "/dev/null", PathInContainer: "/dev/null", CgroupPermissions: "rwm"}},
		ReadonlyRootfs:  true,
		PidsLimit:       i64(64),
		Ulimits:         []CreateUlimit{{Name: "nofile", Soft: 100, Hard: 200}},
		MemorySwap:      512 << 20,
		CPUShares:       256,
		StopSignal:      "SIGINT",
		StopSignalValue: syscall.SIGINT,
		StopTimeout:     i64(12),
		Healthcheck:     &CreateHealthcheck{Test: []string{"CMD", "true"}, Interval: int64(time.Second), Timeout: int64(time.Second), Retries: 2},
		InitProcess:     true,
		ExposedPorts:    map[string]struct{}{"8080/tcp": {}},
		Tty:             true,
		OpenStdin:       true,
		IpcMode:         "private",
		PidMode:         "private",
	}
	cfg := mc.toConfig()
	raw, err := json.Marshal(cfg)
	if err != nil {
		t.Fatal(err)
	}
	var decoded ContainerConfig
	if err := json.Unmarshal(raw, &decoded); err != nil {
		t.Fatal(err)
	}
	restored := &managedContainer{Name: "web"}
	restored.applyConfig(decoded)
	if restored.Hostname != "web-custom" || restored.WorkingDir != "/srv" ||
		restored.ReadonlyRootfs != true || restored.MemorySwap != 512<<20 ||
		restored.CPUShares != 256 || restored.StopSignal != "SIGINT" ||
		restored.StopSignalValue != syscall.SIGINT || restored.StopTimeout == nil ||
		*restored.StopTimeout != 12 || restored.PidsLimit == nil || *restored.PidsLimit != 64 ||
		len(restored.DNS) != 1 || len(restored.CapAdd) != 1 || len(restored.Devices) != 1 ||
		len(restored.Ulimits) != 1 || restored.Healthcheck == nil ||
		restored.Healthcheck.Test[0] != "CMD" || restored.Healthcheck.Retries != 2 ||
		!restored.InitProcess || len(restored.ExposedPorts) != 1 ||
		!restored.Tty || !restored.OpenStdin || restored.IpcMode != "private" ||
		restored.PidMode != "private" {
		t.Fatalf("после roundtrip: %+v", restored)
	}
}

func TestTtyNormalizesOpenStdinAndCreateJSON(t *testing.T) {
	var req CreateRequest
	if err := json.Unmarshal([]byte(`{"Image":"nginx","Tty":true,"OpenStdin":true,"HostConfig":{"IpcMode":"private","PidMode":"private"}}`), &req); err != nil {
		t.Fatal(err)
	}
	tty, openStdin := normalizeStdin(&req)
	if !tty || !openStdin {
		t.Fatalf("tty=%v openStdin=%v", tty, openStdin)
	}
	var onlyTty CreateRequest
	if err := json.Unmarshal([]byte(`{"Image":"nginx","Tty":true}`), &onlyTty); err != nil {
		t.Fatal(err)
	}
	tty, openStdin = normalizeStdin(&onlyTty)
	if !tty || !openStdin {
		t.Fatalf("Tty без OpenStdin должен включать stdin: tty=%v openStdin=%v", tty, openStdin)
	}
	// Проверяем, что конфигурация контейнера в agent.state несёт Tty/OpenStdin.
	mc := &managedContainer{Name: "term", ImageRef: "nginx", Tty: tty, OpenStdin: openStdin}
	cfg := mc.toConfig()
	if !cfg.Tty || !cfg.OpenStdin {
		t.Fatalf("config.json: tty=%v open_stdin=%v", cfg.Tty, cfg.OpenStdin)
	}
	raw, err := json.Marshal(cfg)
	if err != nil {
		t.Fatal(err)
	}
	var decoded ContainerConfig
	if err := json.Unmarshal(raw, &decoded); err != nil {
		t.Fatal(err)
	}
	restored := &managedContainer{Name: "term"}
	restored.applyConfig(decoded)
	if !restored.Tty || !restored.OpenStdin {
		t.Fatalf("после восстановления: tty=%v openStdin=%v", restored.Tty, restored.OpenStdin)
	}
}

func TestRunAsInitForwardsExitCode(t *testing.T) {
	oldArgs := os.Args
	os.Args = []string{"/dev/init", "--", "/bin/sh", "-c", "exit 7"}
	defer func() { os.Args = oldArgs }()
	t.Setenv("STEAD_INIT", "1")
	if code := runAsInit(); code != 7 {
		t.Fatalf("runAsInit вернул %d, ожидали 7", code)
	}
}
