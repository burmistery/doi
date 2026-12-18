package main

import (
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	containerd "github.com/containerd/containerd/v2/client"
	"github.com/containerd/containerd/v2/pkg/cio"
	"github.com/containerd/errdefs"
)

const (
	steadContainerDir = configGuestContainerDir
	netnsDir          = "/run/netns"
)

func runCmd(name string, args ...string) (string, error) {
	cmd := exec.Command(name, args...)
	out, err := cmd.CombinedOutput()
	text := strings.TrimSpace(string(out))
	if err != nil {
		return text, fmt.Errorf("%s %s: %w: %s", name, strings.Join(args, " "), err, text)
	}
	return text, nil
}

func iptablesBin() string {
	if path, err := exec.LookPath("iptables"); err == nil {
		return path
	}
	return "/usr/sbin/iptables"
}

// ---------- сеть контейнеров ----------

func (a *Agent) initNetwork() {
	a.netMu.Lock()
	defer a.netMu.Unlock()
	a.netMode = "host"
	if err := a.setupBridgeLocked(); err != nil {
		log.Printf("bridge-сеть недоступна (%v) — контейнеры будут в сети гостя", err)
		say("сеть контейнеров: bridge недоступен (%v), режим host", err)
		return
	}
	a.netMode = "bridge"
	a.bridgeUp = true
	say("сеть контейнеров: bridge %s %s, NAT через eth0", bridgeName, bridgeSubnet)
}

func (a *Agent) setupBridgeLocked() error {
	if err := os.MkdirAll(netnsDir, 0o755); err != nil {
		return fmt.Errorf("netns каталог: %w", err)
	}
	if _, err := runCmd("/sbin/ip", "link", "show", bridgeName); err != nil {
		if _, err := runCmd("/sbin/ip", "link", "add", bridgeName, "type", "bridge"); err != nil {
			return err
		}
	}
	if _, err := runCmd("/sbin/ip", "addr", "replace", bridgeGateway+"/"+bridgePrefixLen(), "dev", bridgeName); err != nil {
		return err
	}
	if _, err := runCmd("/sbin/ip", "link", "set", bridgeName, "up"); err != nil {
		return err
	}
	if err := os.WriteFile("/proc/sys/net/ipv4/ip_forward", []byte("1\n"), 0o644); err != nil {
		return fmt.Errorf("ip_forward: %w", err)
	}
	bin := iptablesBin()
	ensureRule := func(table string, args ...string) error {
		base := []string{}
		if table != "" {
			base = append(base, "-t", table)
		}
		checkArgs := append(append([]string{}, base...), "-C")
		checkArgs = append(checkArgs, args...)
		if _, err := runCmd(bin, checkArgs...); err == nil {
			return nil
		}
		addArgs := append(append([]string{}, base...), "-A")
		addArgs = append(addArgs, args...)
		_, err := runCmd(bin, addArgs...)
		return err
	}
	if err := ensureRule("nat", "POSTROUTING", "-s", bridgeSubnet, "!", "-o", bridgeName, "-j", "MASQUERADE"); err != nil {
		return fmt.Errorf("NAT: %w", err)
	}
	if err := ensureRule("", "FORWARD", "-i", bridgeName, "-j", "ACCEPT"); err != nil {
		return fmt.Errorf("FORWARD in: %w", err)
	}
	if err := ensureRule("", "FORWARD", "-o", bridgeName, "-j", "ACCEPT"); err != nil {
		return fmt.Errorf("FORWARD out: %w", err)
	}
	return nil
}

