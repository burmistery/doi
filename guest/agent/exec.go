package main

import (
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"syscall"

	containerd "github.com/containerd/containerd/v2/client"
	"github.com/containerd/containerd/v2/pkg/cio"
	"github.com/containerd/errdefs"
	specs "github.com/opencontainers/runtime-spec/specs-go"
)

// ---------- общие потоки выполнения ----------

// execSink — широковещательный приёмник вывода процесса: несколько
// подписчиков (HTTP-потоки) получают одни и те же байты. Медленный
// подписчик не тормозит процесс (буфер на подписчика).
type execSink struct {
	mu     sync.Mutex
	next   int
	subs   map[int]chan []byte
	closed bool
}

func newExecSink() *execSink {
	return &execSink{subs: make(map[int]chan []byte)}
}

func (s *execSink) Write(p []byte) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	data := append([]byte{}, p...)
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return len(p), nil
	}
	for _, ch := range s.subs {
		select {
		case ch <- data:
		default:
		}
	}
	return len(p), nil
}

func (s *execSink) subscribe() (int, <-chan []byte, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return 0, nil, false
	}
	s.next++
	id := s.next
	ch := make(chan []byte, 128)
	s.subs[id] = ch
	return id, ch, true
}

func (s *execSink) unsubscribe(id int) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if ch, ok := s.subs[id]; ok {
		delete(s.subs, id)
		close(ch)
	}
}

func (s *execSink) Close() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return
	}
	s.closed = true
	for id, ch := range s.subs {
		close(ch)
		delete(s.subs, id)
	}
}

// ---------- exec ----------

type execCreateRequest struct {
	AttachStdin  bool     `json:"AttachStdin"`
	AttachStdout bool     `json:"AttachStdout"`
	AttachStderr bool     `json:"AttachStderr"`
	Tty          bool     `json:"Tty"`
	Cmd          []string `json:"Cmd"`
	Env          []string `json:"Env"`
	WorkingDir   string   `json:"WorkingDir"`
	User         string   `json:"User"`
	Privileged   bool     `json:"Privileged"`
	ConsoleSize  [2]uint  `json:"ConsoleSize"`
	Detach       bool     `json:"Detach,omitempty"`
}

type execSession struct {
	ID          string
	ContainerID string
	Config      execCreateRequest
	Tty         bool
	Started     bool
	Running     bool
	ExitCode    int
	Pid         uint32
	Process     containerd.Process
	Sink        *execSink
	StdinR      *io.PipeReader
	StdinW      *io.PipeWriter
	Done        chan struct{}
	doneOnce    sync.Once
	Mu          sync.Mutex
	Rows        uint16
	Cols        uint16
}

func (a *Agent) handleExec(w http.ResponseWriter, r *http.Request) {
	rest := strings.TrimPrefix(r.URL.Path, "/exec/")
	parts := strings.SplitN(rest, "/", 2)
	id := parts[0]
	action := ""
	if len(parts) == 2 {
		action = strings.Trim(parts[1], "/")
	}
	switch {
	case action == "start" && r.Method == http.MethodPost:
		a.handleExecStart(w, r, id)
	case action == "resize" && r.Method == http.MethodPost:
		a.handleExecResize(w, r, id)
	case action == "input" && r.Method == http.MethodPost:
		a.handleExecInput(w, r, id)
	case action == "json" && r.Method == http.MethodGet:
		a.handleExecInspect(w, id)
	case action == "" || action == "kill" || action == "delete":
		if r.Method == http.MethodPost && action == "start" {
			a.handleExecStart(w, r, id)
			return
		}
		dockerError(w, http.StatusNotFound, "unknown exec endpoint")
	default:
		dockerError(w, http.StatusNotFound, "unknown exec endpoint")
	}
}

