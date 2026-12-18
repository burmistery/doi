package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestParseMounts(t *testing.T) {
	mounts, err := parseMounts(
		[]string{"data:/data:ro", "/host/dir:/opt/host"},
		[]CreateMount{{Type: "volume", Source: "cache", Target: "/cache"}},
	)
	if err != nil {
		t.Fatalf("parseMounts: %v", err)
	}
	if len(mounts) != 3 {
		t.Fatalf("ожидали 3 монтирования, получили %d", len(mounts))
	}
	byTarget := map[string]MountSpec{}
	for _, m := range mounts {
		byTarget[m.Target] = m
	}
	if m := byTarget["/data"]; m.Type != "volume" || m.Name != "data" || m.Source != "" || !m.ReadOnly {
		t.Fatalf("том data разобран неверно: %+v", m)
	}
	if m := byTarget["/opt/host"]; m.Type != "bind" || m.Source != "/host/dir" || m.ReadOnly {
		t.Fatalf("bind разобран неверно: %+v", m)
	}
	if m := byTarget["/cache"]; m.Type != "volume" || m.Name != "cache" {
		t.Fatalf("том cache разобран неверно: %+v", m)
	}
}

func TestParseMountsRejectsInvalid(t *testing.T) {
	cases := []struct {
		name   string
		binds  []string
		mounts []CreateMount
	}{
		{"нет двоеточия", []string{"data"}, nil},
		{"плохой том", []string{"../escape:/data"}, nil},
		{"относительный путь в Mounts bind", nil, []CreateMount{{Type: "bind", Source: "rel", Target: "/x"}}},
		{"служебный путь", []string{"data:/etc/hosts"}, nil},
		{"дубль пути", []string{"a:/data", "b:/data"}, nil},
		{"неизвестный тип", nil, []CreateMount{{Type: "tmpfs", Source: "x", Target: "/x"}}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := parseMounts(tc.binds, tc.mounts); err == nil {
				t.Fatalf("ожидали ошибку для %v / %+v", tc.binds, tc.mounts)
			}
		})
	}
}

func TestHostsFileContent(t *testing.T) {
	content := hostsFileContent("web", "172.20.0.2", []string{"db:172.20.0.3", "flat=10.0.0.1"})
	for _, want := range []string{
		"127.0.0.1\tlocalhost",
		"172.20.0.2\tweb",
		"172.20.0.3\tdb",
	} {
		if !strings.Contains(content, want) {
			t.Errorf("в hosts нет %q:\n%s", want, content)
		}
	}
	// Неверная запись ExtraHosts не должна ломать файл.
	bad := hostsFileContent("web", "", []string{"без-двоеточия"})
	if strings.Contains(bad, "без-двоеточия") {
		t.Errorf("неверный ExtraHosts попал в hosts: %s", bad)
	}
}

func TestNormalizeRestartPolicy(t *testing.T) {
	cases := []struct {
		name    string
		max     int
		want    RestartPolicySpec
		wantErr bool
	}{
		{"", 0, RestartPolicySpec{Name: "no"}, false},
		{"no", 0, RestartPolicySpec{Name: "no"}, false},
		{"always", 0, RestartPolicySpec{Name: "always"}, false},
		{"unless-stopped", 0, RestartPolicySpec{Name: "unless-stopped"}, false},
		{"on-failure", 3, RestartPolicySpec{Name: "on-failure", MaximumRetryCount: 3}, false},
		{"on-failure", -1, RestartPolicySpec{}, true},
		{"restart", 0, RestartPolicySpec{}, true},
	}
	for _, tc := range cases {
		got, err := normalizeRestartPolicy(tc.name, tc.max)
		if (err != nil) != tc.wantErr {
			t.Fatalf("normalizeRestartPolicy(%q, %d) err=%v, wantErr=%v", tc.name, tc.max, err, tc.wantErr)
		}
		if !tc.wantErr && got != tc.want {
			t.Errorf("normalizeRestartPolicy(%q, %d) = %+v, хотим %+v", tc.name, tc.max, got, tc.want)
		}
	}
}

func TestMergeEnvOverridesSameKey(t *testing.T) {
	got := mergeEnv([]string{"PATH=/bin", "A=1"}, []string{"A=2", "B=3"})
	want := []string{"PATH=/bin", "A=2", "B=3"}
	if strings.Join(got, ",") != strings.Join(want, ",") {
		t.Fatalf("mergeEnv = %v, хотим %v", got, want)
	}
}