func (a *Agent) ensureContainerNetworkLocked(mc *managedContainer) error {
	if mc.NetMode != "bridge" {
		mc.IP = "127.0.0.1"
		a.writeContainerFiles(mc.ID, mc.Name, mc.NetMode, mc.IP, mc.ExtraHosts)
		return nil
	}
	if !a.bridgeUp {
		if err := a.setupBridgeLocked(); err != nil {
			return fmt.Errorf("bridge %s недоступен: %w", bridgeName, err)
		}
		a.bridgeUp = true
	}
	ip, ok := a.usedIPs[mc.ID]
	if !ok {
		ip = a.allocateIPLocked(mc.ID)
		a.usedIPs[mc.ID] = ip
	}
	mc.IP = ip
	a.writeContainerFiles(mc.ID, mc.Name, mc.NetMode, ip, mc.ExtraHosts)

	if mc.NetNS == "" {
		mc.NetNS = "st-" + mc.ID[:8]
	}
	if mc.Veth == "" {
		mc.Veth = "tv" + mc.ID[:8]
	}
	vethPeer := "tc" + mc.ID[:8]

	// Остатки прошлого запуска контейнера в этом же госте.
	_, _ = runCmd("/sbin/ip", "netns", "del", mc.NetNS)
	_, _ = runCmd("/sbin/ip", "link", "del", mc.Veth)

	steps := [][]string{
		{"/sbin/ip", "netns", "add", mc.NetNS},
		{"/sbin/ip", "-n", mc.NetNS, "link", "set", "lo", "up"},
		{"/sbin/ip", "link", "add", mc.Veth, "type", "veth", "peer", "name", vethPeer},
		{"/sbin/ip", "link", "set", vethPeer, "netns", mc.NetNS},
		{"/sbin/ip", "link", "set", mc.Veth, "master", bridgeName},
		{"/sbin/ip", "link", "set", mc.Veth, "up"},
		{"/sbin/ip", "-n", mc.NetNS, "link", "set", vethPeer, "name", "eth0"},
		{"/sbin/ip", "-n", mc.NetNS, "addr", "add", ip + "/16", "dev", "eth0"},
		{"/sbin/ip", "-n", mc.NetNS, "link", "set", "eth0", "up"},
		{"/sbin/ip", "-n", mc.NetNS, "route", "add", "default", "via", bridgeGateway},
	}
	for _, step := range steps {
		if _, err := runCmd(step[0], step[1:]...); err != nil {
			_, _ = runCmd("/sbin/ip", "link", "del", mc.Veth)
			_, _ = runCmd("/sbin/ip", "netns", "del", mc.NetNS)
			return fmt.Errorf("сеть контейнера %s: %w", mc.Name, err)
		}
	}
	return nil
}

func (a *Agent) allocateIPLocked(id string) string {
	used := map[string]bool{}
	for _, ip := range a.usedIPs {
		used[ip] = true
	}
	_, network, err := net.ParseCIDR(bridgeSubnet)
	if err != nil || network.IP.To4() == nil {
		return ""
	}
	base := binary.BigEndian.Uint32(network.IP.To4())
	ones, bits := network.Mask.Size()
	size := uint32(1) << uint(bits-ones)
	if size < 4 {
		return ""
	}
	for host := uint32(2); host < size-1; host++ {
		ip := make(net.IP, 4)
		binary.BigEndian.PutUint32(ip, base+host)
		if ip.String() == bridgeGateway {
			continue
		}
		if !used[ip.String()] {
			return ip.String()
		}
	}
	return ""
}

func (a *Agent) cleanupNetwork(mc *managedContainer) {
	a.netMu.Lock()
	defer a.netMu.Unlock()
	delete(a.usedIPs, mc.ID)
	if mc.NetMode != "bridge" {
		return
	}
	if mc.Veth != "" {
		_, _ = runCmd("/sbin/ip", "link", "del", mc.Veth)
	}
	if mc.NetNS != "" {
		_, _ = runCmd("/sbin/ip", "netns", "del", mc.NetNS)
	}
	mc.IP = ""
}

// ---------- проброс портов ----------

