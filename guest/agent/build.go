package main

import (
	"archive/tar"
	"bufio"
	"bytes"
	"compress/gzip"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	containerd "github.com/containerd/containerd/v2/client"
	"github.com/containerd/containerd/v2/core/containers"
	"github.com/containerd/containerd/v2/core/content"
	"github.com/containerd/containerd/v2/core/diff"
	"github.com/containerd/containerd/v2/core/images"
	"github.com/containerd/containerd/v2/core/mount"
	"github.com/containerd/containerd/v2/pkg/cio"
	"github.com/containerd/containerd/v2/pkg/oci"
	"github.com/containerd/containerd/v2/pkg/rootfs"
	"github.com/containerd/errdefs"
	"github.com/containerd/typeurl/v2"
	"github.com/opencontainers/go-digest"
	specsgo "github.com/opencontainers/image-spec/specs-go"
	ocispec "github.com/opencontainers/image-spec/specs-go/v1"
	specs "github.com/opencontainers/runtime-spec/specs-go"
)

const (
	maxBuildContextBytes = 256 << 20
	maxBuildFileBytes    = 64 << 20
	maxBuildFiles        = 4096
	buildStepTimeout     = 15 * time.Minute
)

type dockerInstruction struct {
	Op   string
	Args string
	Line int
}

type buildState struct {
	id         string
	tags       []string
	baseInfo   images.Image
	baseConfig ocispec.Image
	baseLayers []ocispec.Descriptor
	container  containerd.Container
	image      containerd.Image
	env        map[string]string
	args       map[string]string
	workdir    string
	user       string
	cmd        []string
	entrypoint []string
	labels     map[string]string
	exposed    map[string]struct{}
	volumes    map[string]struct{}
	contextDir string
	mountDir   string
	ctx        context.Context
	progress   func(string)
}

func (a *Agent) handleBuild(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		dockerError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusOK)
	flusher, _ := w.(http.Flusher)
	var writeMu sync.Mutex
	writeLine := func(value any) {
		data, err := json.Marshal(value)
		if err != nil {
			return
		}
		writeMu.Lock()
		defer writeMu.Unlock()
		_, _ = w.Write(append(data, '\n'))
		if flusher != nil {
			flusher.Flush()
		}
	}
	progress := func(line string) {
		if !strings.HasSuffix(line, "\n") {
			line += "\n"
		}
		writeLine(map[string]string{"stream": line})
	}
	fail := func(message string) {
		writeLine(map[string]any{
			"errorDetail": map[string]string{"message": message},
			"error":       message,
		})
	}
	query := r.URL.Query()
	dockerfileName := strings.TrimSpace(query.Get("dockerfile"))
	if dockerfileName == "" {
		dockerfileName = "Dockerfile"
	}
	tags := []string{}
	for _, raw := range append(query["t"], query["tag"]...) {
		for _, part := range strings.Split(raw, ",") {
			if trimmed := strings.TrimSpace(part); trimmed != "" {
				tags = append(tags, trimmed)
			}
		}
	}
	if len(tags) == 0 {
		fail("не указан тег образа (t=...)")
		return
	}
	buildargs := map[string]string{}
	if raw := strings.TrimSpace(query.Get("buildargs")); raw != "" {
		if err := json.Unmarshal([]byte(raw), &buildargs); err != nil {
			fail("неверный buildargs: " + err.Error())
			return
		}
	}
	buildDir, err := os.MkdirTemp("", "stead-build-*")
	if err != nil {
		fail(err.Error())
		return
	}
	defer os.RemoveAll(buildDir)
	contextDir := filepath.Join(buildDir, "context")
	if err := os.MkdirAll(contextDir, 0o755); err != nil {
		fail(err.Error())
		return
	}
	body := r.Body
	var reader io.Reader = body
	buffered := bufio.NewReader(body)
	head, _ := buffered.Peek(2)
	if len(head) == 2 && head[0] == 0x1f && head[1] == 0x8b {
		gz, gerr := gzip.NewReader(buffered)
		if gerr != nil {
			fail("контекст gzip: " + gerr.Error())
			return
		}
		defer gz.Close()
		reader = gz
	} else {
		reader = buffered
	}
	if err := extractBuildContext(reader, contextDir); err != nil {
		fail(err.Error())
		return
	}
	dockerfilePath := filepath.Join(contextDir, dockerfileName)
	data, err := os.ReadFile(dockerfilePath)
	if err != nil {
		fail(fmt.Sprintf("Dockerfile %q не найден в контексте: %v", dockerfileName, err))
		return
	}
	instructions, err := parseDockerfile(string(data))
	if err != nil {
		fail(err.Error())
		return
	}
	if err := validateInstructions(instructions); err != nil {
		fail(err.Error())
		return
	}
	normalizedTags := make([]string, 0, len(tags))
	for _, tag := range tags {
		normalized := normalizeImageRef(tag)
		if normalized == "" {
			fail(fmt.Sprintf("недопустимый тег образа %q", tag))
			return
		}
		normalizedTags = append(normalizedTags, normalized)
	}
	state := &buildState{
		tags:       normalizedTags,
		contextDir: contextDir,
		mountDir:   filepath.Join(buildDir, "mnt"),
		env:        map[string]string{},
		args:       map[string]string{},
		labels:     map[string]string{},
		exposed:    map[string]struct{}{},
		volumes:    map[string]struct{}{},
		ctx:        r.Context(),
		progress:   progress,
	}
	for key, value := range buildargs {
		state.args[key] = value
	}
	if err := os.MkdirAll(state.mountDir, 0o755); err != nil {
		fail(err.Error())
		return
	}
	imageID, buildErr := a.runBuild(state, instructions)
	if buildErr != nil {
		fail(buildErr.Error())
		return
	}
	progress(fmt.Sprintf("Successfully built %s", strings.TrimPrefix(imageID, "sha256:")))
	for _, tag := range state.tags {
		progress(fmt.Sprintf("Successfully tagged %s", displayImageRef(tag)))
	}
	writeLine(map[string]any{"aux": map[string]string{"ID": imageID}, "status": "done", "id": imageID})
}