func (a *Agent) handleCreateExec(w http.ResponseWriter, r *http.Request, containerID string) {
	var req execCreateRequest
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		dockerError(w, http.StatusBadRequest, "неверный JSON: "+err.Error())
		return
	}
	mc, err := a.resolveContainer(containerID)
	if err != nil {
		dockerError(w, dockerStatusForError(err), err.Error())
		return
	}
	if len(req.Cmd) == 0 {
		req.Cmd = []string{"/bin/sh"}
	}
	if !req.AttachStdin && !req.AttachStdout && !req.AttachStderr && !req.Tty {
		req.AttachStdout = true
		req.AttachStderr = true
	}
	id := randomHex(32)
	sess := &execSession{
		ID:          id,
		ContainerID: mc.ID,
		Config:      req,
		Tty:         req.Tty,
		Sink:        newExecSink(),
		Done:        make(chan struct{}),
	}
	if req.Tty || req.AttachStdin {
		pr, pw := io.Pipe()
		sess.StdinR = pr
		sess.StdinW = pw
	}
	if req.ConsoleSize[1] > 0 && req.ConsoleSize[0] > 0 {
		sess.Rows = uint16(req.ConsoleSize[0])
		sess.Cols = uint16(req.ConsoleSize[1])
	}
	a.execMu.Lock()
	if a.execs == nil {
		a.execs = make(map[string]*execSession)
	}
	a.execs[id] = sess
	a.execMu.Unlock()
	writeJSON(w, http.StatusCreated, map[string]string{"Id": id})
}

func (a *Agent) lookupExec(id string) *execSession {
	a.execMu.Lock()
	defer a.execMu.Unlock()
	return a.execs[id]
}

func (a *Agent) startExecProcess(sess *execSession, stdin io.Reader, stdout, stderr io.Writer) error {
	mc, err := a.resolveContainer(sess.ContainerID)
	if err != nil {
		return err
	}
	a.mu.Lock()
	state := mc.State
	task := mc.Task
	mcEnv := append([]string{}, mc.Env...)
	mcCwd := mc.WorkingDir
	mcUser := mc.User
	a.mu.Unlock()
	if state != "running" || task == nil {
		return fmt.Errorf("%w: контейнер %s не запущен", errdefs.ErrConflict, mc.Name)
	}
	container, err := a.client.LoadContainer(a.ctx, mc.ID)
	if err != nil {
		return fmt.Errorf("containerd: %w", err)
	}
	baseSpec, _ := container.Spec(a.ctx)
	_ = container
	var baseUser specs.User
	if baseSpec != nil && baseSpec.Process != nil {
		baseUser = baseSpec.Process.User
	}
	env := append([]string{}, mcEnv...)
	env = append(env, sess.Config.Env...)
	if sess.Tty {
		hasTerm := false
		for _, item := range env {
			if strings.HasPrefix(item, "TERM=") {
				hasTerm = true
				break
			}
		}
		if !hasTerm {
			env = append(env, "TERM=xterm-256color")
		}
	}
	cwd := execCwd(sess.Config.WorkingDir, mcCwd, baseSpec)
	user := baseUser
	userSpec := strings.TrimSpace(sess.Config.User)
	if userSpec == "" {
		userSpec = strings.TrimSpace(mcUser)
	}
	if userSpec != "" {
		if parts := strings.SplitN(userSpec, ":", 2); len(parts) > 0 {
			if uid, err := strconv.ParseUint(parts[0], 10, 32); err == nil {
				user.UID = uint32(uid)
				if len(parts) > 1 {
					if gid, gerr := strconv.ParseUint(parts[1], 10, 32); gerr == nil {
						user.GID = uint32(gid)
					}
				}
				user.AdditionalGids = nil
			}
		}
	}
	procSpec := &specs.Process{
		Args:         append([]string{}, sess.Config.Cmd...),
		Env:          env,
		Cwd:          cwd,
		Terminal:     sess.Tty,
		User:         user,
		Capabilities: baseCapabilities(baseSpec),
	}
	sess.Mu.Lock()
	rows, cols := sess.Rows, sess.Cols
	sess.Mu.Unlock()
	if rows > 0 && cols > 0 {
		procSpec.ConsoleSize = &specs.Box{Height: uint(rows), Width: uint(cols)}
	}
	opts := []cio.Opt{cio.WithStreams(stdin, stdout, stderr), cio.WithFIFODir("/run/containerd/fifo")}
	if sess.Tty {
		opts = append(opts, cio.WithTerminal)
	}
	ioCreate := cio.NewCreator(opts...)
	execID := "ex-" + sess.ID[:16]
	process, err := task.Exec(a.ctx, execID, procSpec, ioCreate)
	if err != nil {
		return fmt.Errorf("exec: %w", err)
	}
	statusC, err := process.Wait(a.ctx)
	if err != nil {
		_, _ = process.Delete(a.ctx)
		return fmt.Errorf("exec wait: %w", err)
	}
	if err := process.Start(a.ctx); err != nil {
		_, _ = process.Delete(a.ctx)
		return fmt.Errorf("exec start: %w", err)
	}
	sess.Mu.Lock()
	sess.Process = process
	sess.Started = true
	sess.Running = true
	sess.Pid = process.Pid()
	sess.Mu.Unlock()
	if rows > 0 && cols > 0 && sess.Tty {
		_ = process.Resize(a.ctx, uint32(cols), uint32(rows))
	}
	go a.waitExec(sess, process, statusC)
	return nil
}