func (a *Agent) startProxies(mc *managedContainer) error {
	a.closeProxies(mc.ID)
	var opened []net.Listener
	fail := func(err error) error {
		for _, l := range opened {
			l.Close()
		}
		return err
	}
	for _, port := range mc.Ports {
		if port.PublicPort == nil {
			continue
		}
		hostPort := *port.PublicPort
		privatePort := port.PrivatePort
		if hostPort < 1 || hostPort > 65535 || privatePort < 1 || privatePort > 65535 {
			continue
		}
		if mc.NetMode == "host" && hostPort == privatePort {
			// В сети гостя контейнер сам слушает этот порт; отдельный прокси не нужен.
			continue
		}
		targetHost := "127.0.0.1"
		if mc.NetMode == "bridge" && mc.IP != "" && mc.IP != "127.0.0.1" {
			targetHost = mc.IP
		}
		target := net.JoinHostPort(targetHost, strconv.Itoa(privatePort))
		listener, err := net.Listen("tcp4", fmt.Sprintf("0.0.0.0:%d", hostPort))
		if err != nil {
			return fail(fmt.Errorf("порт %d: %w", hostPort, err))
		}
		opened = append(opened, listener)
		go proxyServe(listener, target)
	}
	a.proxyLocks.Lock()
	a.proxies[mc.ID] = opened
	a.proxyLocks.Unlock()
	return nil
}

func (a *Agent) closeProxies(id string) {
	a.proxyLocks.Lock()
	listeners := a.proxies[id]
	delete(a.proxies, id)
	a.proxyLocks.Unlock()
	for _, listener := range listeners {
		_ = listener.Close()
	}
}

func proxyServe(listener net.Listener, target string) {
	for {
		conn, err := listener.Accept()
		if err != nil {
			return
		}
		go func(client net.Conn) {
			defer client.Close()
			upstream, err := net.DialTimeout("tcp", target, 5*time.Second)
			if err != nil {
				return
			}
			defer upstream.Close()
			done := make(chan struct{}, 2)
			go func() {
				_, _ = io.Copy(upstream, client)
				if tcp, ok := upstream.(*net.TCPConn); ok {
					_ = tcp.CloseWrite()
				}
				done <- struct{}{}
			}()
			go func() {
				_, _ = io.Copy(client, upstream)
				if tcp, ok := client.(*net.TCPConn); ok {
					_ = tcp.CloseWrite()
				}
				done <- struct{}{}
			}()
			<-done
			<-done
		}(conn)
	}
}

// ---------- контейнеры ----------

// restoreState решает, что делать с контейнером при старте гостя: вернуть
// состояние created/exited и не запускать или поставить в очередь автозапуска.
// Автостарт — параметр каждого контейнера (`AutoStart`): если он включён,
// контейнер поднимается вместе с движком, кроме явно остановленного
// пользователем или ни разу не запускавшегося (`created`).
func restoreState(desired, restartPolicy string, autoStart bool) (state string, shouldStart bool) {
	if desired == "" {
		desired = "running"
	}
	switch {
	case desired == "created":
		return "created", false
	case desired == "stopped":
		return "exited", false
	case !autoStart:
		return "exited", false
	default:
		return "created", true
	}
}

func (a *Agent) markContainersLoaded() {
	a.readyOnce.Do(func() {
		if a.containersReady != nil {
			close(a.containersReady)
		}
	})
}