func extractBuildContext(reader io.Reader, dest string) error {
	tr := tar.NewReader(reader)
	var total int64
	count := 0
	for {
		header, err := tr.Next()
		if err == io.EOF {
			return nil
		}
		if err != nil {
			return fmt.Errorf("контекст сборки (tar): %w", err)
		}
		count++
		if count > maxBuildFiles {
			return fmt.Errorf("в контексте слишком много файлов (лимит %d)", maxBuildFiles)
		}
		clean := filepath.Clean(header.Name)
		if clean == "." || clean == "" {
			continue
		}
		if filepath.IsAbs(clean) || clean == ".." || strings.HasPrefix(clean, ".."+string(filepath.Separator)) {
			return fmt.Errorf("недопустимый путь в контексте: %q", header.Name)
		}
		target := filepath.Join(dest, clean)
		switch header.Typeflag {
		case tar.TypeDir:
			if err := os.MkdirAll(target, 0o755); err != nil {
				return err
			}
		case tar.TypeReg:
			if header.Size > maxBuildFileBytes {
				return fmt.Errorf("файл %s больше лимита %d МБ", header.Name, maxBuildFileBytes>>20)
			}
			total += header.Size
			if total > maxBuildContextBytes {
				return fmt.Errorf("контекст сборки больше лимита %d МБ", maxBuildContextBytes>>20)
			}
			if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
				return err
			}
			mode := os.FileMode(header.Mode) & 0o777
			if mode == 0 {
				mode = 0o644
			}
			file, err := os.OpenFile(target, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, mode)
			if err != nil {
				return err
			}
			if _, err := io.CopyN(file, tr, header.Size); err != nil {
				_ = file.Close()
				return err
			}
			_ = file.Close()
		case tar.TypeSymlink:
			if strings.HasPrefix(header.Linkname, "/") || strings.Contains(header.Linkname, "..") {
				return fmt.Errorf("симлинк %s вне контекста запрещён", header.Name)
			}
			_ = os.MkdirAll(filepath.Dir(target), 0o755)
			_ = os.Remove(target)
			if err := os.Symlink(header.Linkname, target); err != nil {
				return err
			}
		case tar.TypeRegA, tar.TypeXGlobalHeader, tar.TypeXHeader, tar.TypeGNULongName, tar.TypeGNULongLink:
			continue
		default:
			return fmt.Errorf("неподдерживаемый тип файла в контексте: %s", header.Name)
		}
	}
}

func parseDockerfile(text string) ([]dockerInstruction, error) {
	lines := strings.Split(strings.ReplaceAll(text, "\r\n", "\n"), "\n")
	var instructions []dockerInstruction
	var current strings.Builder
	startLine := 0
	flush := func() error {
		raw := strings.TrimSpace(current.String())
		line := startLine
		current.Reset()
		startLine = 0
		if raw == "" {
			return nil
		}
		fields := strings.Fields(raw)
		if len(fields) == 0 {
			return nil
		}
		op := strings.ToUpper(fields[0])
		args := strings.TrimSpace(raw[len(fields[0]):])
		instructions = append(instructions, dockerInstruction{Op: op, Args: args, Line: line})
		return nil
	}
	for index, rawLine := range lines {
		trimmed := strings.TrimSpace(rawLine)
		if current.Len() == 0 {
			if trimmed == "" || strings.HasPrefix(trimmed, "#") {
				continue
			}
			startLine = index + 1
		} else if strings.HasPrefix(trimmed, "#") {
			continue
		}
		if strings.HasSuffix(trimmed, "\\") {
			part := strings.TrimSuffix(trimmed, "\\")
			current.WriteString(part)
			if !strings.HasSuffix(part, " ") && !strings.HasSuffix(part, "\t") {
				current.WriteString(" ")
			}
			continue
		}
		current.WriteString(trimmed)
		if err := flush(); err != nil {
			return nil, err
		}
	}
	if err := flush(); err != nil {
		return nil, err
	}
	return instructions, nil
}