// execCwd выбирает рабочий каталог для exec: явный из запроса, затем
// рабочий каталог контейнера, затем Cwd из его OCI-спеки и, наконец, "/".
//
// У официального nginx (как и у многих образов) WorkingDir в образе пустой,
// а в спеке контейнера Cwd="/" — без этого fallback runc получал пустой Cwd
// и падал с chdir: no such file or directory при запуске терминала.
func execCwd(requested, containerWorkingDir string, baseSpec *specs.Spec) string {
	cwd := strings.TrimSpace(requested)
	if cwd == "" {
		cwd = strings.TrimSpace(containerWorkingDir)
	}
	if cwd == "" && baseSpec != nil && baseSpec.Process != nil {
		cwd = strings.TrimSpace(baseSpec.Process.Cwd)
	}
	if cwd == "" {
		cwd = "/"
	}
	return cwd
}

// baseCapabilities отдаёт capabilities контейнера для exec-процесса, чтобы
// оболочка root внутри контейнера имела те же права, что и основной процесс.
func baseCapabilities(baseSpec *specs.Spec) *specs.LinuxCapabilities {
	if baseSpec == nil || baseSpec.Process == nil {
		return nil
	}
	caps := baseSpec.Process.Capabilities
	if caps == nil {
		return nil
	}
	return &specs.LinuxCapabilities{
		Bounding:    append([]string{}, caps.Bounding...),
		Effective:   append([]string{}, caps.Effective...),
		Inheritable: append([]string{}, caps.Inheritable...),
		Permitted:   append([]string{}, caps.Permitted...),
		Ambient:     append([]string{}, caps.Ambient...),
	}
}

func (a *Agent) waitExec(sess *execSession, process containerd.Process, statusC <-chan containerd.ExitStatus) {
	var exitCode int
	var waitErr error
	select {
	case status := <-statusC:
		exitCode = int(status.ExitCode())
		waitErr = status.Error()
	case <-a.ctx.Done():
		exitCode = 137
	}
	if waitErr != nil && exitCode == 0 {
		exitCode = 1
	}
	_, _ = process.Delete(a.ctx)
	sess.Mu.Lock()
	sess.Running = false
	sess.ExitCode = exitCode
	if sess.StdinW != nil {
		_ = sess.StdinW.Close()
	}
	sess.Mu.Unlock()
	sess.Sink.Close()
	sess.doneOnce.Do(func() { close(sess.Done) })
}

func (a *Agent) killExec(sess *execSession) {
	sess.Mu.Lock()
	process := sess.Process
	running := sess.Running
	sess.Mu.Unlock()
	if process != nil && running {
		_ = process.Kill(a.ctx, syscall.SIGKILL)
	}
}