func (a *Agent) restoreContainers() {
	defer a.markContainersLoaded()
	list, err := a.client.Containers(a.ctx)
	if err != nil {
		say("ошибка: список контейнеров containerd: %v", err)
		return
	}
	type pending struct {
		mc      *managedContainer
		desired string
		restart string
		created int64
	}
	var items []pending
	loaded := 0
	for _, c := range list {
		info, ierr := c.Info(a.ctx)
		if ierr != nil {
			log.Printf("контейнер %s: %v", c.ID(), ierr)
			continue
		}
		if info.Labels["stead.managed"] != "1" {
			continue
		}
		created, _ := strconv.ParseInt(info.Labels["stead.created"], 10, 64)
		mc := &managedContainer{
			ID:            c.ID(),
			State:         "created",
			Created:       created,
			Desired:       info.Labels["stead.desired"],
			NetNS:         info.Labels["stead.netns"],
			NetMode:       info.Labels["stead.netmode"],
			StartedAt:     info.Labels["stead.started_at"],
			FinishedAt:    info.Labels["stead.finished_at"],
			AutoStart:     info.Labels["stead.auto_start"] == "1",
			RestartPolicy: info.Labels["stead.restart"],
			Name:          info.Labels["stead.name"],
			ImageRef:      info.Labels["stead.image"],
			Ports:         trimPortsJSON(info.Labels["stead.ports"]),
			Labels:        map[string]string{},
			RestartMaxRetries: func() int {
				n, _ := strconv.Atoi(info.Labels["stead.restart_max"])
				return n
			}(),
			RestartCount: func() int {
				n, _ := strconv.Atoi(info.Labels["stead.restart_count"])
				return n
			}(),
		}
		if cfg, ok := parseContainerConfig(info.Labels); ok {
			mc.applyConfig(cfg)
			if cfg.AutoStart {
				mc.AutoStart = true
			}
			if mc.RestartPolicy == "" {
				mc.RestartPolicy = "no"
			}
		}
		if mc.Name == "" {
			mc.Name = c.ID()[:12]
		}
		if mc.ImageRef == "" {
			mc.ImageRef = info.Labels["stead.image"]
		}
		if len(mc.Ports) == 0 {
			mc.Ports = trimPortsJSON(info.Labels["stead.ports"])
		}
		if mc.NetMode == "" {
			mc.NetMode = "bridge"
		}
		if mc.NetNS == "" {
			mc.NetNS = "st-" + mc.ID[:8]
		}
		if mc.RestartPolicy == "" {
			mc.RestartPolicy = "no"
		}
		if mc.Desired == "" {
			mc.Desired = "running"
		}
		if mc.LogConfig.Type == "" {
			mc.LogConfig = LogConfigSpec{Type: "json-file"}
		}
		if mc.Hostname == "" {
			mc.Hostname = shortHostname(mc.Name)
		}
		if code, err := strconv.Atoi(info.Labels["stead.exit_code"]); err == nil {
			mc.ExitCode = code
		}
		a.mu.Lock()
		a.containers[mc.ID] = mc
		a.mu.Unlock()
		loaded++
		state, shouldStart := restoreState(mc.Desired, mc.RestartPolicy, mc.AutoStart)
		mc.State = state
		if !shouldStart {
			continue
		}
		items = append(items, pending{mc: mc, desired: mc.Desired, restart: mc.RestartPolicy, created: created})
	}
	// Метаданные всех контейнеров загружены — список Docker API теперь честный.
	// Автозапуск ниже может идти десятки секунд и список не блокирует.
	a.markContainersLoaded()
	sort.Slice(items, func(i, j int) bool { return items[i].created < items[j].created })
	if len(items) == 0 {
		say("автозапуск контейнеров: загружено %d, запускать нечего", loaded)
		return
	}
	workers := configRestoreWorkers
	if workers < 1 {
		workers = 1
	}
	if workers > len(items) {
		workers = len(items)
	}
	say("автозапуск контейнеров: %d, параллельно %d", len(items), workers)
	jobs := make(chan pending)
	var wg sync.WaitGroup
	var statsMu sync.Mutex
	started := 0
	failed := 0
	for index := 0; index < workers; index++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for item := range jobs {
				a.resetRestartCount(item.mc)
				already, err := a.startContainer(item.mc)
				if err != nil {
					log.Printf("автозапуск %s: %v", item.mc.Name, err)
					a.mu.Lock()
					item.mc.State = "exited"
					a.mu.Unlock()
					say("контейнер %s не запустился: %v", item.mc.Name, err)
					statsMu.Lock()
					failed++
					statsMu.Unlock()
					continue
				}
				if !already {
					say("контейнер %s запущен автоматически", item.mc.Name)
					statsMu.Lock()
					started++
					statsMu.Unlock()
				}
			}
		}()
	}
	for _, item := range items {
		jobs <- item
	}
	close(jobs)
	wg.Wait()
	say("автозапуск контейнеров завершён: запущено %d, ошибок %d", started, failed)
}

