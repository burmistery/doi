package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestListContainersWaitsForMetadataLoad(t *testing.T) {
	agent := &Agent{
		containers:      map[string]*managedContainer{},
		containersReady: make(chan struct{}),
	}
	request := httptest.NewRequest(http.MethodGet, "/containers/json?all=1", nil)
	recorder := httptest.NewRecorder()
	done := make(chan struct{})
	go func() {
		agent.ServeHTTP(recorder, request)
		close(done)
	}()
	select {
	case <-done:
		t.Fatal("список контейнеров отдан до загрузки метаданных")
	case <-time.After(60 * time.Millisecond):
	}
	agent.markContainersLoaded()
	select {
	case <-done:
	case <-time.After(time.Second):
		t.Fatal("список контейнеров не дождался загрузки метаданных")
	}
	if recorder.Code != http.StatusOK {
		t.Fatalf("код ответа %d, ожидали 200", recorder.Code)
	}
}

func TestPullReferenceCombinesRepositoryAndTag(t *testing.T) {
	cases := []struct {
		fromImage string
		tag       string
		want      string
	}{
		{"nginx", "alpine", "docker.io/library/nginx:alpine"},
		{"nginx", "", "docker.io/library/nginx:latest"},
		{"nginx:1.27", "", "docker.io/library/nginx:1.27"},
		{"nginx:1.27", "alpine", "docker.io/library/nginx:alpine"},
		{"ghcr.io/owner/app", "1", "ghcr.io/owner/app:1"},
		{"localhost:5000/app", "dev", "localhost:5000/app:dev"},
		{"nginx@sha256:" + strings.Repeat("a", 64), "", "docker.io/library/nginx@sha256:" + strings.Repeat("a", 64)},
	}
	for _, tc := range cases {
		got, err := pullReference(tc.fromImage, tc.tag)
		if err != nil {
			t.Errorf("pullReference(%q, %q): %v", tc.fromImage, tc.tag, err)
			continue
		}
		if got != tc.want {
			t.Errorf("pullReference(%q, %q) = %q, want %q", tc.fromImage, tc.tag, got, tc.want)
		}
	}
	if _, err := pullReference("", "latest"); err == nil {
		t.Error("пустой fromImage должен отклоняться")
	}
}

func TestPullImageRejectsEmptyReference(t *testing.T) {
	agent := &Agent{}
	request := httptest.NewRequest(http.MethodPost, "/images/create?tag=latest", nil)
	recorder := httptest.NewRecorder()
	agent.ServeHTTP(recorder, request)
	if recorder.Code != http.StatusBadRequest {
		t.Fatalf("код ответа %d, ожидали 400", recorder.Code)
	}
}

func TestNormalizeAndDisplayImageRef(t *testing.T) {
	cases := []struct {
		raw     string
		want    string
		display string
	}{
		{"nginx", "docker.io/library/nginx:latest", "nginx:latest"},
		{"nginx:alpine", "docker.io/library/nginx:alpine", "nginx:alpine"},
		{"docker.io/library/nginx:alpine", "docker.io/library/nginx:alpine", "nginx:alpine"},
		{"codercom/code-server:latest", "docker.io/codercom/code-server:latest", "codercom/code-server:latest"},
		{"ghcr.io/owner/app:1", "ghcr.io/owner/app:1", "ghcr.io/owner/app:1"},
		{"localhost:5000/app", "localhost:5000/app:latest", "localhost:5000/app:latest"},
		{"nginx@sha256:abc", "docker.io/library/nginx@sha256:abc", "nginx@sha256:abc"},
	}
	for _, tc := range cases {
		if got := normalizeImageRef(tc.raw); got != tc.want {
			t.Errorf("normalizeImageRef(%q) = %q, want %q", tc.raw, got, tc.want)
		}
		if got := displayImageRef(tc.want); got != tc.display {
			t.Errorf("displayImageRef(%q) = %q, want %q", tc.want, got, tc.display)
		}
	}
}

func TestImageRefMatches(t *testing.T) {
	cases := []struct {
		containerRef string
		imageName    string
		want         bool
	}{
		{"nginx:alpine", "docker.io/library/nginx:alpine", true},
		{"docker.io/library/nginx:alpine", "docker.io/library/nginx:alpine", true},
		{"nginx", "docker.io/library/nginx:latest", true},
		{"codercom/code-server:latest", "docker.io/library/nginx:alpine", false},
		{"", "docker.io/library/nginx:alpine", false},
		{"nginx:alpine", "", false},
		{"alpine", "docker.io/library/nginx:alpine", false},
	}
	for _, tc := range cases {
		if got := imageRefMatches(tc.containerRef, tc.imageName); got != tc.want {
			t.Errorf("imageRefMatches(%q, %q) = %v, want %v", tc.containerRef, tc.imageName, got, tc.want)
		}
	}
}

func TestBuildPortSpecs(t *testing.T) {
	var req CreateRequest
	raw := `{
		"ExposedPorts": {"80/tcp": {}, "443/tcp": {}},
		"HostConfig": {"PortBindings": {"80/tcp": [{"HostIp": "0.0.0.0", "HostPort": "18080"}]}}
	}`
	if err := json.Unmarshal([]byte(raw), &req); err != nil {
		t.Fatal(err)
	}
	if req.Env != nil {
		t.Fatalf("без Env ожидали nil, получили %v", req.Env)
	}
	ports := buildPortSpecs(req)
	if len(ports) != 2 {
		t.Fatalf("получено %d портов: %+v", len(ports), ports)
	}
	if ports[0].PrivatePort != 80 || ports[0].PublicPort == nil || *ports[0].PublicPort != 18080 {
		t.Errorf("порт 80 разобран неверно: %+v", ports[0])
	}
	if ports[1].PrivatePort != 443 || ports[1].PublicPort != nil {
		t.Errorf("порт 443 разобран неверно: %+v", ports[1])
	}
}

func TestShmSizeKB(t *testing.T) {
	var empty CreateRequest
	if got := shmSizeKB(empty); got != 65536 {
		t.Errorf("по умолчанию ждали 65536 КБ (64 МиБ), получили %d", got)
	}
	var configured CreateRequest
	if err := json.Unmarshal([]byte(`{"HostConfig":{"ShmSize":536870912}}`), &configured); err != nil {
		t.Fatal(err)
	}
	if got := shmSizeKB(configured); got != 524288 {
		t.Errorf("для 512m ждали 524288 КБ, получили %d", got)
	}
	var odd CreateRequest
	if err := json.Unmarshal([]byte(`{"HostConfig":{"ShmSize":1025}}`), &odd); err != nil {
		t.Fatal(err)
	}
	if got := shmSizeKB(odd); got != 2 {
		t.Errorf("для 1025 байт ждали округление до 2 КБ, получили %d", got)
	}
}

func TestValidContainerName(t *testing.T) {
	for _, name := range []string{"stead-web", "web_1.2", "A-b"} {
		if !validContainerName(name) {
			t.Errorf("имя %q должно быть допустимым", name)
		}
	}
	for _, name := range []string{"", "a/b", "имя", "a b", "a;rm"} {
		if validContainerName(name) {
			t.Errorf("имя %q должно быть отклонено", name)
		}
	}
}