var supportedBuildOps = map[string]bool{
	"FROM": true, "ENV": true, "ARG": true, "WORKDIR": true, "COPY": true, "ADD": true,
	"RUN": true, "CMD": true, "ENTRYPOINT": true, "EXPOSE": true, "LABEL": true,
	"USER": true, "VOLUME": true,
}

func validateInstructions(instructions []dockerInstruction) error {
	if len(instructions) == 0 {
		return errors.New("Dockerfile пуст")
	}
	seenFrom := false
	for _, inst := range instructions {
		if !supportedBuildOps[inst.Op] {
			return fmt.Errorf("строка %d: инструкция %s не поддерживается сборщиком Stead", inst.Line, inst.Op)
		}
		if inst.Op == "FROM" {
			seenFrom = true
		} else if !seenFrom {
			return fmt.Errorf("строка %d: первая инструкция должна быть FROM", inst.Line)
		}
	}
	return nil
}

func expandBuildVars(text string, vars map[string]string) string {
	var out strings.Builder
	for i := 0; i < len(text); {
		if text[i] != '$' {
			out.WriteByte(text[i])
			i++
			continue
		}
		if i+1 < len(text) && text[i+1] == '{' {
			end := strings.IndexByte(text[i+2:], '}')
			if end >= 0 {
				name := text[i+2 : i+2+end]
				value := vars[name]
				if base := strings.SplitN(name, ":", 2); len(base) == 2 {
					value = vars[base[0]]
					if rest := strings.SplitN(base[1], "-", 2); len(rest) == 2 && value == "" {
						value = rest[1]
					}
				}
				out.WriteString(value)
				i += 2 + end + 1
				continue
			}
		}
		j := i + 1
		for j < len(text) && (isAlnum(text[j]) || text[j] == '_') {
			j++
		}
		if j == i+1 {
			out.WriteByte('$')
			i++
			continue
		}
		out.WriteString(vars[text[i+1:j]])
		i = j
	}
	return out.String()
}

func isAlnum(b byte) bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9')
}

func buildVarsFor(state *buildState) map[string]string {
	vars := make(map[string]string, len(state.env)+len(state.args))
	for k, v := range state.args {
		vars[k] = v
	}
	// Значения ENV перекрывают ARG.
	for k, v := range state.env {
		vars[k] = v
	}
	return vars
}

func (a *Agent) runBuild(state *buildState, instructions []dockerInstruction) (string, error) {
	defer func() {
		if state.container != nil {
			if task, err := state.container.Task(state.ctx, nil); err == nil {
				_, _ = task.Delete(state.ctx, containerd.WithProcessKill)
			}
			_ = state.container.Delete(state.ctx, containerd.WithSnapshotCleanup)
		}
	}()
	step := 0
	baseHandled := false
	for _, inst := range instructions {
		if state.ctx.Err() != nil {
			return "", state.ctx.Err()
		}
		if inst.Op == "ARG" {
			state.progress(fmt.Sprintf("Step %d: ARG %s", step+1, inst.Args))
			step++
			if err := applyArg(inst.Args, state); err != nil {
				return "", fmt.Errorf("строка %d: %w", inst.Line, err)
			}
			continue
		}
		state.progress(fmt.Sprintf("Step %d: %s %s", step+1, inst.Op, inst.Args))
		step++
		switch inst.Op {
		case "FROM":
			if baseHandled {
				return "", fmt.Errorf("строка %d: многоступенчатая сборка (несколько FROM) не поддерживается", inst.Line)
			}
			if err := a.buildFrom(state, inst); err != nil {
				return "", fmt.Errorf("строка %d: %w", inst.Line, err)
			}
			baseHandled = true
		case "ENV":
			if err := applyEnv(inst.Args, state); err != nil {
				return "", fmt.Errorf("строка %d: %w", inst.Line, err)
			}
		case "LABEL":
			if err := applyLabel(inst.Args, state); err != nil {
				return "", fmt.Errorf("строка %d: %w", inst.Line, err)
			}
		case "WORKDIR":
			dir := strings.TrimSpace(expandBuildVars(inst.Args, buildVarsFor(state)))
			if dir == "" {
				return "", fmt.Errorf("строка %d: пустой WORKDIR", inst.Line)
			}
			if !filepath.IsAbs(dir) {
				dir = filepath.Join(state.workdir, dir)
			}
			state.workdir = filepath.Clean(dir)
		case "USER":
			state.user = strings.TrimSpace(expandBuildVars(inst.Args, buildVarsFor(state)))
		case "CMD":
			cmd, err := parseCmdInstruction(inst.Args, state)
			if err != nil {
				return "", fmt.Errorf("строка %d: %w", inst.Line, err)
			}
			state.cmd = cmd
		case "ENTRYPOINT":
			cmd, err := parseCmdInstruction(inst.Args, state)
			if err != nil {
				return "", fmt.Errorf("строка %d: %w", inst.Line, err)
			}
			state.entrypoint = cmd
		case "EXPOSE":
			for _, token := range strings.Fields(expandBuildVars(inst.Args, buildVarsFor(state))) {
				if !strings.Contains(token, "/") {
					token += "/tcp"
				}
				state.exposed[token] = struct{}{}
			}
		case "VOLUME":
			for _, volume := range parseStringList(inst.Args) {
				state.volumes[volume] = struct{}{}
			}
		case "COPY", "ADD":
			if err := a.buildCopy(state, inst); err != nil {
				return "", fmt.Errorf("строка %d: %w", inst.Line, err)
			}
		case "RUN":
			if err := a.buildRunCommand(state, inst); err != nil {
				return "", fmt.Errorf("строка %d: %w", inst.Line, err)
			}
		}
	}
	if !baseHandled {
		return "", errors.New("в Dockerfile нет инструкции FROM")
	}
	return a.commitBuildImage(state)
}

