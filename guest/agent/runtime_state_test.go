package main

import "testing"

func TestRestoreStateHonorsAutoStart(t *testing.T) {
	cases := []struct {
		name       string
		desired    string
		restart    string
		autoStart  bool
		wantState  string
		wantStarts bool
	}{
		{"created не запускается никогда", "created", "unless-stopped", false, "created", false},
		{"created не запускается и с автозапуском", "created", "unless-stopped", true, "created", false},
		{"running не запускается без автозапуска", "running", "unless-stopped", false, "exited", false},
		{"stopped не запускается без автозапуска", "stopped", "unless-stopped", false, "exited", false},
		{"stopped не запускается с автозапуском", "stopped", "unless-stopped", true, "exited", false},
		{"running запускается с автозапуском", "running", "unless-stopped", true, "created", true},
		{"пустая метка как running без автозапуска", "", "unless-stopped", false, "exited", false},
		{"пустая метка как running с автозапуском", "", "unless-stopped", true, "created", true},
		{"restart=no не запускается даже с автозапуском", "running", "no", true, "exited", false},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			state, starts := restoreState(tc.desired, tc.restart, tc.autoStart)
			if state != tc.wantState || starts != tc.wantStarts {
				t.Fatalf("restoreState(%q, %q, %v) = (%q, %v), хотим (%q, %v)",
					tc.desired, tc.restart, tc.autoStart, state, starts, tc.wantState, tc.wantStarts)
			}
		})
	}
}