func TestContainerConfigRoundTrip(t *testing.T) {
	cfg := ContainerConfig{
		ImageRef:    "nginx:alpine",
		ImageID:     "sha256:abc",
		Cmd:         []string{"nginx", "-g", "daemon off;"},
		Entrypoint:  []string{"/docker-entrypoint.sh"},
		Env:         []string{"A=1"},
		User:        "1000:1000",
		Labels:      map[string]string{"com.example.x": "1"},
		Mounts:      []MountSpec{{Type: "volume", Name: "data", Target: "/data", ReadOnly: true}},
		Restart:     RestartPolicySpec{Name: "on-failure", MaximumRetryCount: 3},
		ShmSize:     128 << 20,
		Memory:      128 << 20,
		NanoCpus:    500_000_000,
		Privileged:  true,
		NetworkMode: "bridge",
		ExtraHosts:  []string{"db:172.20.0.3"},
		AutoStart:   true,
		LogConfig:   LogConfigSpec{Type: "json-file", Config: map[string]string{"max-size": "10m"}},
		Ports:       []PortSpec{{PrivatePort: 80, PublicPort: intPtr(8080), Type: "tcp", HostIP: "127.0.0.1"}},
	}
	raw, err := json.Marshal(cfg)
	if err != nil {
		t.Fatal(err)
	}
	parsed, ok := parseContainerConfig(map[string]string{"stead.config": string(raw)})
	if !ok {
		t.Fatalf("parseContainerConfig не разобрал %s", raw)
	}
	if parsed.Restart != cfg.Restart || parsed.Memory != cfg.Memory || parsed.NanoCpus != cfg.NanoCpus ||
		!parsed.Privileged || parsed.User != cfg.User || !parsed.AutoStart || len(parsed.Mounts) != 1 ||
		parsed.Mounts[0].Name != "data" || !parsed.Mounts[0].ReadOnly || parsed.Ports[0].HostIP != "127.0.0.1" {
		t.Fatalf("конфиг после разбора отличается: %+v", parsed)
	}
}

func TestCheckStartPortConflict(t *testing.T) {
	otherPort := 8080
	selfPort := 8080
	a := &Agent{containers: map[string]*managedContainer{
		"other": {ID: "other", Name: "web", State: "running", Ports: []PortSpec{{PrivatePort: 80, PublicPort: &otherPort, Type: "tcp"}}},
		"self":  {ID: "self", Name: "api", State: "exited", Ports: []PortSpec{{PrivatePort: 80, PublicPort: &selfPort, Type: "tcp"}}},
	}}
	err := a.checkStartPortConflict(a.containers["self"])
	if err == nil {
		t.Fatal("ожидали конфликт порта 8080")
	}
	if !strings.Contains(err.Error(), "web") || !strings.Contains(err.Error(), "8080") {
		t.Fatalf("непонятная ошибка конфликта: %v", err)
	}
	// Остановленный контейнер не занимает порт.
	a.containers["other"].State = "exited"
	if err := a.checkStartPortConflict(a.containers["self"]); err != nil {
		t.Fatalf("остановленный контейнер не должен конфликтовать: %v", err)
	}
	// Служебный порт ядра.
	servicePort := configGuestDockerPort
	a.containers["self"].Ports = []PortSpec{{PrivatePort: 80, PublicPort: &servicePort, Type: "tcp"}}
	if err := a.checkStartPortConflict(a.containers["self"]); err == nil {
		t.Fatal("ожидали конфликт со служебным портом")
	}
}

func TestRemoveContainerVolumesKeepsShared(t *testing.T) {
	root := t.TempDir()
	saved := volumesDir
	volumesDir = root
	defer func() { volumesDir = saved }()

	mustMkdir := func(name string) string {
		path := filepath.Join(root, name)
		if err := os.MkdirAll(path, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(path, "f"), []byte("x"), 0o644); err != nil {
			t.Fatal(err)
		}
		return path
	}
	own := mustMkdir("own")
	shared := mustMkdir("shared")
	bind := mustMkdir("bind")

	victim := &managedContainer{ID: "v", Name: "victim", Mounts: []MountSpec{
		{Type: "volume", Name: "own", Target: "/own"},
		{Type: "volume", Name: "shared", Target: "/shared"},
		{Type: "bind", Source: bind, Target: "/bind"},
	}}
	other := &managedContainer{ID: "o", Name: "other", Mounts: []MountSpec{
		{Type: "volume", Name: "shared", Target: "/shared"},
	}}
	a := &Agent{containers: map[string]*managedContainer{"v": victim, "o": other}}
	a.removeContainerVolumes(victim)
	if _, err := os.Stat(own); !os.IsNotExist(err) {
		t.Fatalf("том own должен быть удалён: %v", err)
	}
	if _, err := os.Stat(shared); err != nil {
		t.Fatalf("общий том shared удалён: %v", err)
	}
	if _, err := os.Stat(bind); err != nil {
		t.Fatalf("bind-каталог удалён: %v", err)
	}
}

func intPtr(v int) *int { return &v }