func applyArg(args string, state *buildState) error {
	args = strings.TrimSpace(args)
	if args == "" {
		return errors.New("ARG без имени")
	}
	name := args
	value := ""
	if eq := strings.Index(args, "="); eq >= 0 {
		name = strings.TrimSpace(args[:eq])
		value = strings.TrimSpace(args[eq+1:])
		value = strings.Trim(value, `"'`)
	}
	if name == "" {
		return errors.New("ARG без имени")
	}
	if buildValue, ok := state.args[name]; ok && buildValue != "" {
		return nil
	}
	state.args[name] = expandBuildVars(value, state.args)
	return nil
}

func parseKeyValues(args string) ([][2]string, error) {
	args = strings.TrimSpace(args)
	if args == "" {
		return nil, errors.New("пустое значение")
	}
	var pairs [][2]string
	// Современная форма KEY=VALUE (несколько пар в одной строке).
	if strings.Contains(args, "=") {
		fields := splitShellWords(args)
		if len(fields) > 0 {
			allHaveEq := true
			for _, field := range fields {
				if !strings.Contains(field, "=") {
					allHaveEq = false
					break
				}
			}
			if allHaveEq {
				for _, field := range fields {
					eq := strings.Index(field, "=")
					key := strings.TrimSpace(field[:eq])
					value := strings.Trim(field[eq+1:], `"'`)
					if key != "" {
						pairs = append(pairs, [2]string{key, value})
					}
				}
				return pairs, nil
			}
		}
	}
	// Старая форма KEY value with spaces.
	fields := strings.Fields(args)
	if len(fields) < 2 {
		return nil, fmt.Errorf("ожидается KEY=value или KEY value: %q", args)
	}
	key := fields[0]
	if eq := strings.Index(key, "="); eq > 0 {
		key = key[:eq]
	}
	value := strings.TrimSpace(args[len(fields[0]):])
	value = strings.Trim(value, `"'`)
	return [][2]string{{key, value}}, nil
}

func splitShellWords(raw string) []string {
	var words []string
	var current strings.Builder
	var quote byte
	escaped := false
	flush := func() {
		if current.Len() > 0 {
			words = append(words, current.String())
			current.Reset()
		}
	}
	for i := 0; i < len(raw); i++ {
		ch := raw[i]
		if escaped {
			current.WriteByte(ch)
			escaped = false
			continue
		}
		if ch == '\\' {
			escaped = true
			continue
		}
		if quote != 0 {
			if ch == quote {
				quote = 0
			} else {
				current.WriteByte(ch)
			}
			continue
		}
		if ch == '"' || ch == '\'' {
			quote = ch
			continue
		}
		if ch == ' ' || ch == '\t' {
			flush()
			continue
		}
		current.WriteByte(ch)
	}
	flush()
	return words
}

func applyEnv(args string, state *buildState) error {
	pairs, err := parseKeyValues(args)
	if err != nil {
		return fmt.Errorf("ENV: %w", err)
	}
	vars := buildVarsFor(state)
	for _, pair := range pairs {
		state.env[pair[0]] = expandBuildVars(pair[1], vars)
		vars[pair[0]] = state.env[pair[0]]
	}
	return nil
}

func applyLabel(args string, state *buildState) error {
	pairs, err := parseKeyValues(args)
	if err != nil {
		return fmt.Errorf("LABEL: %w", err)
	}
	vars := buildVarsFor(state)
	for _, pair := range pairs {
		state.labels[pair[0]] = expandBuildVars(pair[1], vars)
	}
	return nil
}

