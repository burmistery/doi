package main

import (
	"bufio"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	containerd "github.com/containerd/containerd/v2/client"
	"github.com/containerd/containerd/v2/core/containers"
	"github.com/containerd/containerd/v2/core/images"
	"github.com/containerd/containerd/v2/core/remotes/docker"
	"github.com/containerd/containerd/v2/pkg/cio"
	"github.com/containerd/containerd/v2/pkg/namespaces"
	"github.com/containerd/containerd/v2/pkg/oci"
	"github.com/containerd/errdefs"
	specs "github.com/opencontainers/runtime-spec/specs-go"
)

const (
	containerdSocket = "/run/containerd/containerd.sock"
	namespace        = "moby"
	snapshotter      = "overlayfs"
	stateDir         = configGuestStateDir
	listenAddr       = configDockerListen
	controlAddr      = configControlListen
	bridgeName       = configBridgeName
	bridgeSubnet     = configBridgeSubnet
	bridgeGateway    = configBridgeGateway
	guestDNS         = configGuestDNS
	guestIP          = configGuestIP
)

type PortSpec struct {
	PrivatePort int    `json:"privatePort"`
	PublicPort  *int   `json:"publicPort,omitempty"`
	Type        string `json:"type"`
	HostIP      string `json:"hostIP,omitempty"`
}

type CreatePortBinding struct {
	HostIP   string `json:"HostIp"`
	HostPort string `json:"HostPort"`
}

type CreateHostConfig struct {
	PortBindings map[string][]CreatePortBinding `json:"PortBindings"`
	// ShmSize — размер tmpfs /dev/shm в байтах; 0 — умолчание Docker (64 МиБ).
	ShmSize       int64 `json:"ShmSize"`
	RestartPolicy *struct {
		Name              string `json:"Name"`
		MaximumRetryCount int    `json:"MaximumRetryCount"`
	} `json:"RestartPolicy"`
}

const defaultShmSizeBytes int64 = 64 << 20

// shmSizeKB переводит ShmSize из байтов Docker в килобайты для tmpfs.
func shmSizeKB(req CreateRequest) int64 {
	bytes := defaultShmSizeBytes
	if req.HostConfig != nil && req.HostConfig.ShmSize > 0 {
		bytes = req.HostConfig.ShmSize
	}
	kb := (bytes + 1023) / 1024
	if kb < 1 {
		kb = 1
	}
	return kb
}

type CreateRequest struct {
	Image        string            `json:"Image"`
	Cmd          []string          `json:"Cmd"`
	Entrypoint   []string          `json:"Entrypoint"`
	Env          []string          `json:"Env"`
	ExposedPorts map[string]any    `json:"ExposedPorts"`
	HostConfig   *CreateHostConfig `json:"HostConfig"`
}

type managedContainer struct {
	ID            string
	Name          string
	ImageRef      string
	Ports         []PortSpec
	RestartPolicy string
	Desired       string
	NetMode       string
	NetNS         string
	State         string
	ExitCode      int
	Created       int64

	Task   containerd.Task
	IO     cio.IO
	Log    *os.File
	IP     string
	Veth   string
	closed bool
}

type Agent struct {
	ctx    context.Context
	client *containerd.Client

	mu         sync.Mutex
	containers map[string]*managedContainer
	// containersReady закрывается после первичного чтения метаданных
	// контейнеров из containerd. Автозапуск контейнеров может продолжаться в
	// фоне, но список контейнеров до этого момента не отдаётся: иначе хост
	// видит пустой список, решает, что его контейнеры потеряны, и пытается
	// создать их заново (409 «имя уже занято»).
	containersReady chan struct{}
	readyOnce       sync.Once

	netMu      sync.Mutex
	netMode    string
	bridgeUp   bool
	usedIPs    map[string]string // container ID -> IP
	proxyLocks sync.Mutex
	proxies    map[string][]net.Listener
}

func main() {
	if len(os.Args) > 1 && os.Args[1] == "--control" {
		runControl()
		return
	}
	log.SetFlags(log.LstdFlags | log.Lmicroseconds)
	if err := os.MkdirAll(filepath.Join(stateDir, "containers"), 0o755); err != nil {
		log.Printf("не удалось создать каталог состояния: %v", err)
	}
	ctx := namespaces.WithNamespace(context.Background(), namespace)
	client := waitContainerd(ctx)
	a := &Agent{
		ctx:             ctx,
		client:          client,
		containers:      make(map[string]*managedContainer),
		containersReady: make(chan struct{}),
		usedIPs:         make(map[string]string),
		proxies:         make(map[string][]net.Listener),
	}
	a.initNetwork()

	// Docker API начинает отвечать сразу, не дожидаясь автозапуска
	// контейнеров: клиенту не нужно ждать, пока поднимутся все контейнеры
	// (под TCI это десятки секунд). Контейнеры восстанавливаются в фоне и
	// появляются в списке по мере запуска.
	listener, err := net.Listen("tcp", listenAddr)
	if err != nil {
		say("ошибка: Docker API не слушает %s: %v", listenAddr, err)
		log.Fatalf("listen %s: %v", listenAddr, err)
	}
	server := &http.Server{Handler: a}
	go func() {
		if err := server.Serve(listener); err != nil && !errors.Is(err, http.ErrServerClosed) {
			log.Printf("HTTP-сервер: %v", err)
		}
	}()
	say("docker отвечает — этап=ready (stead-agent + containerd)")
	go a.restoreContainers()
	select {}
}