func (a *Agent) startContainer(mc *managedContainer) (bool, error) {
	a.mu.Lock()
	if mc.State == "running" && mc.Task != nil {
		a.mu.Unlock()
		return true, nil
	}
	mc.Stopping = false
	mc.Restarting = false
	a.mu.Unlock()
	if err := a.checkStartPortConflict(mc); err != nil {
		return false, err
	}
	if err := ensureMountDirs(mc.Mounts); err != nil {
		return false, err
	}

	container, err := a.client.LoadContainer(a.ctx, mc.ID)
	if err != nil {
		return false, fmt.Errorf("containerd: %w", err)
	}
	if oldTask, terr := container.Task(a.ctx, nil); terr == nil {
		_, _ = oldTask.Delete(a.ctx, containerd.WithProcessKill)
	}

	a.netMu.Lock()
	err = a.ensureContainerNetworkLocked(mc)
	netMode := mc.NetMode
	ip := mc.IP
	a.netMu.Unlock()
	if err != nil {
		return false, err
	}
	a.writeContainerFiles(mc.ID, mc.Name, netMode, ip, mc.ExtraHosts)

	dir := filepath.Join(steadContainerDir, mc.ID)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return false, err
	}
	logWriter, err := newSessionLogWriter(stateDir, mc.ID, loadLogSettingsFile(stateDir))
	if err != nil {
		return false, fmt.Errorf("лог контейнера: %w", err)
	}
	sessionID := logWriter.sessionID
	removeFailedSession := func() {
		_ = logWriter.Close()
		sdir := sessionsDir(stateDir, mc.ID)
		for _, path := range append(sessionLogFiles(sdir, sessionID), sessionJSONPath(sdir, sessionID)) {
			_ = os.Remove(path)
		}
	}
	var taskIO cio.IO
	creator := func(cid string) (cio.IO, error) {
		ioCreate := cio.NewCreator(cio.WithStreams(nil, logWriter, logWriter), cio.WithFIFODir("/run/containerd/fifo"))
		var ioErr error
		taskIO, ioErr = ioCreate(cid)
		return taskIO, ioErr
	}
	task, err := container.NewTask(a.ctx, creator)
	if err != nil {
		removeFailedSession()
		return false, fmt.Errorf("создание задачи: %w", err)
	}
	statusC, err := task.Wait(a.ctx)
	if err != nil {
		_, _ = task.Delete(a.ctx, containerd.WithProcessKill)
		removeFailedSession()
		return false, fmt.Errorf("ожидание задачи: %w", err)
	}
	a.mu.Lock()
	mc.Task = task
	mc.IO = taskIO
	mc.Log = logWriter
	mc.SessionID = sessionID
	mc.State = "created"
	mc.ExitCode = 0
	mc.Restarting = false
	mc.Stopping = false
	a.mu.Unlock()
	if err := task.Start(a.ctx); err != nil {
		a.mu.Lock()
		mc.Task = nil
		mc.IO = nil
		mc.Log = nil
		mc.SessionID = 0
		mc.State = "exited"
		a.mu.Unlock()
		_, _ = task.Delete(a.ctx, containerd.WithProcessKill)
		removeFailedSession()
		return false, fmt.Errorf("запуск задачи: %w", err)
	}
	a.mu.Lock()
	mc.State = "running"
	mc.Desired = "running"
	mc.StartedAt = nowRFC3339Nano()
	mc.FinishedAt = ""
	startedAt := mc.StartedAt
	a.mu.Unlock()
	if err := writeSessionStart(stateDir, mc.ID, sessionID, startedAt); err != nil {
		log.Printf("сеанс %d %s: %v", sessionID, mc.Name, err)
	}
	if err := a.startProxies(mc); err != nil {
		// Задачу убиваем; waitTask/finishTask закроет писатель и зафиксирует
		// код выхода и конец сеанса.
		_ = task.Kill(a.ctx, syscall.SIGKILL)
		return false, err
	}
	_, _ = container.SetLabels(a.ctx, map[string]string{
		"stead.desired":     "running",
		"stead.started_at":  startedAt,
		"stead.finished_at": "",
	})
	mc.Desired = "running"
	a.recordEvent("container", "start", mc.ID,
		map[string]string{"name": mc.Name, "image": mc.ImageRef, "session": strconv.Itoa(sessionID)},
		fmt.Sprintf("запущен контейнер %s (сеанс %d)", mc.Name, sessionID))

	go a.waitTask(mc, task, statusC)
	return false, nil
}

