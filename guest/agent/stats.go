package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"time"
)

const procClockTicks = 100.0

// procRoot можно переопределить в тестах, чтобы читать вымышленный /proc.
var procRoot = "/proc"

type netIfaceStats struct {
	RxBytes   int64 `json:"rx_bytes"`
	RxPackets int64 `json:"rx_packets"`
	RxErrors  int64 `json:"rx_errors"`
	RxDropped int64 `json:"rx_dropped"`
	TxBytes   int64 `json:"tx_bytes"`
	TxPackets int64 `json:"tx_packets"`
	TxErrors  int64 `json:"tx_errors"`
	TxDropped int64 `json:"tx_dropped"`
}

type containerProcSnapshot struct {
	at          time.Time
	pid         int
	pids        []int
	memoryRSS   int64
	memoryLimit int64
	cpuTicks    int64
	userTicks   int64
	kernelTicks int64
	systemTicks uint64
	networks    map[string]netIfaceStats
}

func parseProcStat(raw string) (utime, stime int64, err error) {
	closeParen := strings.LastIndex(raw, ")")
	if closeParen < 0 {
		return 0, 0, fmt.Errorf("нет comm в /proc/stat")
	}
	rest := strings.Fields(raw[closeParen+1:])
	if len(rest) < 13 {
		return 0, 0, fmt.Errorf("мало полей в /proc/stat")
	}
	utime, err = strconv.ParseInt(rest[11], 10, 64)
	if err != nil {
		return 0, 0, err
	}
	stime, err = strconv.ParseInt(rest[12], 10, 64)
	if err != nil {
		return 0, 0, err
	}
	return utime, stime, nil
}

func readProcCPU(procRoot string, pid int) (user, kernel int64, ok bool) {
	raw, err := os.ReadFile(filepath.Join(procRoot, strconv.Itoa(pid), "stat"))
	if err != nil {
		return 0, 0, false
	}
	u, s, err := parseProcStat(string(raw))
	if err != nil {
		return 0, 0, false
	}
	return u, s, true
}

func readProcRSS(procRoot string, pid int) (int64, bool) {
	data, err := os.ReadFile(filepath.Join(procRoot, strconv.Itoa(pid), "status"))
	if err != nil {
		return 0, false
	}
	for _, line := range strings.Split(string(data), "\n") {
		if !strings.HasPrefix(line, "VmRSS:") {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) < 2 {
			return 0, false
		}
		kb, err := strconv.ParseInt(fields[1], 10, 64)
		if err != nil {
			return 0, false
		}
		return kb * 1024, true
	}
	return 0, false
}

func readProcChildren(procRoot string, pid int) []int {
	raw, err := os.ReadFile(filepath.Join(procRoot, strconv.Itoa(pid), "task", strconv.Itoa(pid), "children"))
	if err != nil {
		return nil
	}
	var children []int
	for _, field := range strings.Fields(string(raw)) {
		if child, err := strconv.Atoi(field); err == nil && child > 0 {
			children = append(children, child)
		}
	}
	return children
}

// collectProcessTree возвращает pid контейнера и всех его потомков (BFS по
// /proc/<pid>/task/<pid>/children).
func collectProcessTree(procRoot string, rootPID int) []int {
	if rootPID <= 0 {
		return nil
	}
	seen := map[int]bool{rootPID: true}
	queue := []int{rootPID}
	out := []int{}
	for len(queue) > 0 {
		pid := queue[0]
		queue = queue[1:]
		out = append(out, pid)
		for _, child := range readProcChildren(procRoot, pid) {
			if !seen[child] {
				seen[child] = true
				queue = append(queue, child)
			}
		}
	}
	return out
}

func parseNetDev(raw string) map[string]netIfaceStats {
	out := map[string]netIfaceStats{}
	scanner := bufio.NewScanner(strings.NewReader(raw))
	lineNo := 0
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		lineNo++
		if lineNo <= 2 || line == "" {
			continue
		}
		colon := strings.Index(line, ":")
		if colon <= 0 {
			continue
		}
		name := strings.TrimSpace(line[:colon])
		if name == "lo" {
			continue
		}
		fields := strings.Fields(line[colon+1:])
		if len(fields) < 16 {
			continue
		}
		parse := func(idx int) int64 {
			value, _ := strconv.ParseInt(fields[idx], 10, 64)
			return value
		}
		out[name] = netIfaceStats{
			RxBytes:   parse(0),
			RxPackets: parse(1),
			RxErrors:  parse(2),
			RxDropped: parse(3),
			TxBytes:   parse(8),
			TxPackets: parse(9),
			TxErrors:  parse(10),
			TxDropped: parse(11),
		}
	}
	return out
}