func say(format string, args ...any) {
	text := fmt.Sprintf(format, args...)
	f, err := os.OpenFile("/dev/console", os.O_WRONLY|os.O_APPEND, 0)
	if err == nil {
		fmt.Fprintf(f, "stead: %s\n", text)
		f.Close()
	}
	log.Printf("%s", text)
}

// waitContainerd ждёт готовности containerd без жёсткого таймаута: ВМ может
// уйти на паузу в фоне, и гостевые часы после возврата прыгнут вперёд, поэтому
// дедлайн по времени здесь не годится. Пока containerd не отвечает, агент
// повторяет попытки и раз в 30 с пишет в консоль, а предел ожидания держит
// приложение (оно следит за Docker API).
func waitContainerd(ctx context.Context) *containerd.Client {
	lastNotice := time.Now()
	for {
		client, err := containerd.New(containerdSocket, containerd.WithDefaultNamespace(namespace))
		if err == nil {
			checkCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
			_, lerr := client.Containers(checkCtx)
			cancel()
			if lerr == nil {
				return client
			}
			err = lerr
			client.Close()
		}
		if time.Since(lastNotice) >= 30*time.Second {
			say("жду containerd: %v", err)
			lastNotice = time.Now()
		}
		time.Sleep(500 * time.Millisecond)
	}
}

// ---------- control channel (TCP 2376) ----------

func runControl() {
	listener, err := net.Listen("tcp", controlAddr)
	if err != nil {
		log.Fatalf("control listen: %v", err)
	}
	for {
		conn, err := listener.Accept()
		if err != nil {
			continue
		}
		go handleControl(conn)
	}
}

func handleControl(conn net.Conn) {
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(10 * time.Minute))
	reader := bufio.NewReader(conn)
	line, err := reader.ReadString('\n')
	if err != nil && len(line) == 0 {
		return
	}
	command := strings.TrimSpace(line)
	switch command {
	case "ping":
		fmt.Fprint(conn, "ready\n")
	case "status":
		if _, err := os.Stat("/run/stead-go"); err == nil {
			fmt.Fprint(conn, "ready\n")
		} else {
			fmt.Fprint(conn, "waiting\n")
		}
	case "go":
		if err := os.WriteFile("/run/stead-go", []byte("1"), 0o644); err != nil {
			log.Printf("go: %v", err)
			fmt.Fprint(conn, "err\n")
			return
		}
		say("команда go получена")
		fmt.Fprint(conn, "ok\n")
	case "quiesce":
		say("команда quiesce: останавливаю контейнеры и синхронизирую диски")
		client := &http.Client{Timeout: 110 * time.Second}
		req, _ := http.NewRequest(http.MethodPost, "http://127.0.0.1:"+strconv.Itoa(configGuestDockerPort)+"/_stead/quiesce", nil)
		resp, err := client.Do(req)
		if err != nil {
			log.Printf("quiesce: агент недоступен: %v", err)
		} else {
			io.Copy(io.Discard, resp.Body)
			resp.Body.Close()
		}
		syscall.Sync()
		say("quiesce выполнен")
		fmt.Fprint(conn, "ok\n")
	default:
		fmt.Fprint(conn, "err\n")
	}
}

// ---------- Docker Engine API ----------

func (a *Agent) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	path := r.URL.Path
	switch {
	case path == "/_ping":
		if r.Method != http.MethodGet && r.Method != http.MethodHead {
			dockerError(w, http.StatusMethodNotAllowed, "method not allowed")
			return
		}
		w.Header().Set("Api-Version", "1.41")
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		w.WriteHeader(http.StatusOK)
		if r.Method != http.MethodHead {
			w.Write([]byte("OK"))
		}
	case path == "/version":
		writeJSON(w, http.StatusOK, map[string]any{
			"Version":    configAgentBinary,
			"ApiVersion": "1.41",
			"Os":         "linux",
			"Arch":       "arm64",
		})
	case path == "/images/json" && r.Method == http.MethodGet:
		a.handleListImages(w)
	case path == "/images/create" && r.Method == http.MethodPost:
		a.handlePullImage(w, r)
	case path == "/images/load" && r.Method == http.MethodPost:
		dockerError(w, http.StatusNotImplemented,
			"импорт образа выполняется на iPhone (OCI) и раскладывается в images.img без Dockerd")
	case strings.HasPrefix(path, "/images/") && r.Method == http.MethodDelete:
		id := strings.TrimPrefix(path, "/images/")
		a.handleRemoveImage(w, id)
	case path == "/containers/json" && r.Method == http.MethodGet:
		a.handleListContainers(w, r)
	case path == "/containers/create" && r.Method == http.MethodPost:
		a.handleCreateContainer(w, r)
	case path == "/_stead/quiesce" && r.Method == http.MethodPost:
		a.quiesceAll()
		writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
	case strings.HasPrefix(path, "/containers/"):
		a.handleContainerAction(w, r)
	default:
		dockerError(w, http.StatusNotFound, "not found")
	}
}