func (a *Agent) handleExecStart(w http.ResponseWriter, r *http.Request, id string) {
	sess := a.lookupExec(id)
	if sess == nil {
		dockerError(w, http.StatusNotFound, "exec "+id+" не найден")
		return
	}
	sess.Mu.Lock()
	if sess.Started {
		sess.Mu.Unlock()
		dockerError(w, http.StatusConflict, "exec уже запущен")
		return
	}
	sess.Mu.Unlock()
	var startReq struct {
		Detach      bool    `json:"Detach"`
		Tty         bool    `json:"Tty"`
		ConsoleSize [2]uint `json:"ConsoleSize"`
	}
	if r.Body != nil {
		body, _ := io.ReadAll(io.LimitReader(r.Body, 1<<20))
		if len(strings.TrimSpace(string(body))) > 0 {
			_ = json.Unmarshal(body, &startReq)
		}
	}
	if startReq.ConsoleSize[1] > 0 && startReq.ConsoleSize[0] > 0 {
		sess.Mu.Lock()
		sess.Rows = uint16(startReq.ConsoleSize[0])
		sess.Cols = uint16(startReq.ConsoleSize[1])
		sess.Mu.Unlock()
	}

	// 1. Docker CLI / Portainer: hijack-соединение с raw-stream кадрированием.
	if strings.Contains(strings.ToLower(r.Header.Get("Upgrade")), "tcp") {
		a.execHijack(w, r, sess)
		return
	}
	// 2. Detach: запустить и сразу ответить.
	if startReq.Detach {
		if err := a.startExecProcess(sess, nil, io.Discard, io.Discard); err != nil {
			dockerError(w, dockerStatusForError(err), err.Error())
			return
		}
		w.WriteHeader(http.StatusOK)
		return
	}
	// 3. Stead-поток: обычный chunked HTTP-ответ, ввод через /exec/<id>/input.
	subID, chunks, ok := sess.Sink.subscribe()
	if !ok {
		dockerError(w, http.StatusConflict, "поток вывода exec уже закрыт")
		return
	}
	defer sess.Sink.unsubscribe(subID)
	if err := a.startExecProcess(sess, sess.StdinR, sess.Sink, sess.Sink); err != nil {
		sess.Mu.Lock()
		if sess.StdinW != nil {
			_ = sess.StdinW.Close()
		}
		sess.Mu.Unlock()
		dockerError(w, dockerStatusForError(err), err.Error())
		return
	}
	w.Header().Set("Content-Type", "application/vnd.stead.exec-stream")
	w.Header().Set("Cache-Control", "no-cache")
	w.Header().Set("X-Stead-Exec-ID", sess.ID)
	w.WriteHeader(http.StatusOK)
	flusher, _ := w.(http.Flusher)
	ctx := r.Context()
	for {
		select {
		case data, open := <-chunks:
			if !open {
				return
			}
			if _, err := w.Write(data); err != nil {
				a.killExec(sess)
				return
			}
			if flusher != nil {
				flusher.Flush()
			}
		case <-ctx.Done():
			a.killExec(sess)
			return
		case <-sess.Done:
			// Дождаться остатка буфера.
			for {
				select {
				case data, open := <-chunks:
					if !open {
						return
					}
					if _, err := w.Write(data); err != nil {
						return
					}
					if flusher != nil {
						flusher.Flush()
					}
				default:
					return
				}
			}
		}
	}
}

type dockerStreamWriter struct {
	conn   net.Conn
	mu     *sync.Mutex
	stream byte
	tty    bool
}

func (w *dockerStreamWriter) Write(p []byte) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.tty {
		_, err := w.conn.Write(p)
		return len(p), err
	}
	header := make([]byte, 8)
	header[0] = w.stream
	binary.BigEndian.PutUint32(header[4:], uint32(len(p)))
	if _, err := w.conn.Write(header); err != nil {
		return 0, err
	}
	if _, err := w.conn.Write(p); err != nil {
		return 0, err
	}
	return len(p), nil
}

func (a *Agent) execHijack(w http.ResponseWriter, r *http.Request, sess *execSession) {
	hijacker, ok := w.(http.Hijacker)
	if !ok {
		dockerError(w, http.StatusInternalServerError, "hijack не поддерживается")
		return
	}
	conn, buf, err := hijacker.Hijack()
	if err != nil {
		return
	}
	_, _ = buf.WriteString("HTTP/1.1 101 UPGRADED\r\nContent-Type: application/vnd.docker.raw-stream\r\nConnection: Upgrade\r\nUpgrade: tcp\r\n\r\n")
	_ = buf.Flush()
	var writeMu sync.Mutex
	stdout := &dockerStreamWriter{conn: conn, mu: &writeMu, stream: 1, tty: sess.Tty}
	stderr := &dockerStreamWriter{conn: conn, mu: &writeMu, stream: 2, tty: sess.Tty}
	var stdinR io.Reader
	if sess.Config.AttachStdin || sess.Config.Tty {
		stdinR = sess.StdinR
		sess.Mu.Lock()
		pw := sess.StdinW
		sess.Mu.Unlock()
		if pw != nil {
			go func() {
				_, _ = io.Copy(pw, conn)
				_ = pw.Close()
			}()
		}
	}
	if err := a.startExecProcess(sess, stdinR, stdout, stderr); err != nil {
		sess.Mu.Lock()
		if sess.StdinW != nil {
			_ = sess.StdinW.Close()
		}
		sess.Mu.Unlock()
		_, _ = conn.Write([]byte(err.Error() + "\n"))
		_ = conn.Close()
		return
	}
	go func() {
		<-sess.Done
		_ = conn.Close()
	}()
}

