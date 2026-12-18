package main

import (
	"os"
	"path/filepath"
	"sort"
	"testing"
	"time"
)

func writeFixture(t *testing.T, path, content string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
}

func TestParseProcStatAndNetDev(t *testing.T) {
	line := "1234 (my (weird) proc) S 1 2 3 4 5 6 7 8 9 10 111 222 0 0 20 0 1 0 100 1024 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0"
	utime, stime, err := parseProcStat(line)
	if err != nil {
		t.Fatalf("parseProcStat: %v", err)
	}
	if utime != 111 || stime != 222 {
		t.Fatalf("utime/stime = %d/%d", utime, stime)
	}
	if _, _, err := parseProcStat("broken"); err == nil {
		t.Fatalf("битый stat должен давать ошибку")
	}

	raw := "Inter-|   Receive                                                |  Transmit\n" +
		" face |bytes packets errs drop fifo frame compressed multicast|bytes packets errs drop fifo colls carrier compressed\n" +
		"    lo: 10 1 0 0 0 0 0 0 10 1 0 0 0 0 0 0\n" +
		"  eth0: 100 2 3 4 0 0 0 0 200 5 6 7 0 0 0 0\n"
	nets := parseNetDev(raw)
	if len(nets) != 1 {
		t.Fatalf("ожидалась только eth0, получено %v", nets)
	}
	eth := nets["eth0"]
	if eth.RxBytes != 100 || eth.RxPackets != 2 || eth.RxErrors != 3 || eth.RxDropped != 4 ||
		eth.TxBytes != 200 || eth.TxPackets != 5 || eth.TxErrors != 6 || eth.TxDropped != 7 {
		t.Fatalf("неверные счётчики eth0: %+v", eth)
	}
}

func TestCollectProcessTreeAndProcSnapshot(t *testing.T) {
	root := t.TempDir()
	writeFixture(t, filepath.Join(root, "100", "stat"),
		"100 (pid100) S 0 0 0 0 0 0 0 0 0 0 10 2 0 0 20 0 1 0 100 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0")
	writeFixture(t, filepath.Join(root, "100", "status"), "Name:\tpid100\nVmRSS:\t 1024 kB\n")
	writeFixture(t, filepath.Join(root, "100", "task", "100", "children"), "101 102\n")
	writeFixture(t, filepath.Join(root, "100", "net", "dev"),
		"Inter-|   Receive |  Transmit\n face |bytes packets errs drop fifo frame compressed multicast|bytes packets errs drop fifo colls carrier compressed\n  eth0: 500 4 0 0 0 0 0 0 600 5 0 0 0 0 0 0\n")
	writeFixture(t, filepath.Join(root, "101", "stat"),
		"101 (pid101) S 100 0 0 0 0 0 0 0 0 0 20 5 0 0 20 0 1 0 100 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0")
	writeFixture(t, filepath.Join(root, "101", "status"), "VmRSS:\t 2048 kB\n")
	writeFixture(t, filepath.Join(root, "101", "task", "101", "children"), "103\n")
	writeFixture(t, filepath.Join(root, "102", "stat"),
		"102 (pid102) R 100 0 0 0 0 0 0 0 0 0 1 1 0 0 20 0 1 0 100 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0")
	writeFixture(t, filepath.Join(root, "102", "status"), "VmRSS:\t 512 kB\n")
	writeFixture(t, filepath.Join(root, "102", "task", "102", "children"), "\n")
	writeFixture(t, filepath.Join(root, "103", "stat"),
		"103 (pid103) S 101 0 0 0 0 0 0 0 0 0 3 4 0 0 20 0 1 0 100 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0")
	writeFixture(t, filepath.Join(root, "103", "status"), "VmRSS:\t 256 kB\n")
	writeFixture(t, filepath.Join(root, "stat"),
		"cpu  100 0 50 1000 0 0 0 0 0 0\ncpu0 50 0 25 500 0 0 0 0 0 0\n")
	writeFixture(t, filepath.Join(root, "meminfo"),
		"MemTotal:        4194304 kB\nMemFree:         1048576 kB\n")

	pids := collectProcessTree(root, 100)
	sort.Ints(pids)
	if len(pids) != 4 || pids[0] != 100 || pids[1] != 101 || pids[2] != 102 || pids[3] != 103 {
		t.Fatalf("неверное дерево процессов: %v", pids)
	}
	snap := snapshotContainerProc(root, 100, 0)
	if snap.memoryRSS != (1024+2048+512+256)*1024 {
		t.Fatalf("VmRSS контейнера: %d", snap.memoryRSS)
	}
	if snap.memoryLimit != 4<<30 {
		t.Fatalf("лимит памяти из meminfo: %d", snap.memoryLimit)
	}
	if snap.cpuTicks != 10+2+20+5+1+1+3+4 {
		t.Fatalf("CPU-тики контейнера: %d", snap.cpuTicks)
	}
	if snap.systemTicks != 1150 {
		t.Fatalf("системные CPU-тики: %d", snap.systemTicks)
	}
	if snap.networks["eth0"].RxBytes != 500 || snap.networks["eth0"].TxBytes != 600 {
		t.Fatalf("сеть контейнера: %+v", snap.networks)
	}
}