func writeJSON(w http.ResponseWriter, status int, value any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(value)
}

func dockerError(w http.ResponseWriter, status int, message string) {
	writeJSON(w, status, map[string]string{"message": message})
}

func dockerStatusForError(err error) int {
	switch {
	case errdefs.IsNotFound(err):
		return http.StatusNotFound
	case errdefs.IsAlreadyExists(err):
		return http.StatusConflict
	case errdefs.IsInvalidArgument(err):
		return http.StatusBadRequest
	default:
		return http.StatusInternalServerError
	}
}

type apiImage struct {
	ID       string   `json:"Id"`
	RepoTags []string `json:"RepoTags"`
	Size     int64    `json:"Size"`
	Created  int64    `json:"Created"`
}

func (a *Agent) handleListImages(w http.ResponseWriter) {
	list, err := a.client.ImageService().List(a.ctx)
	if err != nil {
		dockerError(w, http.StatusInternalServerError, fmt.Sprintf("containerd images: %v", err))
		return
	}
	out := make([]apiImage, 0, len(list))
	for _, info := range list {
		tags := []string{}
		if display := displayImageRef(info.Name); display != "" {
			tags = append(tags, display)
		}
		out = append(out, apiImage{
			ID:       info.Target.Digest.String(),
			RepoTags: tags,
			Size:     imageSize(a, info),
			Created:  info.CreatedAt.Unix(),
		})
	}
	if len(out) > 1 {
		sort.Slice(out, func(i, j int) bool {
			left, right := "", ""
			if len(out[i].RepoTags) > 0 {
				left = out[i].RepoTags[0]
			}
			if len(out[j].RepoTags) > 0 {
				right = out[j].RepoTags[0]
			}
			return left < right
		})
	}
	writeJSON(w, http.StatusOK, out)
}

func imageSize(a *Agent, info images.Image) int64 {
	image := containerd.NewImage(a.client, info)
	if size, err := image.Size(a.ctx); err == nil && size > 0 {
		return size
	}
	return info.Target.Size
}

func (a *Agent) findImageInfo(ref string) (imageName string, targetDigest string, err error) {
	clean := strings.TrimSpace(ref)
	if clean == "" {
		return "", "", fmt.Errorf("не указан образ")
	}
	service := a.client.ImageService()
	// 1. Точное или каноническое имя.
	for _, candidate := range []string{clean, normalizeImageRef(clean)} {
		info, getErr := service.Get(a.ctx, candidate)
		if getErr == nil {
			return info.Name, info.Target.Digest.String(), nil
		}
		if !errdefs.IsNotFound(getErr) {
			return "", "", getErr
		}
	}
	// 2. По отображаемому имени или digest'у (Id в /images/json).
	list, listErr := service.List(a.ctx)
	if listErr != nil {
		return "", "", listErr
	}
	for _, info := range list {
		display := displayImageRef(info.Name)
		digest := info.Target.Digest.String()
		if strings.EqualFold(display, clean) || strings.EqualFold(info.Name, clean) ||
			strings.EqualFold(digest, clean) ||
			(len(clean) >= 12 && strings.HasPrefix(strings.TrimPrefix(digest, "sha256:"), strings.TrimPrefix(clean, "sha256:"))) {
			return info.Name, digest, nil
		}
	}
	return "", "", fmt.Errorf("%w: образ %s не найден в containerd (нужна подготовка на iPhone)", errdefs.ErrNotFound, ref)
}

func (a *Agent) handleRemoveImage(w http.ResponseWriter, rawID string) {
	id := strings.TrimSpace(rawID)
	if id == "" {
		dockerError(w, http.StatusBadRequest, "не указан образ")
		return
	}
	name, _, err := a.findImageInfo(id)
	if err != nil {
		dockerError(w, dockerStatusForError(err), err.Error())
		return
	}
	// Работающий контейнер из удаляемого образа останавливаем (с пометкой
	// stopped, чтобы он не поднялся сам при следующем старте): контейнер
	// остаётся в списке, но не работает с образом, которого больше нет.
	a.mu.Lock()
	var running []*managedContainer
	for _, mc := range a.containers {
		if mc.State == "running" && imageRefMatches(mc.ImageRef, name) {
			running = append(running, mc)
		}
	}
	a.mu.Unlock()
	for _, mc := range running {
		say("останавливаю контейнер %s перед удалением образа %s", mc.Name, name)
		if stopErr := a.stopContainer(mc, 5*time.Second, true); stopErr != nil {
			dockerError(w, http.StatusInternalServerError, fmt.Sprintf("остановка контейнера %s перед удалением образа %s: %v", mc.Name, name, stopErr))
			return
		}
	}
	if err := a.client.ImageService().Delete(a.ctx, name); err != nil {
		dockerError(w, dockerStatusForError(err), fmt.Sprintf("удаление образа %s: %v", name, err))
		return
	}
	writeJSON(w, http.StatusOK, []map[string]string{{"Deleted": name}})
}