func (a *Agent) handleExecInput(w http.ResponseWriter, r *http.Request, id string) {
	sess := a.lookupExec(id)
	if sess == nil {
		dockerError(w, http.StatusNotFound, "exec "+id+" не найден")
		return
	}
	sess.Mu.Lock()
	stdinW := sess.StdinW
	sess.Mu.Unlock()
	if stdinW == nil {
		dockerError(w, http.StatusBadRequest, "у exec нет stdin (создайте с AttachStdin/Tty)")
		return
	}
	data, err := io.ReadAll(io.LimitReader(r.Body, 1<<20))
	if err != nil {
		dockerError(w, http.StatusBadRequest, err.Error())
		return
	}
	if len(data) > 0 {
		if _, err := stdinW.Write(data); err != nil {
			dockerError(w, http.StatusConflict, "поток ввода exec закрыт")
			return
		}
	}
	w.WriteHeader(http.StatusNoContent)
}

func (a *Agent) handleExecResize(w http.ResponseWriter, r *http.Request, id string) {
	sess := a.lookupExec(id)
	if sess == nil {
		dockerError(w, http.StatusNotFound, "exec "+id+" не найден")
		return
	}
	h, wd := parseConsoleSize(r)
	if h == 0 || wd == 0 {
		var body struct {
			Height uint16 `json:"Height"`
			Width  uint16 `json:"Width"`
			Rows   uint16 `json:"rows"`
			Cols   uint16 `json:"cols"`
		}
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<16)).Decode(&body); err == nil {
			if body.Height > 0 {
				h = body.Height
			}
			if body.Width > 0 {
				wd = body.Width
			}
			if body.Rows > 0 {
				h = body.Rows
			}
			if body.Cols > 0 {
				wd = body.Cols
			}
		}
	}
	if h == 0 || wd == 0 {
		dockerError(w, http.StatusBadRequest, "нужны размеры h и w (или Height/Width)")
		return
	}
	sess.Mu.Lock()
	sess.Rows, sess.Cols = h, wd
	process := sess.Process
	running := sess.Running
	sess.Mu.Unlock()
	if running && process != nil && sess.Tty {
		if err := process.Resize(a.ctx, uint32(wd), uint32(h)); err != nil {
			log.Printf("exec resize %s: %v", id, err)
		}
	}
	w.WriteHeader(http.StatusOK)
}

func parseConsoleSize(r *http.Request) (uint16, uint16) {
	q := r.URL.Query()
	parse := func(key string) uint16 {
		value, _ := strconv.Atoi(strings.TrimSpace(q.Get(key)))
		if value <= 0 || value > 4096 {
			return 0
		}
		return uint16(value)
	}
	return parse("h"), parse("w")
}

func (a *Agent) handleExecInspect(w http.ResponseWriter, id string) {
	sess := a.lookupExec(id)
	if sess == nil {
		dockerError(w, http.StatusNotFound, "exec "+id+" не найден")
		return
	}
	sess.Mu.Lock()
	defer sess.Mu.Unlock()
	writeJSON(w, http.StatusOK, map[string]any{
		"ID":          sess.ID,
		"Running":     sess.Running,
		"ExitCode":    sess.ExitCode,
		"ContainerID": sess.ContainerID,
		"Pid":         sess.Pid,
		"OpenStdin":   sess.Config.AttachStdin,
		"OpenStderr":  sess.Config.AttachStderr,
		"OpenStdout":  sess.Config.AttachStdout,
		"CanRemove":   !sess.Running,
		"DetachKeys":  "",
		"ProcessConfig": map[string]any{
			"privileged": sess.Config.Privileged,
			"user":       sess.Config.User,
			"tty":        sess.Tty,
			"entrypoint": firstOrEmpty(sess.Config.Cmd),
			"arguments":  restOrEmpty(sess.Config.Cmd),
		},
	})
}

