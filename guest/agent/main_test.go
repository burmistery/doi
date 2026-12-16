package main

import (
	"encoding/json"
	"testing"
)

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