func (a *Agent) waitTask(mc *managedContainer, task containerd.Task, statusC <-chan containerd.ExitStatus) {
	status := <-statusC
	code := 0
	if exitCode, _, err := status.Result(); err == nil {
		code = int(exitCode)
	}
	a.deleteTask(task)
	a.finishTask(mc, task, &code)
}

// deleteTask убирает задачу containerd. Вызывается и из waitTask, и из
// stopContainer/removeContainer (идемпотентно): иначе container.Delete видит
// ещё живую задачу и падает «cannot delete running task».
func (a *Agent) deleteTask(task containerd.Task) {
	if task == nil {
		return
	}
	for attempt := 0; attempt < 20; attempt++ {
		_, err := task.Delete(context.Background(), containerd.WithProcessKill)
		if err == nil || errdefs.IsNotFound(err) {
			return
		}
		_ = task.Kill(context.Background(), syscall.SIGKILL)
		time.Sleep(200 * time.Millisecond)
	}
	log.Printf("не удалось удалить задачу: %v", task.ID())
}

// ---------- безопасная остановка и удаление ----------

func (a *Agent) finishTask(mc *managedContainer, task containerd.Task, code *int) {
	a.mu.Lock()
	if mc.Task != task {
		a.mu.Unlock()
		return
	}
	mc.Task = nil
	finishedAt := nowRFC3339Nano()
	mc.FinishedAt = finishedAt
	if code != nil {
		mc.ExitCode = *code
	}
	exitCode := mc.ExitCode
	restartCount := mc.RestartCount
	restart := shouldRestartAfterExit(mc.RestartPolicy, exitCode, restartCount, mc.RestartMaxRetries, mc.Desired, mc.Stopping)
	if restart {
		mc.RestartCount = restartCount + 1
		mc.Restarting = true
		mc.State = "restarting"
	} else {
		mc.Restarting = false
		mc.State = "exited"
	}
	newCount := mc.RestartCount
	sessionID := mc.SessionID
	logFile := mc.Log
	mc.Log = nil
	taskIO := mc.IO
	mc.IO = nil
	a.mu.Unlock()

	if taskIO != nil {
		taskIO.Cancel()
		_ = taskIO.Close()
	}
	if logFile != nil {
		_ = logFile.Close()
	}
	if sessionID > 0 {
		if err := finishLogSessionAt(stateDir, mc.ID, sessionID, finishedAt, exitCode); err != nil {
			log.Printf("сеанс %d %s: %v", sessionID, mc.Name, err)
		}
	}
	a.closeProxies(mc.ID)
	a.updateContainerLabel(mc, "stead.finished_at", finishedAt)
	a.updateContainerLabel(mc, "stead.exit_code", strconv.Itoa(exitCode))
	a.updateContainerLabel(mc, "stead.restart_count", strconv.Itoa(newCount))
	attrs := map[string]string{
		"name":     mc.Name,
		"image":    mc.ImageRef,
		"exitCode": strconv.Itoa(exitCode),
	}
	if sessionID > 0 {
		attrs["session"] = strconv.Itoa(sessionID)
	}
	if restart {
		attrs["restarting"] = "1"
	}
	a.recordEvent("container", "die", mc.ID, attrs,
		fmt.Sprintf("контейнер %s завершился с кодом %d%s", mc.Name, exitCode, map[bool]string{true: " — перезапуск", false: ""}[restart]))
	go a.pruneLogsNow()
	if restart {
		say("контейнер %s завершился с кодом %d — перезапуск %d/%s (%s)", mc.Name, exitCode, newCount, restartLimitText(mc.RestartPolicy, mc.RestartMaxRetries), mc.RestartPolicy)
		a.scheduleRestart(mc, newCount)
	}
}