func firstOrEmpty(items []string) string {
	if len(items) == 0 {
		return ""
	}
	return items[0]
}

func restOrEmpty(items []string) []string {
	if len(items) == 0 {
		return []string{}
	}
	return items[1:]
}

func (a *Agent) cleanupExecsForContainer(id string) {
	a.execMu.Lock()
	var sessions []*execSession
	for _, sess := range a.execs {
		if sess.ContainerID == id {
			sessions = append(sessions, sess)
		}
	}
	a.execMu.Unlock()
	for _, sess := range sessions {
		a.killExec(sess)
	}
}

// ---------- attach к контейнеру ----------

type containerOutputWriter struct {
	a   *Agent
	id  string
	log io.Writer
}

func (w *containerOutputWriter) Write(p []byte) (int, error) {
	n, err := w.log.Write(p)
	w.a.broadcastContainerOutput(w.id, p)
	return n, err
}

func (a *Agent) broadcastContainerOutput(id string, p []byte) {
	if len(p) == 0 {
		return
	}
	a.attachMu.Lock()
	subs := a.attachSubs[id]
	chans := make([]chan []byte, 0, len(subs))
	for _, ch := range subs {
		chans = append(chans, ch)
	}
	a.attachMu.Unlock()
	if len(chans) == 0 {
		return
	}
	data := append([]byte{}, p...)
	for _, ch := range chans {
		select {
		case ch <- data:
		default:
		}
	}
}

func (a *Agent) subscribeAttach(id string) (int, chan []byte) {
	a.attachMu.Lock()
	defer a.attachMu.Unlock()
	if a.attachSubs == nil {
		a.attachSubs = make(map[string]map[int]chan []byte)
	}
	if a.attachSubs[id] == nil {
		a.attachSubs[id] = make(map[int]chan []byte)
	}
	a.attachNext++
	sub := a.attachNext
	ch := make(chan []byte, 128)
	a.attachSubs[id][sub] = ch
	return sub, ch
}

func (a *Agent) unsubscribeAttach(id string, sub int) {
	a.attachMu.Lock()
	defer a.attachMu.Unlock()
	if subs := a.attachSubs[id]; subs != nil {
		if ch, ok := subs[sub]; ok {
			delete(subs, sub)
			close(ch)
		}
		if len(subs) == 0 {
			delete(a.attachSubs, id)
		}
	}
}

func (a *Agent) closeAttachSubscribers(id string) {
	a.attachMu.Lock()
	defer a.attachMu.Unlock()
	for _, ch := range a.attachSubs[id] {
		close(ch)
	}
	delete(a.attachSubs, id)
}

func (a *Agent) storeContainerStdin(id string, writer *io.PipeWriter) {
	a.attachMu.Lock()
	defer a.attachMu.Unlock()
	if a.attachStdin == nil {
		a.attachStdin = make(map[string]*io.PipeWriter)
	}
	if writer == nil {
		delete(a.attachStdin, id)
	} else {
		a.attachStdin[id] = writer
	}
}

func (a *Agent) writeContainerStdin(id string, data []byte) error {
	a.attachMu.Lock()
	writer := a.attachStdin[id]
	a.attachMu.Unlock()
	if writer == nil {
		return errors.New("у контейнера нет stdin (создайте с AttachStdin/OpenStdin/Tty)")
	}
	_, err := writer.Write(data)
	return err
}