func readProcNetDev(procRoot string, pid int) map[string]netIfaceStats {
	raw, err := os.ReadFile(filepath.Join(procRoot, strconv.Itoa(pid), "net", "dev"))
	if err != nil {
		return map[string]netIfaceStats{}
	}
	return parseNetDev(string(raw))
}

func readSystemCPUTicks(procRoot string) uint64 {
	data, err := os.ReadFile(filepath.Join(procRoot, "stat"))
	if err != nil {
		return 0
	}
	for _, line := range strings.Split(string(data), "\n") {
		if !strings.HasPrefix(line, "cpu ") {
			continue
		}
		var total uint64
		for _, field := range strings.Fields(line)[1:] {
			if value, err := strconv.ParseUint(field, 10, 64); err == nil {
				total += value
			}
		}
		return total
	}
	return 0
}

func readGuestMemTotal(procRoot string) int64 {
	data, err := os.ReadFile(filepath.Join(procRoot, "meminfo"))
	if err != nil {
		return 0
	}
	for _, line := range strings.Split(string(data), "\n") {
		if !strings.HasPrefix(line, "MemTotal:") {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) >= 2 {
			if kb, err := strconv.ParseInt(fields[1], 10, 64); err == nil {
				return kb * 1024
			}
		}
	}
	return 0
}

func snapshotContainerProc(procRoot string, pid int, memoryLimit int64) containerProcSnapshot {
	snap := containerProcSnapshot{
		at:       time.Now(),
		pid:      pid,
		networks: map[string]netIfaceStats{},
	}
	if pid <= 0 {
		return snap
	}
	pids := collectProcessTree(procRoot, pid)
	snap.pids = pids
	for _, p := range pids {
		if u, s, ok := readProcCPU(procRoot, p); ok {
			snap.userTicks += u
			snap.kernelTicks += s
			snap.cpuTicks += u + s
		}
		if rss, ok := readProcRSS(procRoot, p); ok {
			snap.memoryRSS += rss
		}
	}
	snap.systemTicks = readSystemCPUTicks(procRoot)
	snap.networks = readProcNetDev(procRoot, pid)
	if memoryLimit > 0 {
		snap.memoryLimit = memoryLimit
	} else {
		snap.memoryLimit = readGuestMemTotal(procRoot)
	}
	return snap
}

type containerStatsInfo struct {
	id         string
	name       string
	state      string
	pid        int
	memory     int64
	startedAt  string
	finishedAt string
	sessionID  int
}

func ticksToNanos(ticks int64) uint64 {
	if ticks <= 0 {
		return 0
	}
	return uint64(float64(ticks) / procClockTicks * 1e9)
}