func parseCmdInstruction(args string, state *buildState) ([]string, error) {
	args = strings.TrimSpace(args)
	if args == "" {
		return nil, errors.New("пустая команда")
	}
	if strings.HasPrefix(args, "[") {
		var list []string
		if err := json.Unmarshal([]byte(args), &list); err != nil {
			return nil, fmt.Errorf("JSON-форма команды: %w", err)
		}
		return list, nil
	}
	expanded := expandBuildVars(args, buildVarsFor(state))
	return []string{"/bin/sh", "-c", expanded}, nil
}

func parseStringList(args string) []string {
	args = strings.TrimSpace(args)
	if strings.HasPrefix(args, "[") {
		var list []string
		if err := json.Unmarshal([]byte(args), &list); err == nil {
			return list
		}
	}
	return splitShellWords(args)
}

func (a *Agent) buildFrom(state *buildState, inst dockerInstruction) error {
	args := strings.TrimSpace(inst.Args)
	if strings.Contains(strings.ToUpper(args), " AS ") {
		return errors.New("многоступенчатая сборка (FROM ... AS ...) не поддерживается")
	}
	fields := splitShellWords(args)
	if len(fields) != 1 {
		return fmt.Errorf("FROM ожидает один локальный образ: %q", inst.Args)
	}
	ref := fields[0]
	info, err := a.findImageRecord(ref)
	if err != nil {
		return err
	}
	image := containerd.NewImage(a.client, info)
	unpacked, err := image.IsUnpacked(a.ctx, snapshotter)
	if err != nil {
		return fmt.Errorf("проверка образа: %w", err)
	}
	if !unpacked {
		return fmt.Errorf("образ %s не разложен в containerd на images.img", ref)
	}
	state.baseInfo = info
	state.image = image
	baseConfig, _, _, err := a.imageInspectConfig(image)
	if err != nil {
		return fmt.Errorf("конфигурация образа: %w", err)
	}
	state.baseConfig = baseConfig
	manifestBlob, err := readContentBlob(a, info.Target)
	if err != nil {
		return err
	}
	var manifest struct {
		Layers []ocispec.Descriptor `json:"layers"`
	}
	if err := json.Unmarshal(manifestBlob, &manifest); err != nil {
		return fmt.Errorf("манифест образа: %w", err)
	}
	state.baseLayers = manifest.Layers
	state.env = map[string]string{}
	for _, item := range baseConfig.Config.Env {
		if eq := strings.Index(item, "="); eq > 0 {
			state.env[item[:eq]] = item[eq+1:]
		}
	}
	state.workdir = baseConfig.Config.WorkingDir
	if state.workdir == "" {
		state.workdir = "/"
	}
	state.user = baseConfig.Config.User
	state.cmd = append([]string{}, baseConfig.Config.Cmd...)
	state.entrypoint = append([]string{}, baseConfig.Config.Entrypoint...)
	for k, v := range baseConfig.Config.Labels {
		state.labels[k] = v
	}
	for key := range baseConfig.Config.ExposedPorts {
		state.exposed[key] = struct{}{}
	}
	for key := range baseConfig.Config.Volumes {
		state.volumes[key] = struct{}{}
	}
	if err := os.MkdirAll(filepath.Join(stateDir, "resolv.conf"), 0o755); err != nil && !os.IsExist(err) {
		return err
	}
	_ = os.WriteFile(filepath.Join(stateDir, "resolv.conf"), []byte("nameserver "+guestDNS+"\n"), 0o644)
	state.id = "build-" + randomHex(16)
	mounts := []specs.Mount{
		{Destination: "/etc/resolv.conf", Type: "bind", Source: filepath.Join(stateDir, "resolv.conf"), Options: []string{"rbind", "ro"}},
	}
	specOpts := []oci.SpecOpts{
		oci.WithDefaultSpecForPlatform("linux/arm64"),
		oci.WithDefaultUnixDevices,
		oci.WithImageConfig(image),
		oci.WithHostNamespace(specs.NetworkNamespace),
		oci.WithMounts(mounts),
		removeRunTmpfsSpecOpt(),
		func(_ context.Context, _ oci.Client, _ *containers.Container, s *specs.Spec) error {
			if s.Process != nil {
				s.Process.Args = []string{"/bin/sh", "-c", "true"}
			}
			return nil
		},
	}
	var spec specs.Spec
	container, err := a.client.NewContainer(state.ctx, state.id,
		containerd.WithImage(image),
		containerd.WithSnapshotter(snapshotter),
		containerd.WithNewSnapshot(state.id, image),
		containerd.WithRuntime("io.containerd.runc.v2", nil),
		containerd.WithImageConfigLabels(image),
		containerd.WithSpec(&spec, specOpts...),
	)
	if err != nil {
		return fmt.Errorf("создание сборочного контейнера: %w", err)
	}
	state.container = container
	return nil
}

