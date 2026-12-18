package main

import "testing"

func TestPlanSwapSizeMB(t *testing.T) {
	cases := []struct {
		name      string
		requested int
		free      uint64
		want      int
	}{
		{"обычно 4096", 4096, 30 << 30, 4096},
		{"не больше места", 4096, 2048 << 20, 1536},
		{"мало места — выключен", 4096, 400 << 20, 0},
		{"выключен в конфиге", 0, 30 << 30, 0},
		{"потолок 8192", 16384, 100 << 30, 8192},
		{"кратно 128", 1000, 30 << 30, 896},
	}
	for _, tc := range cases {
		if got := planSwapSizeMB(tc.requested, tc.free); got != tc.want {
			t.Errorf("%s: planSwapSizeMB(%d, %d) = %d, want %d", tc.name, tc.requested, tc.free, got, tc.want)
		}
	}
}