// imageRefMatches сравнивает ссылку контейнера с каноническим именем образа:
// `nginx:alpine` и `docker.io/library/nginx:alpine` — один образ.
func imageRefMatches(containerRef, imageName string) bool {
	if containerRef == "" || imageName == "" {
		return false
	}
	if containerRef == imageName || strings.EqualFold(containerRef, imageName) {
		return true
	}
	return normalizeImageRef(containerRef) == normalizeImageRef(imageName)
}

// pullReference собирает каноническое имя образа из параметров Docker API
// `POST /images/create` (`fromImage`, `tag`).
func pullReference(fromImage, tag string) (string, error) {
	repo := strings.TrimSpace(fromImage)
	if repo == "" {
		return "", errors.New("не указан образ")
	}
	tag = strings.TrimSpace(tag)
	if tag != "" && !strings.Contains(repo, "@") {
		slash := strings.LastIndex(repo, "/")
		if colon := strings.LastIndex(repo, ":"); colon > slash {
			repo = repo[:colon]
		}
		repo += ":" + tag
	}
	canonical := normalizeImageRef(repo)
	if canonical == "" {
		return "", errors.New("не указан образ")
	}
	return canonical, nil
}

// handlePullImage скачивает образ из реестра в containerd гостя и распаковывает
// слои в снапшоты прямо на images.img. Docker API отдаёт прогресс NDJSON-ом:
// заголовок уходит сразу, затем строки статуса раз в 15 секунд (чтобы таймауты
// HTTP на хосте не сработали на долгом скачивании), а ошибка приходит строкой
// {"error": "..."} даже при HTTP 200 — как у Docker.
func (a *Agent) handlePullImage(w http.ResponseWriter, r *http.Request) {
	query := r.URL.Query()
	canonical, err := pullReference(query.Get("fromImage"), query.Get("tag"))
	if err != nil {
		dockerError(w, http.StatusBadRequest, err.Error())
		return
	}
	display := displayImageRef(canonical)
	if _, _, err := a.findImageInfo(canonical); err == nil {
		writeJSON(w, http.StatusOK, map[string]string{"status": "Already exists: " + display})
		return
	} else if !errdefs.IsNotFound(err) {
		dockerError(w, dockerStatusForError(err), err.Error())
		return
	}

	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusOK)
	flusher, _ := w.(http.Flusher)
	writeLine := func(value any) {
		data, err := json.Marshal(value)
		if err != nil {
			return
		}
		_, _ = w.Write(append(data, '\n'))
		if flusher != nil {
			flusher.Flush()
		}
	}
	writeLine(map[string]string{"status": "скачиваю " + display + " из реестра"})

	ctx, cancel := context.WithCancel(r.Context())
	defer cancel()
	log.Printf("скачиваю образ %s из реестра", canonical)
	done := make(chan error, 1)
	go func() {
		resolver := docker.NewResolver(docker.ResolverOptions{})
		image, pullErr := a.client.Pull(ctx, canonical,
			containerd.WithResolver(resolver),
			containerd.WithPullUnpack,
			containerd.WithPullSnapshotter(snapshotter),
			containerd.WithPlatform("linux/arm64"),
		)
		if pullErr == nil && image != nil {
			log.Printf("образ скачан из реестра и разложен в снапшоты: %s", canonical)
		}
		done <- pullErr
	}()

	ticker := time.NewTicker(15 * time.Second)
	defer ticker.Stop()
	for {
		select {
		case err := <-done:
			if err != nil {
				log.Printf("скачивание образа %s не удалось: %v", canonical, err)
				writeLine(map[string]string{"error": fmt.Sprintf("скачивание образа %s: %v", display, err)})
				return
			}
			writeLine(map[string]string{"status": "образ скачан: " + display})
			return
		case <-ticker.C:
			writeLine(map[string]string{"status": "скачиваю " + display + " из реестра"})
		case <-r.Context().Done():
			cancel()
			return
		}
	}
}

type apiPort struct {
	PrivatePort int    `json:"PrivatePort"`
	PublicPort  *int   `json:"PublicPort,omitempty"`
	Type        string `json:"Type"`
}

type apiContainer struct {
	ID      string    `json:"Id"`
	Names   []string  `json:"Names"`
	Image   string    `json:"Image"`
	State   string    `json:"State"`
	Status  string    `json:"Status"`
	Ports   []apiPort `json:"Ports"`
	Created int64     `json:"Created"`
}