func restartLimitText(policy string, maxRetries int) string {
	if policy != "on-failure" {
		return "∞"
	}
	if maxRetries == 0 {
		return "∞"
	}
	return strconv.Itoa(maxRetries)
}

// shouldRestartAfterExit решает, перезапускать ли контейнер после выхода
// процесса. Явная остановка (Stopping или Desired=stopped) перезапуск
// отменяет; on-failure реагирует только на ненулевой код и считает попытки
// до MaximumRetryCount (0 — без ограничения); always/unless-stopped
// перезапускают при любом коде, пока контейнер не остановлен пользователем.
func shouldRestartAfterExit(policy string, exitCode, restartCount, maxRetries int, desired string, stopping bool) bool {
	if stopping || desired == "stopped" {
		return false
	}
	switch policy {
	case "always", "unless-stopped":
		return true
	case "on-failure":
		if exitCode == 0 {
			return false
		}
		if maxRetries > 0 && restartCount >= maxRetries {
			return false
		}
		return true
	default:
		return false
	}
}

var restartBackoffBase = 500 * time.Millisecond

const restartBackoffCap = 30 * time.Second

func restartBackoff(attempt int) time.Duration {
	if attempt < 1 {
		attempt = 1
	}
	delay := restartBackoffBase
	for i := 1; i < attempt; i++ {
		delay *= 2
		if delay >= restartBackoffCap {
			return restartBackoffCap
		}
	}
	if delay > restartBackoffCap {
		return restartBackoffCap
	}
	return delay
}

func (a *Agent) updateContainerLabel(mc *managedContainer, key, value string) {
	container, err := a.client.LoadContainer(a.ctx, mc.ID)
	if err != nil {
		return
	}
	if _, err := container.SetLabels(a.ctx, map[string]string{key: value}); err != nil {
		log.Printf("метка %s %s: %v", key, mc.Name, err)
	}
}

func (a *Agent) resetRestartCount(mc *managedContainer) {
	a.mu.Lock()
	mc.RestartCount = 0
	a.mu.Unlock()
	a.updateContainerLabel(mc, "stead.restart_count", "0")
}

func (a *Agent) cancelRestart(mc *managedContainer) {
	a.mu.Lock()
	mc.Stopping = true
	mc.Restarting = false
	if mc.State == "restarting" {
		mc.State = "exited"
	}
	a.mu.Unlock()
}

func (a *Agent) scheduleRestart(mc *managedContainer, attempt int) {
	delay := restartBackoff(attempt)
	go func() {
		time.Sleep(delay)
		a.mu.Lock()
		if a.containers[mc.ID] != mc || !mc.Restarting || mc.Stopping || mc.Desired == "stopped" || mc.State == "running" {
			if mc.State == "restarting" {
				mc.State = "exited"
			}
			mc.Restarting = false
			a.mu.Unlock()
			return
		}
		mc.Stopping = false
		a.mu.Unlock()
		if _, err := a.startContainer(mc); err != nil {
			log.Printf("перезапуск %s: %v", mc.Name, err)
			a.mu.Lock()
			if a.containers[mc.ID] != mc || mc.Stopping || mc.Desired == "stopped" {
				mc.Restarting = false
				if mc.State == "restarting" {
					mc.State = "exited"
				}
				a.mu.Unlock()
				return
			}
			policy := mc.RestartPolicy
			count := mc.RestartCount
			maxRetries := mc.RestartMaxRetries
			retry := policy == "always" || policy == "unless-stopped" ||
				(policy == "on-failure" && (maxRetries == 0 || count < maxRetries))
			if retry {
				mc.RestartCount = count + 1
				mc.Restarting = true
				mc.State = "restarting"
				nextCount := mc.RestartCount
				a.mu.Unlock()
				a.updateContainerLabel(mc, "stead.restart_count", strconv.Itoa(nextCount))
				a.scheduleRestart(mc, nextCount)
				return
			}
			mc.Restarting = false
			mc.State = "exited"
			a.mu.Unlock()
			say("контейнер %s не перезапущен: %v", mc.Name, err)
			return
		}
		say("контейнер %s перезапущен (попытка %d)", mc.Name, attempt)
	}()
}