func buildStatsPayload(info containerStatsInfo, before, after containerProcSnapshot) map[string]any {
	now := time.Now().UTC().Format(time.RFC3339Nano)
	cpuDelta := after.cpuTicks - before.cpuTicks
	if cpuDelta < 0 {
		cpuDelta = 0
	}
	elapsed := after.at.Sub(before.at).Seconds()
	if elapsed <= 0 {
		elapsed = 0.000001
	}
	cpuPercent := (float64(cpuDelta) / procClockTicks) / elapsed * 100
	if info.state != "running" || info.pid <= 0 {
		cpuPercent = 0
	}
	uptime := 0.0
	if info.state == "running" {
		if started := parseLogTime(info.startedAt); !started.IsZero() {
			if seconds := time.Since(started).Seconds(); seconds > 0 {
				uptime = seconds
			}
		}
	}
	onlineCPUs := runtime.NumCPU()
	if onlineCPUs < 1 {
		onlineCPUs = 1
	}
	networks := map[string]any{}
	for name, stat := range after.networks {
		networks[name] = map[string]any{
			"rx_bytes":   stat.RxBytes,
			"rx_packets": stat.RxPackets,
			"rx_errors":  stat.RxErrors,
			"rx_dropped": stat.RxDropped,
			"tx_bytes":   stat.TxBytes,
			"tx_packets": stat.TxPackets,
			"tx_errors":  stat.TxErrors,
			"tx_dropped": stat.TxDropped,
			"interface":  name,
		}
	}
	memoryLimit := info.memory
	if memoryLimit <= 0 {
		memoryLimit = after.memoryLimit
	}
	otherCPU := map[string]any{
		"cpu_usage": map[string]any{
			"total_usage":         ticksToNanos(after.cpuTicks),
			"usage_in_usermode":   ticksToNanos(after.userTicks),
			"usage_in_kernelmode": ticksToNanos(after.kernelTicks),
		},
		"system_cpu_usage": ticksToNanos(int64(after.systemTicks)),
		"online_cpus":      onlineCPUs,
		"throttling_data":  map[string]any{"periods": 0, "throttled_periods": 0, "throttled_time": 0},
	}
	preCPU := map[string]any{
		"cpu_usage": map[string]any{
			"total_usage":         ticksToNanos(before.cpuTicks),
			"usage_in_usermode":   ticksToNanos(before.userTicks),
			"usage_in_kernelmode": ticksToNanos(before.kernelTicks),
		},
		"system_cpu_usage": ticksToNanos(int64(before.systemTicks)),
		"online_cpus":      onlineCPUs,
		"throttling_data":  map[string]any{"periods": 0, "throttled_periods": 0, "throttled_time": 0},
	}
	return map[string]any{
		"read":          now,
		"preread":       before.at.UTC().Format(time.RFC3339Nano),
		"pids_stats":    map[string]any{"current": len(after.pids)},
		"blkio_stats":   map[string]any{},
		"num_procs":     len(after.pids),
		"storage_stats": map[string]any{},
		"cpu_stats":     otherCPU,
		"precpu_stats":  preCPU,
		"memory_stats": map[string]any{
			"usage": after.memoryRSS,
			"max":   memoryLimit,
			"limit": memoryLimit,
			"stats": map[string]any{"rss": after.memoryRSS, "cache": 0},
		},
		"name":     "/" + info.name,
		"id":       info.id,
		"networks": networks,
		// Расширения Stead для карточки контейнера: готовые значения, чтобы
		// UI не пересчитывал их из сырых счётчиков Docker.
		"uptime_seconds":     uptime,
		"cpu_percent":        cpuPercent,
		"memory_usage_bytes": after.memoryRSS,
		"memory_limit_bytes": memoryLimit,
		"state":              info.state,
		"started_at":         info.startedAt,
		"finished_at":        info.finishedAt,
		"session_id":         info.sessionID,
	}
}

func statsInfoFor(mc *managedContainer) containerStatsInfo {
	if mc == nil {
		return containerStatsInfo{}
	}
	info := containerStatsInfo{
		id:         mc.ID,
		name:       mc.Name,
		state:      mc.State,
		memory:     mc.Memory,
		startedAt:  mc.StartedAt,
		finishedAt: mc.FinishedAt,
		sessionID:  mc.SessionID,
	}
	if mc.State == "running" && mc.Task != nil {
		info.pid = int(mc.Task.Pid())
	}
	return info
}

func (a *Agent) sampleStats(mc *managedContainer) map[string]any {
	a.mu.Lock()
	info := statsInfoFor(mc)
	a.mu.Unlock()
	before := snapshotContainerProc(procRoot, info.pid, info.memory)
	after := before
	if info.pid > 0 && info.state == "running" {
		time.Sleep(100 * time.Millisecond)
		a.mu.Lock()
		info = statsInfoFor(mc)
		a.mu.Unlock()
		after = snapshotContainerProc(procRoot, info.pid, info.memory)
	}
	return buildStatsPayload(info, before, after)
}

func (a *Agent) handleContainerStats(w http.ResponseWriter, r *http.Request, id string) {
	if r.Method != http.MethodGet {
		dockerError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	mc, err := a.resolveContainer(id)
	if err != nil {
		dockerError(w, dockerStatusForError(err), err.Error())
		return
	}
	stream := false
	switch strings.ToLower(strings.TrimSpace(r.URL.Query().Get("stream"))) {
	case "1", "true", "yes":
		stream = true
	}
	if !stream {
		writeJSON(w, http.StatusOK, a.sampleStats(mc))
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusOK)
	flusher, _ := w.(http.Flusher)
	encoder := json.NewEncoder(w)
	for {
		payload := a.sampleStats(mc)
		if err := encoder.Encode(payload); err != nil {
			return
		}
		if flusher != nil {
			flusher.Flush()
		}
		a.mu.Lock()
		state := mc.State
		a.mu.Unlock()
		if state != "running" && state != "restarting" {
			return
		}
		select {
		case <-r.Context().Done():
			return
		case <-time.After(time.Second):
		}
	}
}