func (a *Agent) buildMount(state *buildState) (func(), error) {
	service := a.client.SnapshotService(snapshotter)
	mounts, err := service.Mounts(state.ctx, state.id)
	if err != nil {
		return nil, err
	}
	if err := mount.All(mounts, state.mountDir); err != nil {
		return nil, err
	}
	return func() {
		_ = mount.UnmountAll(state.mountDir, 0)
	}, nil
}

func (a *Agent) buildCopy(state *buildState, inst dockerInstruction) error {
	args := strings.TrimSpace(inst.Args)
	if strings.HasPrefix(args, "-") {
		return fmt.Errorf("флаги COPY/ADD (%s) не поддерживаются", strings.Fields(args)[0])
	}
	var parts []string
	if strings.HasPrefix(args, "[") {
		if err := json.Unmarshal([]byte(args), &parts); err != nil {
			return fmt.Errorf("JSON-форма: %w", err)
		}
	} else {
		parts = splitShellWords(expandBuildVars(args, buildVarsFor(state)))
	}
	if len(parts) < 2 {
		return fmt.Errorf("%s ожидает источник и назначение", inst.Op)
	}
	if inst.Op == "ADD" {
		for _, part := range parts[:len(parts)-1] {
			if strings.HasPrefix(part, "http://") || strings.HasPrefix(part, "https://") {
				return errors.New("ADD по URL не поддерживается: скачайте файл в контекст")
			}
		}
	}
	sources := parts[:len(parts)-1]
	destRaw := parts[len(parts)-1]
	dest := destRaw
	if !filepath.IsAbs(dest) {
		dest = filepath.Join(state.workdir, dest)
	}
	dest = filepath.Clean(dest)
	cleanup, err := a.buildMount(state)
	if err != nil {
		return fmt.Errorf("монтирование rootfs сборки: %w", err)
	}
	defer cleanup()
	root := filepath.Join(state.mountDir, "rootfs")
	if err := os.MkdirAll(root, 0o755); err != nil {
		return err
	}
	// Находим реальный корень снапшота (mount.All монтирует сразу rootfs в mountDir).
	actualRoot := state.mountDir
	if entries, err := os.ReadDir(state.mountDir); err == nil && len(entries) == 1 && entries[0].IsDir() && entries[0].Name() == "rootfs" {
		actualRoot = root
	}
	destIsDir := strings.HasSuffix(destRaw, "/") || len(sources) > 1
	if info, err := os.Stat(filepath.Join(actualRoot, strings.TrimPrefix(dest, "/"))); err == nil && info.IsDir() {
		destIsDir = true
	}
	var resolved []string
	for _, pattern := range sources {
		clean := filepath.Clean(pattern)
		if filepath.IsAbs(clean) || clean == ".." || strings.HasPrefix(clean, "../") {
			return fmt.Errorf("источник %q вне контекста", pattern)
		}
		matches, err := filepath.Glob(filepath.Join(state.contextDir, clean))
		if err != nil {
			return err
		}
		if len(matches) == 0 {
			return fmt.Errorf("источник %q не найден в контексте сборки", pattern)
		}
		resolved = append(resolved, matches...)
	}
	for _, source := range resolved {
		if destIsDir {
			targetDir := filepath.Join(actualRoot, strings.TrimPrefix(dest, "/"))
			if err := os.MkdirAll(targetDir, 0o755); err != nil {
				return err
			}
			if err := copyBuildPath(source, filepath.Join(targetDir, filepath.Base(source))); err != nil {
				return err
			}
		} else {
			target := filepath.Join(actualRoot, strings.TrimPrefix(dest, "/"))
			if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
				return err
			}
			if err := copyBuildPath(source, target); err != nil {
				return err
			}
		}
	}
	return nil
}

func copyBuildPath(source, target string) error {
	info, err := os.Lstat(source)
	if err != nil {
		return err
	}
	if info.Mode()&os.ModeSymlink != 0 {
		link, err := os.Readlink(source)
		if err != nil {
			return err
		}
		if strings.HasPrefix(link, "/") || strings.Contains(link, "..") {
			return fmt.Errorf("симлинк %s вне контекста запрещён", source)
		}
		_ = os.RemoveAll(target)
		return os.Symlink(link, target)
	}
	if info.IsDir() {
		if err := os.MkdirAll(target, info.Mode().Perm()); err != nil {
			return err
		}
		entries, err := os.ReadDir(source)
		if err != nil {
			return err
		}
		for _, entry := range entries {
			if err := copyBuildPath(filepath.Join(source, entry.Name()), filepath.Join(target, entry.Name())); err != nil {
				return err
			}
		}
		return nil
	}
	if !info.Mode().IsRegular() {
		return nil
	}
	_ = os.RemoveAll(target)
	in, err := os.Open(source)
	if err != nil {
		return err
	}
	defer in.Close()
	if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
		return err
	}
	out, err := os.OpenFile(target, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, info.Mode().Perm())
	if err != nil {
		return err
	}
	if _, err := io.Copy(out, in); err != nil {
		_ = out.Close()
		return err
	}
	return out.Close()
}