func (a *Agent) handleContainerAttach(w http.ResponseWriter, r *http.Request, id string) {
	mc, err := a.resolveContainer(id)
	if err != nil {
		dockerError(w, dockerStatusForError(err), err.Error())
		return
	}
	if r.Method != http.MethodPost {
		dockerError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	query := r.URL.Query()
	has := func(name string) bool {
		value := strings.ToLower(strings.TrimSpace(query.Get(name)))
		return value == "1" || value == "true"
	}
	_ = has("stream")
	logs := has("logs")
	stdin := has("stdin")
	stdout := has("stdout")
	stderr := has("stderr")
	if !stdout && !stderr && !stdin && !logs {
		stdout, stderr, stdin = true, true, true
	}
	rows, cols := parseConsoleSize(r)

	if strings.Contains(strings.ToLower(r.Header.Get("Upgrade")), "tcp") {
		hijacker, ok := w.(http.Hijacker)
		if !ok {
			dockerError(w, http.StatusInternalServerError, "hijack не поддерживается")
			return
		}
		conn, buf, herr := hijacker.Hijack()
		if herr != nil {
			return
		}
		_, _ = buf.WriteString("HTTP/1.1 101 UPGRADED\r\nContent-Type: application/vnd.docker.raw-stream\r\nConnection: Upgrade\r\nUpgrade: tcp\r\n\r\n")
		_ = buf.Flush()
		var mu sync.Mutex
		subID, ch := a.subscribeAttach(mc.ID)
		done := make(chan struct{})
		go func() {
			for data := range ch {
				if _, werr := conn.Write(data); werr != nil {
					break
				}
			}
			close(done)
		}()
		if stdin {
			go func() {
				reader := io.LimitReader(conn, 1<<20)
				buf := make([]byte, 4096)
				for {
					n, rerr := reader.Read(buf)
					if n > 0 {
						_ = a.writeContainerStdin(mc.ID, buf[:n])
					}
					if rerr != nil {
						return
					}
				}
			}()
		}
		if rows > 0 && cols > 0 {
			a.resizeContainerTTY(mc, rows, cols)
		}
		select {
		case <-r.Context().Done():
		case <-done:
		}
		a.unsubscribeAttach(mc.ID, subID)
		_ = mu
		_ = conn.Close()
		return
	}

	// Stead-поток: chunked HTTP; ввод через POST /containers/<id>/attach/input.
	_ = logs
	subID, ch := a.subscribeAttach(mc.ID)
	defer a.unsubscribeAttach(mc.ID, subID)
	if rows > 0 && cols > 0 {
		a.resizeContainerTTY(mc, rows, cols)
	}
	w.Header().Set("Content-Type", "application/vnd.stead.attach-stream")
	w.Header().Set("Cache-Control", "no-cache")
	w.WriteHeader(http.StatusOK)
	flusher, _ := w.(http.Flusher)
	ctx := r.Context()
	for {
		select {
		case data, open := <-ch:
			if !open {
				return
			}
			if _, werr := w.Write(data); werr != nil {
				return
			}
			if flusher != nil {
				flusher.Flush()
			}
		case <-ctx.Done():
			return
		}
	}
}

func (a *Agent) handleContainerAttachInput(w http.ResponseWriter, r *http.Request, id string) {
	mc, err := a.resolveContainer(id)
	if err != nil {
		dockerError(w, dockerStatusForError(err), err.Error())
		return
	}
	data, rerr := io.ReadAll(io.LimitReader(r.Body, 1<<20))
	if rerr != nil {
		dockerError(w, http.StatusBadRequest, rerr.Error())
		return
	}
	if len(data) > 0 {
		if err := a.writeContainerStdin(mc.ID, data); err != nil {
			dockerError(w, http.StatusBadRequest, err.Error())
			return
		}
	}
	w.WriteHeader(http.StatusNoContent)
}

func (a *Agent) resizeContainerTTY(mc *managedContainer, rows, cols uint16) {
	a.mu.Lock()
	task := mc.Task
	a.mu.Unlock()
	if task == nil || !mc.Tty {
		return
	}
	if err := task.Resize(a.ctx, uint32(cols), uint32(rows)); err != nil {
		log.Printf("resize %s: %v", mc.Name, err)
	}
}

func (a *Agent) handleContainerResize(w http.ResponseWriter, r *http.Request, id string) {
	mc, err := a.resolveContainer(id)
	if err != nil {
		dockerError(w, dockerStatusForError(err), err.Error())
		return
	}
	rows, cols := parseConsoleSize(r)
	if rows == 0 || cols == 0 {
		dockerError(w, http.StatusBadRequest, "нужны размеры h и w")
		return
	}
	a.resizeContainerTTY(mc, rows, cols)
	w.WriteHeader(http.StatusOK)
}

func (a *Agent) cleanupContainerIO(id string) {
	a.attachMu.Lock()
	if writer := a.attachStdin[id]; writer != nil {
		_ = writer.Close()
		delete(a.attachStdin, id)
	}
	for _, ch := range a.attachSubs[id] {
		close(ch)
	}
	delete(a.attachSubs, id)
	a.attachMu.Unlock()
	a.cleanupExecsForContainer(id)
}