func (a *Agent) stopContainer(mc *managedContainer, timeout time.Duration, setDesiredStopped bool) error {
	a.mu.Lock()
	mc.Stopping = true
	mc.Restarting = false
	if mc.State == "restarting" {
		mc.State = "exited"
	}
	task := mc.Task
	state := mc.State
	a.mu.Unlock()
	if task == nil || state != "running" {
		if setDesiredStopped {
			a.setDesiredLabel(mc, "stopped")
		}
		return nil
	}
	if err := task.Kill(a.ctx, syscall.SIGTERM); err != nil && !errdefs.IsNotFound(err) {
		log.Printf("SIGTERM %s: %v", mc.Name, err)
	}
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		st, err := task.Status(a.ctx)
		if err != nil {
			if errdefs.IsNotFound(err) {
				a.finishTask(mc, task, nil)
				if setDesiredStopped {
					a.setDesiredLabel(mc, "stopped")
				}
				return nil
			}
			break
		}
		if st.Status != containerd.Running && st.Status != containerd.Created && st.Status != containerd.Paused {
			code := int(st.ExitStatus)
			a.deleteTask(task)
			a.finishTask(mc, task, &code)
			if setDesiredStopped {
				a.setDesiredLabel(mc, "stopped")
			}
			return nil
		}
		time.Sleep(200 * time.Millisecond)
	}
	if err := task.Kill(a.ctx, syscall.SIGKILL); err != nil && !errdefs.IsNotFound(err) {
		log.Printf("SIGKILL %s: %v", mc.Name, err)
	}
	deadline = time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		st, err := task.Status(a.ctx)
		if err != nil {
			if errdefs.IsNotFound(err) {
				a.finishTask(mc, task, nil)
				if setDesiredStopped {
					a.setDesiredLabel(mc, "stopped")
				}
				return nil
			}
			break
		}
		if st.Status != containerd.Running && st.Status != containerd.Created && st.Status != containerd.Paused {
			code := int(st.ExitStatus)
			a.deleteTask(task)
			a.finishTask(mc, task, &code)
			if setDesiredStopped {
				a.setDesiredLabel(mc, "stopped")
			}
			return nil
		}
		time.Sleep(200 * time.Millisecond)
	}
	return errors.New("задача не остановилась")
}

func (a *Agent) setDesiredLabel(mc *managedContainer, desired string) {
	mc.Desired = desired
	container, err := a.client.LoadContainer(a.ctx, mc.ID)
	if err != nil {
		return
	}
	if _, err := container.SetLabels(a.ctx, map[string]string{"stead.desired": desired}); err != nil {
		log.Printf("метка desired %s: %v", mc.Name, err)
	}
}

func (a *Agent) quiesceAll() {
	a.mu.Lock()
	list := make([]*managedContainer, 0, len(a.containers))
	for _, mc := range a.containers {
		list = append(list, mc)
	}
	a.mu.Unlock()
	sort.Slice(list, func(i, j int) bool { return list[i].Name < list[j].Name })
	// Все контейнеры получают SIGTERM одновременно: иначе 13 контейнеров с
	// пятисекундным ожиданием каждый растягивают выключение ВМ на сотню секунд.
	var wg sync.WaitGroup
	for _, mc := range list {
		wg.Add(1)
		go func(mc *managedContainer) {
			defer wg.Done()
			if err := a.stopContainer(mc, 5*time.Second, false); err != nil {
				log.Printf("quiesce %s: %v", mc.Name, err)
			}
		}(mc)
	}
	wg.Wait()
	syscall.Sync()
}

// bridgePrefixLen возвращает длину маски bridgeSubnet (например, "16").
func bridgePrefixLen() string {
	_, network, err := net.ParseCIDR(bridgeSubnet)
	if err != nil {
		return "24"
	}
	ones, _ := network.Mask.Size()
	return fmt.Sprintf("%d", ones)
}