func (a *Agent) buildRunCommand(state *buildState, inst dockerInstruction) error {
	args := strings.TrimSpace(inst.Args)
	if strings.HasPrefix(args, "-") {
		return fmt.Errorf("флаги RUN (%s) не поддерживаются", strings.Fields(args)[0])
	}
	command, err := parseCmdInstruction(inst.Args, state)
	if err != nil {
		return err
	}
	envList := []string{"PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"}
	for key, value := range state.env {
		envList = append(envList, key+"="+value)
	}
	for key, value := range state.args {
		if _, exists := state.env[key]; !exists {
			envList = append(envList, key+"="+value)
		}
	}
	sort.Strings(envList)
	workdir := state.workdir
	if workdir == "" {
		workdir = "/"
	}
	ctx, cancel := context.WithTimeout(state.ctx, buildStepTimeout)
	defer cancel()
	coreContainer, err := a.client.ContainerService().Get(ctx, state.id)
	if err != nil {
		return fmt.Errorf("сборочный контейнер: %w", err)
	}
	mounts := []specs.Mount{
		{Destination: "/etc/resolv.conf", Type: "bind", Source: filepath.Join(stateDir, "resolv.conf"), Options: []string{"rbind", "ro"}},
	}
	opts := []oci.SpecOpts{
		oci.WithDefaultSpecForPlatform("linux/arm64"),
		oci.WithDefaultUnixDevices,
		oci.WithImageConfig(state.image),
		oci.WithHostNamespace(specs.NetworkNamespace),
		oci.WithMounts(mounts),
		removeRunTmpfsSpecOpt(),
	}
	if state.user != "" {
		opts = append(opts, oci.WithUser(state.user))
	}
	newSpec, err := oci.GenerateSpecWithPlatform(ctx, a.client, "linux/arm64", &coreContainer, opts...)
	if err != nil {
		return fmt.Errorf("спецификация RUN: %w", err)
	}
	if newSpec.Process == nil {
		newSpec.Process = &specs.Process{}
	}
	newSpec.Process.Args = command
	newSpec.Process.Terminal = false
	newSpec.Process.ConsoleSize = nil
	newSpec.Process.Env = envList
	newSpec.Process.Cwd = workdir
	if err := state.container.Update(ctx, func(_ context.Context, _ *containerd.Client, c *containers.Container) error {
		anySpec, merr := typeurl.MarshalAnyToProto(newSpec)
		if merr != nil {
			return merr
		}
		c.Spec = anySpec
		return nil
	}); err != nil {
		return fmt.Errorf("обновление спеки RUN: %w", err)
	}
	container, err := a.client.LoadContainer(ctx, state.id)
	if err != nil {
		return err
	}
	if task, terr := container.Task(ctx, nil); terr == nil {
		_, _ = task.Delete(ctx, containerd.WithProcessKill)
	}
	var output bytes.Buffer
	creator := cio.NewCreator(cio.WithStreams(nil, &output, &output), cio.WithFIFODir("/run/containerd/fifo"))
	task, err := container.NewTask(ctx, creator)
	if err != nil {
		return fmt.Errorf("задача RUN: %w", err)
	}
	statusC, err := task.Wait(ctx)
	if err != nil {
		_, _ = task.Delete(ctx, containerd.WithProcessKill)
		return err
	}
	if err := task.Start(ctx); err != nil {
		_, _ = task.Delete(ctx, containerd.WithProcessKill)
		return fmt.Errorf("запуск RUN: %w", err)
	}
	var code uint32
	select {
	case status := <-statusC:
		code = status.ExitCode()
	case <-ctx.Done():
		_, _ = task.Delete(state.ctx, containerd.WithProcessKill)
		return fmt.Errorf("RUN превысил лимит времени: %v", ctx.Err())
	}
	_, _ = task.Delete(state.ctx)
	text := strings.TrimSpace(output.String())
	if text != "" {
		for _, line := range strings.Split(text, "\n") {
			if line = strings.TrimSpace(line); line != "" {
				state.progress(line)
			}
		}
	}
	if code != 0 {
		return fmt.Errorf("RUN завершился с кодом %d", code)
	}
	return nil
}

func removeRunTmpfsSpecOpt() oci.SpecOpts {
	return func(_ context.Context, _ oci.Client, _ *containers.Container, s *specs.Spec) error {
		kept := s.Mounts[:0]
		for _, m := range s.Mounts {
			if m.Destination == "/run" && m.Type == "tmpfs" {
				continue
			}
			kept = append(kept, m)
		}
		s.Mounts = kept
		return nil
	}
}