func (a *Agent) handleListContainers(w http.ResponseWriter, r *http.Request) {
	// До завершения первичной загрузки метаданных список пуст; ждём её, чтобы
	// хост не принял это за исчезновение контейнеров. Автозапуск при этом не
	// блокируется: метаданные загружаются быстрее старта контейнеров.
	if a.containersReady != nil {
		select {
		case <-a.containersReady:
		case <-time.After(10 * time.Second):
		}
	}
	all := true
	if value := r.URL.Query().Get("all"); value == "0" || strings.EqualFold(value, "false") {
		all = false
	}
	a.mu.Lock()
	list := make([]*managedContainer, 0, len(a.containers))
	for _, mc := range a.containers {
		if !all && mc.State != "running" {
			continue
		}
		list = append(list, mc)
	}
	out := make([]apiContainer, 0, len(list))
	for _, mc := range list {
		ports := make([]apiPort, 0, len(mc.Ports))
		for _, port := range mc.Ports {
			ports = append(ports, apiPort{
				PrivatePort: port.PrivatePort,
				PublicPort:  port.PublicPort,
				Type:        port.Type,
			})
		}
		state := mc.State
		if state == "" {
			state = "created"
		}
		status := ""
		switch state {
		case "running":
			status = "Up"
		case "exited":
			status = fmt.Sprintf("Exited (%d)", mc.ExitCode)
		default:
			status = "Created"
		}
		out = append(out, apiContainer{
			ID:      mc.ID,
			Names:   []string{"/" + mc.Name},
			Image:   mc.ImageRef,
			State:   state,
			Status:  status,
			Ports:   ports,
			Created: mc.Created,
		})
	}
	a.mu.Unlock()
	sort.Slice(out, func(i, j int) bool { return out[i].Names[0] < out[j].Names[0] })
	writeJSON(w, http.StatusOK, out)
}

