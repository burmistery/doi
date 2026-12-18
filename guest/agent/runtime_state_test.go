package main

import (
	"testing"
	"time"
)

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
		{"явный автозапуск не зависит от политики перезапуска", "running", "no", true, "created", true},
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

func TestShouldRestartAfterExit(t *testing.T) {
	cases := []struct {
		name       string
		policy     string
		exitCode   int
		count      int
		maxRetries int
		desired    string
		stopping   bool
		want       bool
	}{
		{"no не перезапускает", "no", 1, 0, 0, "running", false, false},
		{"on-failure при коде 0 не перезапускает", "on-failure", 0, 0, 3, "running", false, false},
		{"on-failure при коде 1 перезапускает", "on-failure", 1, 0, 2, "running", false, true},
		{"on-failure лимит 2: попытка 2 разрешена", "on-failure", 1, 1, 2, "running", false, true},
		{"on-failure лимит 2: попытка 3 запрещена", "on-failure", 1, 2, 2, "running", false, false},
		{"on-failure лимит 0 — без ограничения", "on-failure", 137, 50, 0, "running", false, true},
		{"always при коде 0 перезапускает", "always", 0, 0, 0, "running", false, true},
		{"unless-stopped при коде 1 перезапускает", "unless-stopped", 1, 0, 0, "running", false, true},
		{"always при явной остановке не перезапускает", "always", 0, 0, 0, "running", true, false},
		{"unless-stopped при desired=stopped не перезапускает", "unless-stopped", 1, 0, 0, "stopped", false, false},
		{"on-failure при stopping не перезапускает", "on-failure", 1, 0, 5, "running", true, false},
		{"неизвестная политика не перезапускает", "bogus", 1, 0, 0, "running", false, false},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := shouldRestartAfterExit(tc.policy, tc.exitCode, tc.count, tc.maxRetries, tc.desired, tc.stopping)
			if got != tc.want {
				t.Fatalf("shouldRestartAfterExit(%q, %d, %d, %d, %q, %v) = %v, хотим %v",
					tc.policy, tc.exitCode, tc.count, tc.maxRetries, tc.desired, tc.stopping, got, tc.want)
			}
		})
	}
}

func TestRestartBackoffGrowsAndCaps(t *testing.T) {
	saved := restartBackoffBase
	restartBackoffBase = 100 * time.Millisecond
	defer func() { restartBackoffBase = saved }()
	if got := restartBackoff(1); got != 100*time.Millisecond {
		t.Fatalf("попытка 1: %v", got)
	}
	if got := restartBackoff(3); got != 400*time.Millisecond {
		t.Fatalf("попытка 3: %v", got)
	}
	if got := restartBackoff(20); got != restartBackoffCap {
		t.Fatalf("попытка 20 должна упереться в потолок %v, получили %v", restartBackoffCap, got)
	}
	if got := restartBackoff(0); got != 100*time.Millisecond {
		t.Fatalf("попытка 0: %v", got)
	}
}