func (a *Agent) commitBuildImage(state *buildState) (string, error) {
	layerDesc, err := rootfs.CreateDiff(state.ctx, state.id, a.client.SnapshotService(snapshotter), a.client.DiffService(),
		diff.WithReference("build-"+state.id+"-"+strconv.FormatInt(time.Now().UnixNano(), 10)))
	if err != nil {
		return "", fmt.Errorf("слой сборки: %w", err)
	}
	if layerDesc.MediaType == "" {
		layerDesc.MediaType = ocispec.MediaTypeImageLayer
	}
	diffID, err := a.layerDiffID(layerDesc)
	if err != nil {
		return "", fmt.Errorf("diff_id слоя сборки: %w", err)
	}
	now := time.Now().UTC()
	cfg := state.baseConfig
	cfg.Created = &now
	cfg.Config.Env = make([]string, 0, len(state.env))
	keys := make([]string, 0, len(state.env))
	for key := range state.env {
		keys = append(keys, key)
	}
	sort.Strings(keys)
	for _, key := range keys {
		cfg.Config.Env = append(cfg.Config.Env, key+"="+state.env[key])
	}
	cfg.Config.Cmd = state.cmd
	cfg.Config.Entrypoint = state.entrypoint
	cfg.Config.WorkingDir = state.workdir
	cfg.Config.User = state.user
	cfg.Config.Labels = state.labels
	exposed := map[string]struct{}{}
	for key := range state.exposed {
		exposed[key] = struct{}{}
	}
	cfg.Config.ExposedPorts = exposed
	volumes := map[string]struct{}{}
	for key := range state.volumes {
		volumes[key] = struct{}{}
	}
	cfg.Config.Volumes = volumes
	cfg.RootFS.DiffIDs = append(append([]digest.Digest{}, cfg.RootFS.DiffIDs...), diffID)
	cfg.History = append(append([]ocispec.History{}, cfg.History...), ocispec.History{
		Created: &now, CreatedBy: "stead build " + state.id,
	})
	configData, err := json.Marshal(cfg)
	if err != nil {
		return "", err
	}
	configDesc := ocispec.Descriptor{
		MediaType: ocispec.MediaTypeImageConfig,
		Digest:    digest.FromBytes(configData),
		Size:      int64(len(configData)),
	}
	if err := content.WriteBlob(a.ctx, a.client.ContentStore(), "build-config-"+configDesc.Digest.String(), bytes.NewReader(configData), configDesc); err != nil && !errdefs.IsAlreadyExists(err) {
		return "", fmt.Errorf("запись конфигурации: %w", err)
	}
	manifest := ocispec.Manifest{
		Versioned: specsgo.Versioned{SchemaVersion: 2},
		MediaType: ocispec.MediaTypeImageManifest,
		Config:    configDesc,
		Layers:    append(append([]ocispec.Descriptor{}, state.baseLayers...), layerDesc),
	}
	manifestData, err := json.Marshal(manifest)
	if err != nil {
		return "", err
	}
	manifestDesc := ocispec.Descriptor{
		MediaType: ocispec.MediaTypeImageManifest,
		Digest:    digest.FromBytes(manifestData),
		Size:      int64(len(manifestData)),
	}
	if err := content.WriteBlob(a.ctx, a.client.ContentStore(), "build-manifest-"+manifestDesc.Digest.String(), bytes.NewReader(manifestData), manifestDesc); err != nil && !errdefs.IsAlreadyExists(err) {
		return "", fmt.Errorf("запись манифеста: %w", err)
	}
	service := a.client.ImageService()
	for _, name := range state.tags {
		_, err := service.Create(a.ctx, images.Image{
			Name: name, Target: manifestDesc, CreatedAt: now, UpdatedAt: now,
		})
		if err != nil {
			if errdefs.IsAlreadyExists(err) {
				if _, uerr := service.Update(a.ctx, images.Image{
					Name: name, Target: manifestDesc, CreatedAt: now, UpdatedAt: now,
				}, "target"); uerr != nil {
					return "", fmt.Errorf("тег %s: %w", name, uerr)
				}
			} else {
				return "", fmt.Errorf("тег %s: %w", name, err)
			}
		}
	}
	first := state.tags[0]
	built := containerd.NewImage(a.client, images.Image{Name: first, Target: manifestDesc, CreatedAt: now, UpdatedAt: now})
	if err := built.Unpack(a.ctx, snapshotter); err != nil {
		return "", fmt.Errorf("образ собран, но не разложен в снапшоты: %w", err)
	}
	a.recordEvent("image", "build", manifestDesc.Digest.String(),
		map[string]string{"name": displayImageRef(first)}, "собран образ "+displayImageRef(first))
	return manifestDesc.Digest.String(), nil
}