func (a *Agent) resolveContainer(query string) (*managedContainer, error) {
	query = strings.TrimPrefix(strings.TrimSpace(query), "/")
	if query == "" {
		return nil, fmt.Errorf("%w: не указан контейнер", errdefs.ErrNotFound)
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	if mc, ok := a.containers[query]; ok {
		return mc, nil
	}
	var matches []*managedContainer
	for _, mc := range a.containers {
		if mc.Name == query || (len(query) >= 3 && strings.HasPrefix(mc.ID, query)) {
			matches = append(matches, mc)
		}
	}
	if len(matches) == 1 {
		return matches[0], nil
	}
	if len(matches) > 1 {
		return nil, fmt.Errorf("%w: неоднозначный идентификатор контейнера %s", errdefs.ErrInvalidArgument, query)
	}
	return nil, fmt.Errorf("%w: контейнер %s не найден", errdefs.ErrNotFound, query)
}

func (a *Agent) handleContainerAction(w http.ResponseWriter, r *http.Request) {
	rest := strings.TrimPrefix(r.URL.Path, "/containers/")
	parts := strings.SplitN(rest, "/", 2)
	id := parts[0]
	action := ""
	if len(parts) == 2 {
		action = parts[1]
	}
	switch {
	case action == "" && r.Method == http.MethodDelete:
		a.handleRemoveContainer(w, id, r)
	case action == "" && r.Method == http.MethodGet:
		a.handleInspectContainer(w, id)
	case action == "start" && r.Method == http.MethodPost:
		a.handleStartContainer(w, id)
	case action == "stop" && r.Method == http.MethodPost:
		a.handleStopContainer(w, id, r, true)
	case action == "restart" && r.Method == http.MethodPost:
		mc, err := a.resolveContainer(id)
		if err != nil {
			dockerError(w, dockerStatusForError(err), err.Error())
			return
		}
		_ = a.stopContainer(mc, 5*time.Second, false)
		if _, err := a.startContainer(mc); err != nil {
			dockerError(w, http.StatusInternalServerError, fmt.Sprintf("перезапуск контейнера: %v", err))
			return
		}
		w.WriteHeader(http.StatusNoContent)
	case action == "logs" && r.Method == http.MethodGet:
		a.handleContainerLogs(w, r, id)
	case action == "json" && r.Method == http.MethodGet:
		a.handleInspectContainer(w, id)
	default:
		dockerError(w, http.StatusNotFound, "unknown container endpoint")
	}
}

func (a *Agent) handleInspectContainer(w http.ResponseWriter, id string) {
	mc, err := a.resolveContainer(id)
	if err != nil {
		dockerError(w, dockerStatusForError(err), err.Error())
		return
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	writeJSON(w, http.StatusOK, map[string]any{
		"Id":     mc.ID,
		"Name":   "/" + mc.Name,
		"State":  map[string]any{"Status": mc.State, "Running": mc.State == "running", "ExitCode": mc.ExitCode},
		"Config": map[string]any{"Image": mc.ImageRef},
	})
}

func (a *Agent) handleContainerLogs(w http.ResponseWriter, r *http.Request, id string) {
	mc, err := a.resolveContainer(id)
	if err != nil {
		dockerError(w, dockerStatusForError(err), err.Error())
		return
	}
	tail := defaultLogTailLines
	if raw := strings.TrimSpace(r.URL.Query().Get("tail")); raw != "" {
		if parsed, perr := strconv.Atoi(raw); perr == nil && parsed >= 0 {
			tail = parsed
		}
	}
	if tail > maxLogTailLines {
		tail = maxLogTailLines
	}
	data, _ := readLogTail(filepath.Join(stateDir, "containers", mc.ID, "log"), tail)
	w.Header().Set("Content-Type", "application/vnd.docker.raw-stream")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(data)
}

func (a *Agent) handleCreateContainer(w http.ResponseWriter, r *http.Request) {
	var req CreateRequest
	if err := json.NewDecoder(io.LimitReader(r.Body, 4<<20)).Decode(&req); err != nil {
		dockerError(w, http.StatusBadRequest, "неверный JSON: "+err.Error())
		return
	}
	req.Image = strings.TrimSpace(req.Image)
	if req.Image == "" {
		dockerError(w, http.StatusBadRequest, "не указан образ")
		return
	}
	if req.HostConfig != nil && req.HostConfig.ShmSize < 0 {
		dockerError(w, http.StatusBadRequest, "ShmSize не может быть отрицательным")
		return
	}
	name := strings.TrimSpace(r.URL.Query().Get("name"))
	if name == "" {
		name = configContainerPrefix + randomHex(3)
	}
	if !validContainerName(name) {
		dockerError(w, http.StatusBadRequest, "недопустимое имя контейнера")
		return
	}
	imageName, _, err := a.findImageInfo(req.Image)
	if err != nil {
		dockerError(w, dockerStatusForError(err), err.Error())
		return
	}
	imageInfo, err := a.client.ImageService().Get(a.ctx, imageName)
	if err != nil {
		dockerError(w, dockerStatusForError(err), fmt.Sprintf("образ %s: %v", req.Image, err))
		return
	}
	image := containerd.NewImage(a.client, imageInfo)
	unpacked, err := image.IsUnpacked(a.ctx, snapshotter)
	if err != nil {
		dockerError(w, http.StatusInternalServerError, fmt.Sprintf("проверка образа: %v", err))
		return
	}
	if !unpacked {
		dockerError(w, http.StatusConflict,
			fmt.Sprintf("образ %s не разложен в containerd на images.img — выключите и включите ВМ", req.Image))
		return
	}

	ports := buildPortSpecs(req)
	id := randomHex(32)
	nsName := "st-" + id[:8]

	a.mu.Lock()
	for _, existing := range a.containers {
		if existing.Name == name {
			a.mu.Unlock()
			dockerError(w, http.StatusConflict, fmt.Sprintf("имя %q уже занято", name))
			return
		}
	}
	a.mu.Unlock()

	a.netMu.Lock()
	mode := a.netMode
	if mode == "" {
		mode = "bridge"
	}
	a.netMu.Unlock()
	labels := map[string]string{
		"stead.managed": "1",
		"stead.name":    name,
		"stead.image":   req.Image,
		"stead.ports":   mustJSON(ports),
		"stead.created": strconv.FormatInt(time.Now().Unix(), 10),
		"stead.desired": "created",
		"stead.netns":   nsName,
		"stead.netmode": mode,
	}
	if req.HostConfig != nil && req.HostConfig.RestartPolicy != nil && req.HostConfig.RestartPolicy.Name != "" {
		labels["stead.restart"] = req.HostConfig.RestartPolicy.Name
	} else {
		labels["stead.restart"] = "unless-stopped"
	}

	stateDirForContainer := filepath.Join(stateDir, "containers", id)
	if err := os.MkdirAll(stateDirForContainer, 0o755); err != nil {
		dockerError(w, http.StatusInternalServerError, err.Error())
		return
	}
	a.writeContainerFiles(id, name, mode, "")

	specOpts := []oci.SpecOpts{
		oci.WithDefaultSpecForPlatform("linux/arm64"),
		oci.WithDefaultUnixDevices,
		oci.WithImageConfigArgs(image, req.Cmd),
		oci.WithHostname(shortHostname(name)),
		oci.WithEnv([]string{"HOSTNAME=" + shortHostname(name)}),
		oci.WithMounts(containerMounts(id)),
	}
	if len(req.Env) > 0 {
		// Env из запроса Docker дополняет образ и перекрывает совпадающие
		// ключи — как в docker create -e KEY=value.
		specOpts = append(specOpts, oci.WithEnv(req.Env))
	}
	if len(req.Entrypoint) > 0 {
		entry := req.Entrypoint
		cmd := req.Cmd
		specOpts = append(specOpts, func(_ context.Context, _ oci.Client, _ *containers.Container, s *specs.Spec) error {
			if s.Process == nil {
				s.Process = &specs.Process{}
			}
			s.Process.Args = append(append([]string{}, entry...), cmd...)
			return nil
		})
	}
	specOpts = append(specOpts, func(_ context.Context, _ oci.Client, _ *containers.Container, s *specs.Spec) error {
		// containerd кладёт tmpfs на /run и тем самым закрывает каталоги
		// образа (/run/pulse у KasmVNC). Как в Docker, /run остаётся слоем образа.
		kept := s.Mounts[:0]
		for _, m := range s.Mounts {
			if m.Destination == "/run" && m.Type == "tmpfs" {
				continue
			}
			kept = append(kept, m)
		}
		s.Mounts = kept
		return nil
	})
	if req.HostConfig != nil && req.HostConfig.ShmSize > 0 {
		specOpts = append(specOpts, oci.WithDevShmSize(shmSizeKB(req)))
	}
	if mode == "bridge" {
		specOpts = append(specOpts, oci.WithLinuxNamespace(specs.LinuxNamespace{
			Type: specs.NetworkNamespace,
			Path: "/run/netns/" + nsName,
		}))
	} else {
		specOpts = append(specOpts, oci.WithHostNamespace(specs.NetworkNamespace))
	}

	var spec specs.Spec
	createOpts := []containerd.NewContainerOpts{
		containerd.WithImage(image),
		containerd.WithSnapshotter(snapshotter),
		containerd.WithNewSnapshot(id, image),
		containerd.WithRuntime("io.containerd.runc.v2", nil),
		containerd.WithImageConfigLabels(image),
		containerd.WithAdditionalContainerLabels(labels),
		containerd.WithSpec(&spec, specOpts...),
	}
	if _, err := a.client.NewContainer(a.ctx, id, createOpts...); err != nil {
		dockerError(w, dockerStatusForError(err), fmt.Sprintf("создание контейнера: %v", err))
		return
	}
	now := time.Now().Unix()
	mc := &managedContainer{
		ID:            id,
		Name:          name,
		ImageRef:      req.Image,
		Ports:         ports,
		RestartPolicy: labels["stead.restart"],
		Desired:       "created",
		NetMode:       mode,
		NetNS:         nsName,
		State:         "created",
		Created:       now,
	}
	a.mu.Lock()
	a.containers[id] = mc
	a.mu.Unlock()
	writeJSON(w, http.StatusCreated, map[string]any{"Id": id, "Warnings": []string{}})
}

func (a *Agent) handleStartContainer(w http.ResponseWriter, id string) {
	mc, err := a.resolveContainer(id)
	if err != nil {
		dockerError(w, dockerStatusForError(err), err.Error())
		return
	}
	already, err := a.startContainer(mc)
	if err != nil {
		dockerError(w, http.StatusInternalServerError, fmt.Sprintf("запуск контейнера: %v", err))
		return
	}
	if already {
		w.WriteHeader(http.StatusNotModified)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (a *Agent) handleStopContainer(w http.ResponseWriter, id string, r *http.Request, setDesired bool) {
	mc, err := a.resolveContainer(id)
	if err != nil {
		dockerError(w, dockerStatusForError(err), err.Error())
		return
	}
	timeout := 5
	if raw := r.URL.Query().Get("t"); raw != "" {
		if parsed, perr := strconv.Atoi(raw); perr == nil && parsed >= 0 && parsed <= 300 {
			timeout = parsed
		}
	}
	if err := a.stopContainer(mc, time.Duration(timeout)*time.Second, setDesired); err != nil {
		dockerError(w, http.StatusInternalServerError, fmt.Sprintf("остановка контейнера: %v", err))
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (a *Agent) handleRemoveContainer(w http.ResponseWriter, id string, r *http.Request) {
	mc, err := a.resolveContainer(id)
	if err != nil {
		dockerError(w, dockerStatusForError(err), err.Error())
		return
	}
	force := r.URL.Query().Get("force") == "1" || strings.EqualFold(r.URL.Query().Get("force"), "true")
	if mc.State == "running" && !force {
		dockerError(w, http.StatusConflict, "контейнер запущен; удалите с force=1")
		return
	}
	if mc.State == "running" {
		_ = a.stopContainer(mc, 5*time.Second, false)
	}
	a.closeProxies(mc.ID)
	container, err := a.client.LoadContainer(a.ctx, mc.ID)
	if err != nil {
		if errdefs.IsNotFound(err) {
			a.cleanupNetwork(mc)
			a.mu.Lock()
			delete(a.containers, mc.ID)
			a.mu.Unlock()
			w.WriteHeader(http.StatusNoContent)
			return
		}
		dockerError(w, dockerStatusForError(err), err.Error())
		return
	}
	if leftover, terr := container.Task(a.ctx, nil); terr == nil {
		a.deleteTask(leftover)
	}
	if err := container.Delete(a.ctx, containerd.WithSnapshotCleanup); err != nil {
		dockerError(w, dockerStatusForError(err), fmt.Sprintf("удаление контейнера: %v", err))
		return
	}
	a.cleanupNetwork(mc)
	a.mu.Lock()
	delete(a.containers, mc.ID)
	a.mu.Unlock()
	_ = os.RemoveAll(filepath.Join(stateDir, "containers", mc.ID))
	w.WriteHeader(http.StatusNoContent)
}

// ---------- helpers ----------

func randomHex(bytesCount int) string {
	buf := make([]byte, bytesCount)
	_, _ = rand.Read(buf)
	return hex.EncodeToString(buf)
}

func validContainerName(name string) bool {
	if name == "" || len(name) > 128 {
		return false
	}
	for _, r := range name {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') ||
			r == '-' || r == '_' || r == '.' {
			continue
		}
		return false
	}
	return true
}

func shortHostname(name string) string {
	if len(name) > 63 {
		return name[:63]
	}
	return name
}

func mustJSON(value any) string {
	data, err := json.Marshal(value)
	if err != nil {
		return "[]"
	}
	return string(data)
}

func buildPortSpecs(req CreateRequest) []PortSpec {
	byKey := map[string]PortSpec{}
	add := func(key string) (PortSpec, bool) {
		key = strings.ToLower(strings.TrimSpace(key))
		if key == "" {
			return PortSpec{}, false
		}
		portPart, typ := key, "tcp"
		if idx := strings.Index(key, "/"); idx >= 0 {
			portPart = key[:idx]
			typ = key[idx+1:]
			if typ == "" {
				typ = "tcp"
			}
		}
		portNum, err := strconv.Atoi(portPart)
		if err != nil || portNum < 1 || portNum > 65535 {
			return PortSpec{}, false
		}
		canonical := fmt.Sprintf("%d/%s", portNum, typ)
		if existing, ok := byKey[canonical]; ok {
			return existing, false
		}
		ps := PortSpec{PrivatePort: portNum, Type: typ}
		byKey[canonical] = ps
		return ps, true
	}
	for key := range req.ExposedPorts {
		if ps, ok := add(key); ok {
			byKey[fmt.Sprintf("%d/%s", ps.PrivatePort, ps.Type)] = ps
		}
	}
	if req.HostConfig != nil {
		for key, bindings := range req.HostConfig.PortBindings {
			ps, _ := add(key)
			canonical := fmt.Sprintf("%d/%s", ps.PrivatePort, ps.Type)
			if ps.PrivatePort == 0 {
				continue
			}
			for _, binding := range bindings {
				hostPortText := strings.TrimSpace(binding.HostPort)
				if hostPortText == "" {
					continue
				}
				hostPort, err := strconv.Atoi(hostPortText)
				if err != nil || hostPort < 1 || hostPort > 65535 {
					continue
				}
				ps.PublicPort = &hostPort
				if binding.HostIP != "" {
					ps.HostIP = binding.HostIP
				}
				byKey[canonical] = ps
				break
			}
			byKey[canonical] = ps
		}
	}
	out := make([]PortSpec, 0, len(byKey))
	for _, ps := range byKey {
		out = append(out, ps)
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].PrivatePort != out[j].PrivatePort {
			return out[i].PrivatePort < out[j].PrivatePort
		}
		return out[i].Type < out[j].Type
	})
	return out
}

func containerMounts(id string) []specs.Mount {
	dir := filepath.Join(stateDir, "containers", id)
	return []specs.Mount{
		{Destination: "/etc/hosts", Type: "bind", Source: filepath.Join(dir, "hosts"), Options: []string{"rbind", "ro"}},
		{Destination: "/etc/hostname", Type: "bind", Source: filepath.Join(dir, "hostname"), Options: []string{"rbind", "ro"}},
		{Destination: "/etc/resolv.conf", Type: "bind", Source: filepath.Join(stateDir, "resolv.conf"), Options: []string{"rbind", "ro"}},
	}
}

func (a *Agent) writeContainerFiles(id, name, mode, ip string) {
	dir := filepath.Join(stateDir, "containers", id)
	_ = os.MkdirAll(dir, 0o755)
	_ = os.WriteFile(filepath.Join(stateDir, "resolv.conf"), []byte("nameserver "+guestDNS+"\n"), 0o644)
	_ = os.WriteFile(filepath.Join(dir, "hostname"), []byte(shortHostname(name)+"\n"), 0o644)
	if ip == "" {
		ip = "127.0.0.1"
	}
	hosts := fmt.Sprintf("127.0.0.1\tlocalhost\n::1\tlocalhost\n%s\t%s\n", ip, shortHostname(name))
	_ = os.WriteFile(filepath.Join(dir, "hosts"), []byte(hosts), 0o644)
}

func trimPortsJSON(raw string) []PortSpec {
	var ports []PortSpec
	if raw == "" {
		return ports
	}
	_ = json.Unmarshal([]byte(raw), &ports)
	return ports
}

// ---------- image names ----------

func normalizeImageRef(raw string) string {
	rest := strings.TrimSpace(raw)
	if rest == "" {
		return ""
	}
	digest := ""
	namePart := rest
	if at := strings.Index(rest, "@"); at >= 0 {
		digest = strings.ToLower(rest[at+1:])
		namePart = rest[:at]
	}
	registry := "docker.io"
	repo := namePart
	if slash := strings.Index(namePart, "/"); slash >= 0 {
		first := namePart[:slash]
		if strings.ContainsAny(first, ".:") || first == "localhost" {
			registry = strings.ToLower(first)
			switch registry {
			case "index.docker.io", "registry-1.docker.io", "registry.hub.docker.com":
				registry = "docker.io"
			}
			repo = namePart[slash+1:]
		}
	}
	tag := "latest"
	slash := strings.LastIndex(repo, "/")
	if colon := strings.LastIndex(repo, ":"); colon > slash {
		tag = repo[colon+1:]
		repo = repo[:colon]
		if tag == "" {
			tag = "latest"
		}
	}
	repo = strings.ToLower(repo)
	if repo == "" {
		return rest
	}
	if registry == "docker.io" && !strings.Contains(repo, "/") {
		repo = "library/" + repo
	}
	if digest != "" {
		return registry + "/" + repo + "@" + digest
	}
	return registry + "/" + repo + ":" + tag
}

func displayImageRef(canonical string) string {
	if canonical == "" {
		return ""
	}
	display := canonical
	if strings.HasPrefix(display, "docker.io/") {
		display = strings.TrimPrefix(display, "docker.io/")
		if strings.HasPrefix(display, "library/") {
			display = strings.TrimPrefix(display, "library/")
		}
	}
	return display
}