func TestBuildStatsPayload(t *testing.T) {
	before := containerProcSnapshot{
		at:          time.Now().Add(-100 * time.Millisecond),
		pid:         10,
		pids:        []int{10, 11},
		memoryRSS:   1000,
		cpuTicks:    100,
		userTicks:   60,
		kernelTicks: 40,
		systemTicks: 1000,
		networks:    map[string]netIfaceStats{"eth0": {RxBytes: 10, TxBytes: 20}},
	}
	after := containerProcSnapshot{
		at:          before.at.Add(100 * time.Millisecond),
		pid:         10,
		pids:        []int{10, 11, 12},
		memoryRSS:   12345,
		cpuTicks:    110,
		userTicks:   65,
		kernelTicks: 45,
		systemTicks: 1400,
		networks:    map[string]netIfaceStats{"eth0": {RxBytes: 100, TxBytes: 200}},
	}
	info := containerStatsInfo{
		id:        "cid",
		name:      "demo",
		state:     "running",
		pid:       10,
		memory:    500 << 20,
		startedAt: time.Now().Add(-5 * time.Second).UTC().Format(time.RFC3339Nano),
		sessionID: 3,
	}
	payload := buildStatsPayload(info, before, after)
	cpu := payload["cpu_percent"].(float64)
	if cpu < 95 || cpu > 105 {
		t.Fatalf("cpu_percent = %v, ожидалось ~100", cpu)
	}
	if payload["memory_usage_bytes"].(int64) != 12345 || payload["memory_limit_bytes"].(int64) != 500<<20 {
		t.Fatalf("память в отчёте: %v/%v", payload["memory_usage_bytes"], payload["memory_limit_bytes"])
	}
	mem := payload["memory_stats"].(map[string]any)
	if mem["usage"].(int64) != 12345 || mem["limit"].(int64) != 500<<20 {
		t.Fatalf("memory_stats: %v", mem)
	}
	if payload["pids_stats"].(map[string]any)["current"].(int) != 3 {
		t.Fatalf("pids_stats: %v", payload["pids_stats"])
	}
	nets := payload["networks"].(map[string]any)["eth0"].(map[string]any)
	if nets["rx_bytes"].(int64) != 100 || nets["tx_bytes"].(int64) != 200 {
		t.Fatalf("networks: %v", nets)
	}
	if payload["uptime_seconds"].(float64) < 4 {
		t.Fatalf("uptime: %v", payload["uptime_seconds"])
	}
	cpuStats := payload["cpu_stats"].(map[string]any)
	if cpuStats["online_cpus"].(int) < 1 {
		t.Fatalf("online_cpus не заполнен")
	}
	pre := payload["precpu_stats"].(map[string]any)
	if pre["cpu_usage"].(map[string]any)["total_usage"].(uint64) == 0 {
		t.Fatalf("precpu_stats не заполнен")
	}

	stopped := buildStatsPayload(containerStatsInfo{id: "cid", name: "demo", state: "exited"}, before, after)
	if stopped["cpu_percent"].(float64) != 0 || stopped["uptime_seconds"].(float64) != 0 {
		t.Fatalf("остановленный контейнер должен иметь нулевые CPU/uptime: %v/%v",
			stopped["cpu_percent"], stopped["uptime_seconds"])
	}
}
