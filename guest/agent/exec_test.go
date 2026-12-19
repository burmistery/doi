package main

import (
	"testing"

	specs "github.com/opencontainers/runtime-spec/specs-go"
)

func TestExecCwdFallbacks(t *testing.T) {
	base := &specs.Spec{Process: &specs.Process{Cwd: "/"}}
	cases := []struct {
		name      string
		requested string
		container string
		spec      *specs.Spec
		want      string
	}{
		{"явный из запроса", "/app", "/srv", base, "/app"},
		{"рабочий каталог контейнера", "", "/srv", base, "/srv"},
		{"из OCI-спеки, когда у образа пустой WorkingDir", "", "", base, "/"},
		{"нет спеки — корень", "", "", nil, "/"},
		{"пустой Cwd в спеке — корень", "", "", &specs.Spec{Process: &specs.Process{}}, "/"},
		{"пробелы считаются пустым", "  ", "  ", base, "/"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := execCwd(tc.requested, tc.container, tc.spec); got != tc.want {
				t.Fatalf("execCwd(%q, %q) = %q, ждали %q", tc.requested, tc.container, got, tc.want)
			}
		})
	}
}

func TestBaseCapabilitiesCopied(t *testing.T) {
	src := &specs.LinuxCapabilities{
		Bounding:  []string{"CAP_CHOWN", "CAP_NET_BIND_SERVICE"},
		Effective: []string{"CAP_CHOWN"},
		Permitted: []string{"CAP_CHOWN"},
	}
	got := baseCapabilities(&specs.Spec{Process: &specs.Process{Capabilities: src}})
	if got == nil || len(got.Bounding) != 2 || got.Bounding[0] != "CAP_CHOWN" {
		t.Fatalf("capabilities не скопированы: %+v", got)
	}
	got.Bounding[0] = "CAP_KILL"
	if src.Bounding[0] != "CAP_CHOWN" {
		t.Fatal("capabilities должны копироваться, а не разделять слайс")
	}
	if baseCapabilities(nil) != nil || baseCapabilities(&specs.Spec{Process: &specs.Process{}}) != nil {
		t.Fatal("без capabilities ожидали nil")
	}
}
