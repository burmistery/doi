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
	"github.com/containerd/containerd/v2/core/content"
	"github.com/containerd/containerd/v2/core/images"
	"github.com/containerd/containerd/v2/core/remotes/docker"
	"github.com/containerd/containerd/v2/pkg/cio"
	"github.com/containerd/containerd/v2/pkg/namespaces"
	"github.com/containerd/containerd/v2/pkg/oci"
	"github.com/containerd/errdefs"
	ocispec "github.com/opencontainers/image-spec/specs-go/v1"
	specs "github.com/opencontainers/runtime-spec/specs-go"
)

var stateDir = configGuestStateDir

const (
	containerdSocket = "/run/containerd/containerd.sock"
	namespace        = "moby"
	snapshotter      = "overlayfs"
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

type CreateMount struct {
	Type     string `json:"Type"`
	Source   string `json:"Source"`
	Target   string `json:"Target"`
	ReadOnly bool   `json:"ReadOnly"`
}

type CreateLogConfig struct {
	Type   string            `json:"Type"`
	Config map[string]string `json:"Config"`
}

type CreateHostConfig struct {
	PortBindings map[string][]CreatePortBinding `json:"PortBindings"`
	// ShmSize — размер tmpfs /dev/shm в байтах; 0 — умолчание Docker (64 МиБ).
	ShmSize       int64              `json:"ShmSize"`
	RestartPolicy *RestartPolicySpec `json:"RestartPolicy"`
	Binds         []string           `json:"Binds"`
	Mounts        []CreateMount      `json:"Mounts"`
	// Memory — лимит памяти контейнера в байтах (Linux.Resources.Memory).
	Memory         int64            `json:"Memory"`
	MemorySwap     int64            `json:"MemorySwap"`
	NanoCpus       int64            `json:"NanoCpus"`
	CPUShares      int64            `json:"CpuShares"`
	Privileged     bool             `json:"Privileged"`
	Init           bool             `json:"Init"`
	IpcMode        string           `json:"IpcMode"`
	PidMode        string           `json:"PidMode"`
	NetworkMode    string           `json:"NetworkMode"`
	ExtraHosts     []string         `json:"ExtraHosts"`
	DNS            []string         `json:"Dns"`
	DNSSearch      []string         `json:"DnsSearch"`
	DNSOptions     []string         `json:"DnsOptions"`
	CapAdd         []string         `json:"CapAdd"`
	CapDrop        []string         `json:"CapDrop"`
	Devices        []CreateDevice   `json:"Devices"`
	ReadonlyRootfs bool             `json:"ReadonlyRootfs"`
	PidsLimit      *int64           `json:"PidsLimit"`
	Ulimits        []CreateUlimit   `json:"Ulimits"`
	LogConfig      *CreateLogConfig `json:"LogConfig"`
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
	Image            string                  `json:"Image"`
	Cmd              []string                `json:"Cmd"`
	Entrypoint       []string                `json:"Entrypoint"`
	Hostname         string                  `json:"Hostname"`
	WorkingDir       string                  `json:"WorkingDir"`
	StopSignal       string                  `json:"StopSignal"`
	StopTimeout      *int64                  `json:"StopTimeout"`
	Healthcheck      *CreateHealthcheck      `json:"Healthcheck"`
	Env              []string                `json:"Env"`
	User             string                  `json:"User"`
	Labels           map[string]string       `json:"Labels"`
	Tty              bool                    `json:"Tty"`
	OpenStdin        bool                    `json:"OpenStdin"`
	AttachStdin      bool                    `json:"AttachStdin"`
	AttachStdout     bool                    `json:"AttachStdout"`
	AttachStderr     bool                    `json:"AttachStderr"`
	ExposedPorts     map[string]any          `json:"ExposedPorts"`
	HostConfig       *CreateHostConfig       `json:"HostConfig"`
	NetworkingConfig *CreateNetworkingConfig `json:"NetworkingConfig,omitempty"`
}

type CreateNetworkingConfig struct {
	EndpointsConfig map[string]json.RawMessage `json:"EndpointsConfig"`
}

type managedContainer struct {
	ID                string
	Name              string
	ImageRef          string
	ImageID           string
	Ports             []PortSpec
	RestartPolicy     string
	RestartMaxRetries int
	RestartCount      int
	Restarting        bool
	Stopping          bool
	Desired           string
	NetMode           string
	NetNS             string
	State             string
	ExitCode          int
	Created           int64
	StartedAt         string
	FinishedAt        string
	Cmd               []string
	Entrypoint        []string
	Env               []string
	User              string
	WorkingDir        string
	Labels            map[string]string
	Mounts            []MountSpec
	Binds             []string
	ExtraHosts        []string
	DNS               []string
	DNSSearch         []string
	DNSOptions        []string
	CapAdd            []string
	CapDrop           []string
	Devices           []CreateDevice
	ReadonlyRootfs    bool
	PidsLimit         *int64
	Ulimits           []CreateUlimit
	MemorySwap        int64
	CPUShares         int64
	StopSignal        string
	StopSignalValue   syscall.Signal
	StopTimeout       *int64
	Healthcheck       *CreateHealthcheck
	Memory            int64
	NanoCpus          int64
	ShmSize           int64
	Privileged        bool
	LogConfig         LogConfigSpec
	Hostname          string
	Health            *healthState
	healthCancel      context.CancelFunc
	InitProcess       bool
	ExposedPorts      map[string]struct{}
	IpcMode           string
	PidMode           string
	Tty               bool
	OpenStdin         bool
	AttachStdin       bool
	AttachStdout      bool
	AttachStderr      bool

	Task      containerd.Task
	IO        cio.IO
	Log       *sessionLogWriter
	SessionID int
	IP        string
	Veth      string
	closed    bool
}

func (mc *managedContainer) toConfig() ContainerConfig {
	return ContainerConfig{
		ImageRef:       mc.ImageRef,
		ImageID:        mc.ImageID,
		Cmd:            append([]string{}, mc.Cmd...),
		Entrypoint:     append([]string{}, mc.Entrypoint...),
		Env:            append([]string{}, mc.Env...),
		User:           mc.User,
		Labels:         mc.Labels,
		Binds:          append([]string{}, mc.Binds...),
		Mounts:         append([]MountSpec{}, mc.Mounts...),
		Restart:        RestartPolicySpec{Name: mc.RestartPolicy, MaximumRetryCount: mc.RestartMaxRetries},
		ShmSize:        mc.ShmSize,
		Memory:         mc.Memory,
		NanoCpus:       mc.NanoCpus,
		Privileged:     mc.Privileged,
		NetworkMode:    mc.NetMode,
		ExtraHosts:     append([]string{}, mc.ExtraHosts...),
		DNS:            append([]string{}, mc.DNS...),
		DNSSearch:      append([]string{}, mc.DNSSearch...),
		DNSOptions:     append([]string{}, mc.DNSOptions...),
		CapAdd:         append([]string{}, mc.CapAdd...),
		CapDrop:        append([]string{}, mc.CapDrop...),
		Devices:        append([]CreateDevice{}, mc.Devices...),
		ReadonlyRootfs: mc.ReadonlyRootfs,
		PidsLimit:      cloneInt64(mc.PidsLimit),
		Ulimits:        append([]CreateUlimit{}, mc.Ulimits...),
		MemorySwap:     mc.MemorySwap,
		CPUShares:      mc.CPUShares,
		StopSignal:     mc.StopSignal,
		StopTimeout:    cloneInt64(mc.StopTimeout),
		Healthcheck:    cloneHealthcheck(mc.Healthcheck),
		InitProcess:    mc.InitProcess,
		ExposedPorts:   clonePortSet(mc.ExposedPorts),
		IpcMode:        mc.IpcMode,
		PidMode:        mc.PidMode,
		LogConfig:      mc.LogConfig,
		WorkingDir:     mc.WorkingDir,
		Hostname:       mc.Hostname,
		Ports:          append([]PortSpec{}, mc.Ports...),
		Tty:            mc.Tty,
		OpenStdin:      mc.OpenStdin,
		AttachStdin:    mc.AttachStdin,
		AttachStdout:   mc.AttachStdout,
		AttachStderr:   mc.AttachStderr,
	}
}

func (mc *managedContainer) applyConfig(cfg ContainerConfig) {
	mc.ImageRef = cfg.ImageRef
	mc.ImageID = cfg.ImageID
	mc.Cmd = append([]string{}, cfg.Cmd...)
	mc.Entrypoint = append([]string{}, cfg.Entrypoint...)
	mc.Env = append([]string{}, cfg.Env...)
	mc.User = cfg.User
	mc.Labels = cfg.Labels
	mc.Binds = append([]string{}, cfg.Binds...)
	mc.Mounts = append([]MountSpec{}, cfg.Mounts...)
	mc.Ports = append([]PortSpec{}, cfg.Ports...)
	mc.RestartPolicy = cfg.Restart.Name
	mc.RestartMaxRetries = cfg.Restart.MaximumRetryCount
	mc.ShmSize = cfg.ShmSize
	mc.Memory = cfg.Memory
	mc.NanoCpus = cfg.NanoCpus
	mc.Privileged = cfg.Privileged
	mc.NetMode = cfg.NetworkMode
	mc.ExtraHosts = append([]string{}, cfg.ExtraHosts...)
	mc.DNS = append([]string{}, cfg.DNS...)
	mc.DNSSearch = append([]string{}, cfg.DNSSearch...)
	mc.DNSOptions = append([]string{}, cfg.DNSOptions...)
	mc.CapAdd = append([]string{}, cfg.CapAdd...)
	mc.CapDrop = append([]string{}, cfg.CapDrop...)
	mc.Devices = append([]CreateDevice{}, cfg.Devices...)
	mc.ReadonlyRootfs = cfg.ReadonlyRootfs
	mc.PidsLimit = cloneInt64(cfg.PidsLimit)
	mc.Ulimits = append([]CreateUlimit{}, cfg.Ulimits...)
	mc.MemorySwap = cfg.MemorySwap
	mc.CPUShares = cfg.CPUShares
	mc.StopSignal = cfg.StopSignal
	mc.StopSignalValue = 0
	if cfg.StopSignal != "" {
		if normalized, sig, err := parseStopSignal(cfg.StopSignal); err == nil {
			mc.StopSignal = normalized
			mc.StopSignalValue = sig
		}
	}
	mc.StopTimeout = cloneInt64(cfg.StopTimeout)
	mc.Healthcheck = cloneHealthcheck(cfg.Healthcheck)
	mc.InitProcess = cfg.InitProcess
	mc.ExposedPorts = clonePortSet(cfg.ExposedPorts)
	mc.IpcMode = cfg.IpcMode
	mc.PidMode = cfg.PidMode
	mc.LogConfig = cfg.LogConfig
	mc.WorkingDir = cfg.WorkingDir
	if cfg.Hostname != "" {
		mc.Hostname = cfg.Hostname
	} else if mc.Hostname == "" {
		mc.Hostname = shortHostname(mc.Name)
	}
	mc.Tty = cfg.Tty
	mc.OpenStdin = cfg.OpenStdin
	mc.AttachStdin = cfg.AttachStdin
	mc.AttachStdout = cfg.AttachStdout
	mc.AttachStderr = cfg.AttachStderr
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

	netMu        sync.Mutex
	netMode      string
	bridgeUp     bool
	networks     map[string]*NetworkSpec
	networkIPs   map[string]map[string]string // network name -> container ID -> IP
	networkOrder []string
	networkNext  int
	proxyLocks   sync.Mutex
	proxies      map[string][]net.Listener
	execMu       sync.Mutex
	execs        map[string]*execSession
	attachMu     sync.Mutex
	attachSubs   map[string]map[int]chan []byte
	attachStdin  map[string]*io.PipeWriter
	attachNext   int

	logsMu sync.Mutex
	events *eventStore
}

func main() {
	if initMode() {
		os.Exit(runAsInit())
	}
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
		networkIPs:      make(map[string]map[string]string),
		proxies:         make(map[string][]net.Listener),
		execs:           make(map[string]*execSession),
		attachSubs:      make(map[string]map[int]chan []byte),
		attachStdin:     make(map[string]*io.PipeWriter),
	}
	a.events = newEventStore(stateDir)
	finalizeInterruptedSessions(stateDir)
	go a.runLogMaintenance()
	go ensureSwap()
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
	scope := a.callerScopeFor(r)
	r = scopeContext(r, scope)
	if scope.denied {
		forbidAPI(w, r, scope, scope.reason)
		return
	}
	if !scope.admin && !a.authorizeAPIRequest(w, r, scope) {
		return
	}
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
		a.handleImageLoad(w, r)
	case path == "/build" && r.Method == http.MethodPost:
		a.handleBuild(w, r)
	case path == "/images/prune" && r.Method == http.MethodPost:
		a.handleImagePrune(w, r)
	case (path == "/images/get" || path == "/images/save") && r.Method == http.MethodGet:
		a.handleImageSave(w, r, nil)
	case strings.HasPrefix(path, "/images/"):
		if r.Method == http.MethodDelete {
			id := strings.TrimPrefix(path, "/images/")
			a.handleRemoveImage(w, id)
		} else {
			a.handleImagesAction(w, r)
		}
	case path == "/events":
		a.handleEvents(w, r)
	case path == "/volumes" || path == "/volumes/create" || strings.HasPrefix(path, "/volumes/"):
		a.handleVolumes(w, r)
	case path == "/networks" || path == "/networks/create" || strings.HasPrefix(path, "/networks/"):
		a.handleNetworks(w, r)
	case path == "/info" && r.Method == http.MethodGet:
		a.handleSystemInfo(w, r)
	case path == "/system/df" && (r.Method == http.MethodGet || r.Method == http.MethodPost):
		a.handleSystemDF(w, r)
	case path == "/_stead/events":
		a.handleSteadEvents(w, r)
	case path == "/_stead/logs":
		a.handleSteadLogs(w, r)
	case path == "/_stead/logs/prune":
		a.handleSteadLogsPrune(w, r)
	case path == "/containers/json" && r.Method == http.MethodGet:
		a.handleListContainers(w, r)
	case path == "/containers/create" && r.Method == http.MethodPost:
		a.handleCreateContainer(w, r)
	case path == "/_stead/resize":
		a.handleGuestResize(w, r)
	case path == "/_stead/quiesce" && r.Method == http.MethodPost:
		a.quiesceAll()
		writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
	case strings.HasPrefix(path, "/containers/"):
		a.handleContainerAction(w, r)
	case strings.HasPrefix(path, "/exec/"):
		a.handleExec(w, r)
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
	IP          string `json:"IP,omitempty"`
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
	scope := scopeFromContext(r)
	a.mu.Lock()
	list := make([]*managedContainer, 0, len(a.containers))
	for _, mc := range a.containers {
		if !all && mc.State != "running" {
			continue
		}
		// Контейнеру группы список отдаётся отфильтрованным по своей группе.
		if !scope.admin && !mcInGroup(mc, scope.group) {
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
				IP:          port.HostIP,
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
		a.resetRestartCount(mc)
		if _, err := a.startContainer(mc); err != nil {
			var conflict *portConflictError
			if errors.As(err, &conflict) {
				dockerError(w, http.StatusConflict, conflict.Error())
				return
			}
			dockerError(w, http.StatusInternalServerError, fmt.Sprintf("перезапуск контейнера: %v", err))
			return
		}
		w.WriteHeader(http.StatusNoContent)
	case action == "logs" && (r.Method == http.MethodGet || r.Method == http.MethodDelete):
		a.handleContainerLogs(w, r, id)
	case action == "logs/sessions" && r.Method == http.MethodGet:
		a.handleContainerLogSessions(w, r, id)
	case action == "stats" && r.Method == http.MethodGet:
		a.handleContainerStats(w, r, id)
	case action == "json" && r.Method == http.MethodGet:
		a.handleInspectContainer(w, id)
	case action == "rename" && r.Method == http.MethodPost:
		a.handleRenameContainer(w, r, id)
	case action == "exec" && r.Method == http.MethodPost:
		a.handleCreateExec(w, r, id)
	case action == "attach" && r.Method == http.MethodPost:
		a.handleContainerAttach(w, r, id)
	case action == "attach/input" && r.Method == http.MethodPost:
		a.handleContainerAttachInput(w, r, id)
	case action == "resize" && r.Method == http.MethodPost:
		a.handleContainerResize(w, r, id)
	case action == "pause" && r.Method == http.MethodPost:
		a.handleContainerPause(w, id)
	case action == "unpause" && r.Method == http.MethodPost:
		a.handleContainerUnpause(w, id)
	case action == "wait" && r.Method == http.MethodPost:
		a.handleContainerWait(w, r, id)
	case action == "top" && r.Method == http.MethodGet:
		a.handleContainerTop(w, id)
	case action == "commit" && r.Method == http.MethodPost:
		a.handleContainerCommit(w, r, id)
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
	a.netMu.Lock()
	a.ensureNetworkMapsLocked()
	inspectNetwork := canonicalNetworkName(mc.NetMode)
	inspectGateway := ""
	if spec, serr := a.resolveNetworkLocked(inspectNetwork); serr == nil && spec.Driver == "bridge" {
		inspectGateway = spec.Gateway
	}
	a.netMu.Unlock()
	a.mu.Lock()
	defer a.mu.Unlock()
	pid := 0
	if mc.State == "running" && mc.Task != nil {
		pid = int(mc.Task.Pid())
	}
	imageField := mc.ImageID
	if imageField == "" {
		imageField = mc.ImageRef
	}
	cmd := append([]string{}, mc.Cmd...)
	path := ""
	var args []string
	if len(cmd) > 0 {
		path = cmd[0]
		args = cmd[1:]
	}
	started := time.Unix(mc.Created, 0).UTC().Format(time.RFC3339Nano)
	if mc.Created == 0 {
		started = "0001-01-01T00:00:00Z"
	}
	state := map[string]any{
		"Status":     mc.State,
		"Running":    mc.State == "running",
		"Paused":     mc.State == "paused",
		"Restarting": mc.Restarting,
		"OOMKilled":  false,
		"Dead":       mc.State == "dead",
		"Pid":        pid,
		"ExitCode":   mc.ExitCode,
		"Error":      "",
		"StartedAt":  formatDockerTime(mc.StartedAt),
		"FinishedAt": formatDockerTime(mc.FinishedAt),
	}
	if mc.StartedAt == "" {
		state["StartedAt"] = started
	}
	if mc.Health != nil || mc.Healthcheck != nil {
		status := "starting"
		streak := 0
		var logs []map[string]any
		if mc.Health != nil {
			if mc.Health.Status != "" {
				status = mc.Health.Status
			}
			streak = mc.Health.FailingStreak
			for _, entry := range mc.Health.Log {
				logs = append(logs, map[string]any{
					"Start":    entry.Start.UTC().Format(time.RFC3339Nano),
					"End":      entry.End.UTC().Format(time.RFC3339Nano),
					"ExitCode": entry.ExitCode,
					"Output":   entry.Output,
				})
			}
		}
		if logs == nil {
			logs = []map[string]any{}
		}
		state["Health"] = map[string]any{
			"Status":        status,
			"FailingStreak": streak,
			"Log":           logs,
		}
	}
	labels := map[string]string{}
	for k, v := range mc.Labels {
		labels[k] = v
	}
	config := map[string]any{
		"Hostname":     mc.Hostname,
		"User":         mc.User,
		"Tty":          mc.Tty,
		"OpenStdin":    mc.OpenStdin,
		"AttachStdin":  mc.AttachStdin,
		"AttachStdout": mc.AttachStdout,
		"AttachStderr": mc.AttachStderr,
		"Env":          append([]string{}, mc.Env...),
		"Cmd":          cmd,
		"Image":        mc.ImageRef,
		"Entrypoint":   append([]string{}, mc.Entrypoint...),
		"Labels":       labels,
		"WorkingDir":   mc.WorkingDir,
	}
	if len(mc.ExposedPorts) > 0 {
		exposed := make(map[string]any, len(mc.ExposedPorts))
		for port := range mc.ExposedPorts {
			exposed[port] = map[string]any{}
		}
		config["ExposedPorts"] = exposed
	}
	if mc.StopSignal != "" {
		config["StopSignal"] = mc.StopSignal
	}
	if mc.StopTimeout != nil {
		config["StopTimeout"] = *mc.StopTimeout
	}
	if mc.Healthcheck != nil {
		config["Healthcheck"] = map[string]any{
			"Test":        append([]string{}, mc.Healthcheck.Test...),
			"Interval":    mc.Healthcheck.Interval,
			"Timeout":     mc.Healthcheck.Timeout,
			"Retries":     mc.Healthcheck.Retries,
			"StartPeriod": mc.Healthcheck.StartPeriod,
		}
	}
	hostMountConfig := make([]map[string]any, 0, len(mc.Mounts))
	for _, m := range mc.Mounts {
		source := m.Source
		if m.Type == "volume" {
			source = m.Name
		}
		hostMountConfig = append(hostMountConfig, map[string]any{
			"Type":     m.Type,
			"Source":   source,
			"Target":   m.Target,
			"ReadOnly": m.ReadOnly,
		})
	}
	logConfig := map[string]any{"Type": mc.LogConfig.Type}
	if len(mc.LogConfig.Config) > 0 {
		logConfig["Config"] = mc.LogConfig.Config
	}
	deviceConfigs := make([]map[string]any, 0, len(mc.Devices))
	for _, dev := range mc.Devices {
		deviceConfigs = append(deviceConfigs, map[string]any{
			"PathOnHost":        dev.PathOnHost,
			"PathInContainer":   dev.PathInContainer,
			"CgroupPermissions": dev.CgroupPermissions,
		})
	}
	ulimitConfigs := make([]map[string]any, 0, len(mc.Ulimits))
	for _, limit := range mc.Ulimits {
		ulimitConfigs = append(ulimitConfigs, map[string]any{
			"Name": limit.Name,
			"Soft": limit.Soft,
			"Hard": limit.Hard,
		})
	}
	hostConfig := map[string]any{
		"Binds":          append([]string{}, mc.Binds...),
		"Mounts":         hostMountConfig,
		"PortBindings":   formatPortBindings(mc.Ports),
		"RestartPolicy":  map[string]any{"Name": mc.RestartPolicy, "MaximumRetryCount": mc.RestartMaxRetries},
		"Memory":         mc.Memory,
		"MemorySwap":     mc.MemorySwap,
		"NanoCpus":       mc.NanoCpus,
		"CpuShares":      mc.CPUShares,
		"ShmSize":        mc.ShmSize,
		"Privileged":     mc.Privileged,
		"Init":           mc.InitProcess,
		"ReadonlyRootfs": mc.ReadonlyRootfs,
		"IpcMode":        mc.IpcMode,
		"PidMode":        mc.PidMode,
		"NetworkMode":    mc.NetMode,
		"ExtraHosts":     append([]string{}, mc.ExtraHosts...),
		"Dns":            append([]string{}, mc.DNS...),
		"DnsSearch":      append([]string{}, mc.DNSSearch...),
		"DnsOptions":     append([]string{}, mc.DNSOptions...),
		"CapAdd":         append([]string{}, mc.CapAdd...),
		"CapDrop":        append([]string{}, mc.CapDrop...),
		"Devices":        deviceConfigs,
		"Ulimits":        ulimitConfigs,
		"LogConfig":      logConfig,
	}
	if mc.PidsLimit != nil {
		hostConfig["PidsLimit"] = *mc.PidsLimit
	}
	portMap := formatPortBindings(mc.Ports)
	ip := mc.IP
	gateway := inspectGateway
	networks := map[string]any{}
	switch inspectNetwork {
	case "host":
		networks["host"] = map[string]any{"IPAddress": "", "Gateway": "", "MacAddress": ""}
	case "none":
		networks["none"] = map[string]any{"IPAddress": "", "Gateway": "", "MacAddress": ""}
	default:
		networks[inspectNetwork] = map[string]any{"IPAddress": ip, "Gateway": gateway, "MacAddress": ""}
	}
	networkSettings := map[string]any{
		"Ports":     portMap,
		"Networks":  networks,
		"IPAddress": ip,
	}
	created := "0001-01-01T00:00:00Z"
	if mc.Created > 0 {
		created = time.Unix(mc.Created, 0).UTC().Format(time.RFC3339Nano)
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"Id":              mc.ID,
		"Created":         created,
		"RestartCount":    mc.RestartCount,
		"Path":            path,
		"Args":            args,
		"Name":            "/" + mc.Name,
		"State":           state,
		"Image":           imageField,
		"ResolvConfPath":  filepath.Join(stateDir, "containers", mc.ID, "resolv.conf"),
		"HostnamePath":    filepath.Join(stateDir, "containers", mc.ID, "hostname"),
		"HostsPath":       filepath.Join(stateDir, "containers", mc.ID, "hosts"),
		"LogPath":         latestLogPath(stateDir, mc.ID),
		"SessionID":       mc.SessionID,
		"Config":          config,
		"HostConfig":      hostConfig,
		"Mounts":          inspectMounts(mc.Mounts),
		"NetworkSettings": networkSettings,
	})
}

func (a *Agent) handleRenameContainer(w http.ResponseWriter, r *http.Request, id string) {
	name := strings.TrimSpace(r.URL.Query().Get("name"))
	if strings.HasPrefix(name, "/") {
		name = strings.TrimPrefix(name, "/")
	}
	if !validContainerName(name) {
		dockerError(w, http.StatusBadRequest, "недопустимое имя контейнера")
		return
	}
	mc, err := a.resolveContainer(id)
	if err != nil {
		dockerError(w, dockerStatusForError(err), err.Error())
		return
	}
	a.mu.Lock()
	for _, other := range a.containers {
		if other.ID != mc.ID && other.Name == name {
			a.mu.Unlock()
			dockerError(w, http.StatusConflict, fmt.Sprintf("имя %q уже занято", name))
			return
		}
	}
	a.mu.Unlock()
	container, err := a.client.LoadContainer(a.ctx, mc.ID)
	if err != nil {
		dockerError(w, dockerStatusForError(err), err.Error())
		return
	}
	if _, err := container.SetLabels(a.ctx, map[string]string{"stead.name": name}); err != nil {
		dockerError(w, dockerStatusForError(err), fmt.Sprintf("переименование контейнера: %v", err))
		return
	}
	a.mu.Lock()
	oldName := mc.Name
	mc.Name = name
	if mc.Hostname == "" || mc.Hostname == shortHostname(oldName) {
		mc.Hostname = shortHostname(name)
	}
	mode := canonicalNetworkName(mc.NetMode)
	a.mu.Unlock()
	a.refreshNetworkHosts(mode)
	a.recordEvent("container", "rename", mc.ID,
		map[string]string{"name": name, "oldName": oldName},
		fmt.Sprintf("контейнер переименован: %s → %s", oldName, name))
	w.WriteHeader(http.StatusNoContent)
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
	req.User = strings.TrimSpace(req.User)
	hostCfg := req.HostConfig
	if hostCfg == nil {
		hostCfg = &CreateHostConfig{}
	}
	scope := scopeFromContext(r)
	if !scope.admin {
		if err := a.authorizeGroupCreate(&req, hostCfg, scope); err != nil {
			forbidAPI(w, r, scope, err.Error())
			return
		}
	}
	if hostCfg.ShmSize < 0 {
		dockerError(w, http.StatusBadRequest, "ShmSize не может быть отрицательным")
		return
	}
	if hostCfg.Memory < 0 {
		dockerError(w, http.StatusBadRequest, "Memory не может быть отрицательным")
		return
	}
	if hostCfg.NanoCpus < 0 {
		dockerError(w, http.StatusBadRequest, "NanoCpus не может быть отрицательным")
		return
	}
	if hostCfg.NanoCpus > 0 && hostCfg.NanoCpus < 1_000_000 {
		dockerError(w, http.StatusBadRequest, "NanoCpus слишком мал")
		return
	}
	if err := validateExtraHosts(hostCfg.ExtraHosts); err != nil {
		dockerError(w, http.StatusBadRequest, err.Error())
		return
	}
	runOpts, err := normalizeRunOptions(&req, hostCfg)
	if err != nil {
		dockerError(w, http.StatusBadRequest, err.Error())
		return
	}
	mounts, err := parseMounts(hostCfg.Binds, hostCfg.Mounts)
	if err != nil {
		dockerError(w, http.StatusBadRequest, err.Error())
		return
	}
	if !scope.admin {
		if err := authorizeGroupMounts(mounts); err != nil {
			forbidAPI(w, r, scope, err.Error())
			return
		}
		// Сеть задаёт группа вызывающего: только своя сеть, без host/none/bridge.
		hostCfg.NetworkMode = scope.group
		req.NetworkingConfig = nil
	}
	if err := ensureMountDirs(mounts); err != nil {
		dockerError(w, http.StatusInternalServerError, err.Error())
		return
	}
	restartPolicy := RestartPolicySpec{Name: "no"}
	if hostCfg.RestartPolicy != nil {
		restartPolicy, err = normalizeRestartPolicy(hostCfg.RestartPolicy.Name, hostCfg.RestartPolicy.MaximumRetryCount)
		if err != nil {
			dockerError(w, http.StatusBadRequest, err.Error())
			return
		}
	}
	logConfig := normalizeLogConfig(hostCfg.LogConfig)
	name := strings.TrimSpace(r.URL.Query().Get("name"))
	if name == "" {
		name = configContainerPrefix + randomHex(3)
	}
	if !validContainerName(name) {
		dockerError(w, http.StatusBadRequest, "недопустимое имя контейнера")
		return
	}
	imageName, imageDigest, err := a.findImageInfo(req.Image)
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
	imageDefaults, _ := a.imageDefaults(image)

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
	a.ensureNetworkMapsLocked()
	mode := canonicalNetworkName(a.netMode)
	requested := strings.TrimSpace(hostCfg.NetworkMode)
	if (requested == "" || strings.EqualFold(requested, "default")) && req.NetworkingConfig != nil &&
		len(req.NetworkingConfig.EndpointsConfig) > 0 {
		if len(req.NetworkingConfig.EndpointsConfig) > 1 {
			a.netMu.Unlock()
			dockerError(w, http.StatusBadRequest, "поддерживается одна сеть/группа на контейнер")
			return
		}
		for name := range req.NetworkingConfig.EndpointsConfig {
			requested = name
		}
	}
	if requested != "" && !strings.EqualFold(requested, "default") {
		switch strings.ToLower(requested) {
		case "host":
			mode = "host"
		case "none":
			mode = "none"
		case "bridge", strings.ToLower(bridgeName):
			mode = "bridge"
		default:
			spec, rerr := a.resolveNetworkLocked(requested)
			if rerr != nil {
				a.netMu.Unlock()
				dockerError(w, http.StatusBadRequest, rerr.Error())
				return
			}
			mode = spec.Name
		}
	}
	a.netMu.Unlock()

	entrypoint := append([]string{}, imageDefaults.Entrypoint...)
	cmd := append([]string{}, imageDefaults.Cmd...)
	if len(req.Entrypoint) > 0 {
		entrypoint = append([]string{}, req.Entrypoint...)
		if len(req.Cmd) > 0 {
			cmd = append([]string{}, req.Cmd...)
		} else {
			cmd = nil
		}
	} else if len(req.Cmd) > 0 {
		cmd = append([]string{}, req.Cmd...)
	}
	hostname := runOpts.hostname
	if hostname == "" {
		hostname = shortHostname(name)
	}
	tty, openStdin := normalizeStdin(&req)
	env := mergeEnv([]string{"HOSTNAME=" + hostname}, append(imageDefaults.Env, req.Env...))
	workingDir := imageDefaults.WorkingDir
	if runOpts.workingDir != "" {
		workingDir = runOpts.workingDir
	}
	user := req.User
	if user == "" {
		user = imageDefaults.User
	}
	labels := map[string]string{}
	for key, value := range imageDefaults.Labels {
		labels[key] = value
	}
	for key, value := range req.Labels {
		labels[key] = value
	}

	// Проверка имени пользователя/группы не делается здесь: runc/passwd
	// разрешит его при запуске, как Docker.
	stateDirForContainer := filepath.Join(stateDir, "containers", id)
	if err := os.MkdirAll(stateDirForContainer, 0o755); err != nil {
		dockerError(w, http.StatusInternalServerError, err.Error())
		return
	}
	a.writeContainerFilesOptions(containerFileOptions{
		ID:         id,
		Name:       name,
		Hostname:   hostname,
		Mode:       mode,
		ExtraHosts: runOpts.extraHosts,
		DNS:        runOpts.dns,
		DNSSearch:  runOpts.dnsSearch,
		DNSOptions: runOpts.dnsOptions,
	})

	specOpts := []oci.SpecOpts{
		oci.WithDefaultSpecForPlatform("linux/arm64"),
		oci.WithDefaultUnixDevices,
		oci.WithImageConfigArgs(image, req.Cmd),
		oci.WithHostname(hostname),
		oci.WithEnv([]string{"HOSTNAME=" + hostname}),
		oci.WithMounts(append(containerMounts(id), ociMountsFor(mounts)...)),
	}
	specOpts = append(specOpts, runOptionsSpecOpts(runOpts)...)
	if len(req.Env) > 0 {
		// Env из запроса Docker дополняет образ и перекрывает совпадающие
		// ключи — как в docker create -e KEY=value.
		specOpts = append(specOpts, oci.WithEnv(req.Env))
	}
	if user != "" && req.User != "" {
		specOpts = append(specOpts, oci.WithUser(req.User))
	}
	if hostCfg.Privileged {
		specOpts = append(specOpts, privilegedSpecOpt())
	}
	if hostCfg.Memory > 0 || hostCfg.NanoCpus > 0 {
		memory := hostCfg.Memory
		nanoCpus := hostCfg.NanoCpus
		specOpts = append(specOpts, func(_ context.Context, _ oci.Client, _ *containers.Container, s *specs.Spec) error {
			if s.Linux == nil {
				s.Linux = &specs.Linux{}
			}
			if s.Linux.Resources == nil {
				s.Linux.Resources = &specs.LinuxResources{}
			}
			if memory > 0 {
				if s.Linux.Resources.Memory == nil {
					s.Linux.Resources.Memory = &specs.LinuxMemory{}
				}
				limit := memory
				s.Linux.Resources.Memory.Limit = &limit
			}
			if nanoCpus > 0 {
				if s.Linux.Resources.CPU == nil {
					s.Linux.Resources.CPU = &specs.LinuxCPU{}
				}
				period := uint64(100000)
				quota := nanoCpus / 10000
				s.Linux.Resources.CPU.Period = &period
				s.Linux.Resources.CPU.Quota = &quota
			}
			return nil
		})
	}
	if len(req.Entrypoint) > 0 {
		entry := req.Entrypoint
		cmdArg := req.Cmd
		specOpts = append(specOpts, func(_ context.Context, _ oci.Client, _ *containers.Container, s *specs.Spec) error {
			if s.Process == nil {
				s.Process = &specs.Process{}
			}
			s.Process.Args = append(append([]string{}, entry...), cmdArg...)
			return nil
		})
	}
	if req.Tty {
		specOpts = append(specOpts, func(_ context.Context, _ oci.Client, _ *containers.Container, s *specs.Spec) error {
			if s.Process == nil {
				s.Process = &specs.Process{}
			}
			s.Process.Terminal = true
			return nil
		})
	}
	if runOpts.initProcess {
		specOpts = append(specOpts, initSpecOpt())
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
	if hostCfg.ShmSize > 0 {
		specOpts = append(specOpts, oci.WithDevShmSize(shmSizeKB(req)))
	}
	if mode != "host" {
		specOpts = append(specOpts, oci.WithLinuxNamespace(specs.LinuxNamespace{
			Type: specs.NetworkNamespace,
			Path: "/run/netns/" + nsName,
		}))
	} else {
		specOpts = append(specOpts, oci.WithHostNamespace(specs.NetworkNamespace))
	}

	now := time.Now().Unix()
	mc := &managedContainer{
		ID:                id,
		Name:              name,
		ImageRef:          req.Image,
		ImageID:           imageDigest,
		Ports:             ports,
		RestartPolicy:     restartPolicy.Name,
		RestartMaxRetries: restartPolicy.MaximumRetryCount,
		Desired:           "created",
		NetMode:           mode,
		NetNS:             nsName,
		State:             "created",
		Created:           now,
		Cmd:               cmd,
		Entrypoint:        entrypoint,
		Env:               env,
		User:              user,
		WorkingDir:        workingDir,
		Labels:            labels,
		Mounts:            mounts,
		Binds:             append([]string{}, hostCfg.Binds...),
		ExtraHosts:        append([]string{}, runOpts.extraHosts...),
		DNS:               append([]string{}, runOpts.dns...),
		DNSSearch:         append([]string{}, runOpts.dnsSearch...),
		DNSOptions:        append([]string{}, runOpts.dnsOptions...),
		CapAdd:            append([]string{}, runOpts.capAdd...),
		CapDrop:           append([]string{}, runOpts.capDrop...),
		Devices:           append([]CreateDevice{}, runOpts.devices...),
		ReadonlyRootfs:    runOpts.readonlyRootfs,
		PidsLimit:         cloneInt64(runOpts.pidsLimit),
		Ulimits:           append([]CreateUlimit{}, runOpts.ulimits...),
		MemorySwap:        runOpts.memorySwap,
		CPUShares:         runOpts.cpuShares,
		StopSignal:        runOpts.stopSignal,
		StopSignalValue:   runOpts.stopSignalValue,
		StopTimeout:       cloneInt64(runOpts.stopTimeout),
		Healthcheck:       cloneHealthcheck(runOpts.healthcheck),
		InitProcess:       runOpts.initProcess,
		ExposedPorts:      clonePortSet(runOpts.exposedPorts),
		IpcMode:           runOpts.ipcMode,
		PidMode:           runOpts.pidMode,
		Memory:            hostCfg.Memory,
		NanoCpus:          hostCfg.NanoCpus,
		ShmSize:           hostCfg.ShmSize,
		Privileged:        hostCfg.Privileged,
		LogConfig:         logConfig,
		Hostname:          hostname,
		Tty:               tty,
		OpenStdin:         openStdin,
		AttachStdin:       req.AttachStdin,
		AttachStdout:      req.AttachStdout,
		AttachStderr:      req.AttachStderr,
	}
	cfg := mc.toConfig()
	labelsForContainerd := map[string]string{
		"stead.managed":     "1",
		"stead.name":        name,
		"stead.image":       req.Image,
		"stead.ports":       mustJSON(ports),
		"stead.created":     strconv.FormatInt(now, 10),
		"stead.desired":     "created",
		"stead.netns":       nsName,
		"stead.netmode":     mode,
		"stead.restart":     restartPolicy.Name,
		"stead.restart_max": strconv.Itoa(restartPolicy.MaximumRetryCount),
		"stead.config":      mustJSON(cfg),
	}

	var spec specs.Spec
	createOpts := []containerd.NewContainerOpts{
		containerd.WithImage(image),
		containerd.WithSnapshotter(snapshotter),
		containerd.WithNewSnapshot(id, image),
		containerd.WithRuntime("io.containerd.runc.v2", nil),
		containerd.WithImageConfigLabels(image),
		containerd.WithAdditionalContainerLabels(labelsForContainerd),
		containerd.WithSpec(&spec, specOpts...),
	}
	if _, err := a.client.NewContainer(a.ctx, id, createOpts...); err != nil {
		_ = os.RemoveAll(stateDirForContainer)
		dockerError(w, dockerStatusForError(err), fmt.Sprintf("создание контейнера: %v", err))
		return
	}
	a.mu.Lock()
	a.containers[id] = mc
	a.mu.Unlock()
	a.recordEvent("container", "create", id,
		map[string]string{"name": name, "image": req.Image},
		fmt.Sprintf("создан контейнер %s (%s)", name, req.Image))
	writeJSON(w, http.StatusCreated, map[string]any{"Id": id, "Warnings": []string{}})
}

func (a *Agent) handleStartContainer(w http.ResponseWriter, id string) {
	mc, err := a.resolveContainer(id)
	if err != nil {
		dockerError(w, dockerStatusForError(err), err.Error())
		return
	}
	a.resetRestartCount(mc)
	already, err := a.startContainer(mc)
	if err != nil {
		var conflict *portConflictError
		if errors.As(err, &conflict) {
			a.recordEvent("container", "error", mc.ID,
				map[string]string{"name": mc.Name, "image": mc.ImageRef},
				fmt.Sprintf("ошибка запуска %s: %s", mc.Name, conflict.Error()))
			dockerError(w, http.StatusConflict, conflict.Error())
			return
		}
		a.recordEvent("container", "error", mc.ID,
			map[string]string{"name": mc.Name, "image": mc.ImageRef},
			fmt.Sprintf("ошибка запуска %s: %v", mc.Name, err))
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
	a.mu.Lock()
	if mc.StopTimeout != nil {
		timeout = int(*mc.StopTimeout)
	}
	a.mu.Unlock()
	if raw := r.URL.Query().Get("t"); raw != "" {
		if parsed, perr := strconv.Atoi(raw); perr == nil && parsed >= 0 && parsed <= 300 {
			timeout = parsed
		}
	}
	if err := a.stopContainer(mc, time.Duration(timeout)*time.Second, setDesired); err != nil {
		a.recordEvent("container", "error", mc.ID,
			map[string]string{"name": mc.Name, "image": mc.ImageRef},
			fmt.Sprintf("ошибка остановки %s: %v", mc.Name, err))
		dockerError(w, http.StatusInternalServerError, fmt.Sprintf("остановка контейнера: %v", err))
		return
	}
	a.recordEvent("container", "stop", mc.ID,
		map[string]string{"name": mc.Name, "image": mc.ImageRef},
		fmt.Sprintf("остановлен контейнер %s", mc.Name))
	w.WriteHeader(http.StatusNoContent)
}

func (a *Agent) handleRemoveContainer(w http.ResponseWriter, id string, r *http.Request) {
	mc, err := a.resolveContainer(id)
	if err != nil {
		dockerError(w, dockerStatusForError(err), err.Error())
		return
	}
	force := r.URL.Query().Get("force") == "1" || strings.EqualFold(r.URL.Query().Get("force"), "true")
	removeVolumes := r.URL.Query().Get("v") == "1" || strings.EqualFold(r.URL.Query().Get("v"), "true")
	if mc.State == "running" && !force {
		dockerError(w, http.StatusConflict, "контейнер запущен; удалите с force=1")
		return
	}
	if mc.State == "running" {
		_ = a.stopContainer(mc, 5*time.Second, false)
	} else {
		a.cancelRestart(mc)
	}
	a.closeProxies(mc.ID)
	oldMode := canonicalNetworkName(mc.NetMode)
	container, err := a.client.LoadContainer(a.ctx, mc.ID)
	if err != nil {
		if errdefs.IsNotFound(err) {
			a.cleanupNetwork(mc)
			a.mu.Lock()
			delete(a.containers, mc.ID)
			a.mu.Unlock()
			a.refreshNetworkHosts(oldMode)
			a.recordEvent("container", "destroy", mc.ID,
				map[string]string{"name": mc.Name, "image": mc.ImageRef, "volumes": boolToLabel(removeVolumes)},
				fmt.Sprintf("удалён контейнер %s", mc.Name))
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
	a.refreshNetworkHosts(oldMode)
	if removeVolumes {
		a.removeContainerVolumes(mc)
	}
	_ = os.RemoveAll(filepath.Join(stateDir, "containers", mc.ID))
	a.recordEvent("container", "destroy", mc.ID,
		map[string]string{"name": mc.Name, "image": mc.ImageRef, "volumes": boolToLabel(removeVolumes)},
		fmt.Sprintf("удалён контейнер %s", mc.Name))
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
		{Destination: "/etc/resolv.conf", Type: "bind", Source: filepath.Join(dir, "resolv.conf"), Options: []string{"rbind", "ro"}},
	}
}

type imageDefaultsSpec struct {
	Cmd        []string
	Entrypoint []string
	Env        []string
	User       string
	WorkingDir string
	Labels     map[string]string
}

func (a *Agent) imageDefaults(image containerd.Image) (imageDefaultsSpec, error) {
	desc, err := image.Config(a.ctx)
	if err != nil {
		return imageDefaultsSpec{}, err
	}
	blob, err := content.ReadBlob(a.ctx, a.client.ContentStore(), desc)
	if err != nil {
		return imageDefaultsSpec{}, err
	}
	var img ocispec.Image
	if err := json.Unmarshal(blob, &img); err != nil {
		return imageDefaultsSpec{}, err
	}
	return imageDefaultsSpec{
		Cmd:        append([]string{}, img.Config.Cmd...),
		Entrypoint: append([]string{}, img.Config.Entrypoint...),
		Env:        append([]string{}, img.Config.Env...),
		User:       img.Config.User,
		WorkingDir: img.Config.WorkingDir,
		Labels:     img.Config.Labels,
	}, nil
}

func privilegedSpecOpt() oci.SpecOpts {
	caps := []string{
		"CAP_CHOWN", "CAP_DAC_OVERRIDE", "CAP_DAC_READ_SEARCH", "CAP_FOWNER", "CAP_FSETID",
		"CAP_KILL", "CAP_SETGID", "CAP_SETUID", "CAP_SETPCAP", "CAP_LINUX_IMMUTABLE",
		"CAP_NET_BIND_SERVICE", "CAP_NET_BROADCAST", "CAP_NET_ADMIN", "CAP_NET_RAW",
		"CAP_IPC_LOCK", "CAP_IPC_OWNER", "CAP_SYS_MODULE", "CAP_SYS_RAWIO", "CAP_SYS_CHROOT",
		"CAP_SYS_PTRACE", "CAP_SYS_PACCT", "CAP_SYS_ADMIN", "CAP_SYS_BOOT", "CAP_SYS_NICE",
		"CAP_SYS_RESOURCE", "CAP_SYS_TIME", "CAP_SYS_TTY_CONFIG", "CAP_MKNOD", "CAP_LEASE",
		"CAP_AUDIT_WRITE", "CAP_AUDIT_CONTROL", "CAP_SETFCAP", "CAP_MAC_OVERRIDE",
		"CAP_MAC_ADMIN", "CAP_SYSLOG", "CAP_WAKE_ALARM", "CAP_BLOCK_SUSPEND",
		"CAP_AUDIT_READ", "CAP_PERFMON", "CAP_BPF", "CAP_CHECKPOINT_RESTORE",
	}
	return func(_ context.Context, _ oci.Client, _ *containers.Container, s *specs.Spec) error {
		if s.Process == nil {
			s.Process = &specs.Process{}
		}
		if s.Process.Capabilities == nil {
			s.Process.Capabilities = &specs.LinuxCapabilities{}
		}
		s.Process.Capabilities.Bounding = append([]string{}, caps...)
		s.Process.Capabilities.Effective = append([]string{}, caps...)
		s.Process.Capabilities.Inheritable = append([]string{}, caps...)
		s.Process.Capabilities.Permitted = append([]string{}, caps...)
		s.Process.Capabilities.Ambient = append([]string{}, caps...)
		s.Process.NoNewPrivileges = false
		if s.Linux != nil {
			s.Linux.MaskedPaths = nil
			s.Linux.ReadonlyPaths = nil
			s.Linux.Seccomp = nil
		}
		return nil
	}
}

type containerFileOptions struct {
	ID         string
	Name       string
	Hostname   string
	Mode       string
	IP         string
	ExtraHosts []string
	DNS        []string
	DNSSearch  []string
	DNSOptions []string
	Peers      []hostPeer
}

func (a *Agent) writeContainerFiles(id, name, mode, ip string, extraHosts []string) {
	a.writeContainerFilesWithPeers(id, name, mode, ip, extraHosts, nil)
}

func (a *Agent) writeContainerFilesWithPeers(id, name, mode, ip string, extraHosts []string, peers []hostPeer) {
	a.writeContainerFilesOptions(containerFileOptions{
		ID:         id,
		Name:       name,
		Hostname:   shortHostname(name),
		Mode:       mode,
		IP:         ip,
		ExtraHosts: extraHosts,
		Peers:      peers,
	})
}

func (a *Agent) writeContainerFilesOptions(opts containerFileOptions) {
	dir := filepath.Join(stateDir, "containers", opts.ID)
	_ = os.MkdirAll(dir, 0o755)
	_ = os.WriteFile(filepath.Join(stateDir, "resolv.conf"), []byte("nameserver "+guestDNS+"\n"), 0o644)
	hostname := strings.TrimSpace(opts.Hostname)
	if hostname == "" {
		hostname = shortHostname(opts.Name)
	}
	_ = os.WriteFile(filepath.Join(dir, "hostname"), []byte(hostname+"\n"), 0o644)
	_ = os.WriteFile(filepath.Join(dir, "hosts"), []byte(hostsFileContentWithPeersAndHost(opts.Name, hostname, opts.IP, opts.ExtraHosts, opts.Peers)), 0o644)
	_ = os.WriteFile(filepath.Join(dir, "resolv.conf"), []byte(resolvConfContent(opts.DNS, opts.DNSSearch, opts.DNSOptions)), 0o644)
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
