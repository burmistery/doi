package main

import (
	"bufio"
	"bytes"
	"compress/gzip"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"sort"
	"strconv"
	"strings"
	"time"

	containerd "github.com/containerd/containerd/v2/client"
	"github.com/containerd/containerd/v2/core/content"
	"github.com/containerd/containerd/v2/core/diff"
	"github.com/containerd/containerd/v2/core/images"
	"github.com/containerd/containerd/v2/pkg/rootfs"
	"github.com/containerd/errdefs"
	"github.com/opencontainers/go-digest"
	specsgo "github.com/opencontainers/image-spec/specs-go"
	ocispec "github.com/opencontainers/image-spec/specs-go/v1"
)

func listVolumeNames() ([]string, error) {
	if err := ensureVolumesRoot(); err != nil {
		return nil, err
	}
	entries, err := os.ReadDir(volumesDir)
	if err != nil {
		return nil, err
	}
	var names []string
	for _, entry := range entries {
		if entry.IsDir() && !strings.HasPrefix(entry.Name(), ".") {
			names = append(names, entry.Name())
		}
	}
	sort.Strings(names)
	return names, nil
}

func (a *Agent) handleContainerPause(w http.ResponseWriter, id string) {
	mc, err := a.resolveContainer(id)
	if err != nil {
		dockerError(w, dockerStatusForError(err), err.Error())
		return
	}
	a.mu.Lock()
	state := mc.State
	task := mc.Task
	a.mu.Unlock()
	if state != "running" || task == nil {
		dockerError(w, http.StatusConflict, fmt.Sprintf("контейнер %s не запущен (состояние %s)", mc.Name, state))
		return
	}
	if err := task.Pause(a.ctx); err != nil {
		dockerError(w, http.StatusInternalServerError, fmt.Sprintf("пауза %s: %v", mc.Name, err))
		return
	}
	a.mu.Lock()
	mc.State = "paused"
	a.mu.Unlock()
	a.recordEvent("container", "pause", mc.ID, map[string]string{"name": mc.Name},
		fmt.Sprintf("контейнер %s поставлен на паузу", mc.Name))
	w.WriteHeader(http.StatusNoContent)
}

func (a *Agent) handleContainerUnpause(w http.ResponseWriter, id string) {
	mc, err := a.resolveContainer(id)
	if err != nil {
		dockerError(w, dockerStatusForError(err), err.Error())
		return
	}
	a.mu.Lock()
	state := mc.State
	task := mc.Task
	a.mu.Unlock()
	if state != "paused" || task == nil {
		dockerError(w, http.StatusConflict, fmt.Sprintf("контейнер %s не на паузе (состояние %s)", mc.Name, state))
		return
	}
	if err := task.Resume(a.ctx); err != nil {
		dockerError(w, http.StatusInternalServerError, fmt.Sprintf("снятие с паузы %s: %v", mc.Name, err))
		return
	}
	a.mu.Lock()
	mc.State = "running"
	a.mu.Unlock()
	a.recordEvent("container", "unpause", mc.ID, map[string]string{"name": mc.Name},
		fmt.Sprintf("контейнер %s возобновлён", mc.Name))
	w.WriteHeader(http.StatusNoContent)
}

func (a *Agent) handleContainerWait(w http.ResponseWriter, r *http.Request, id string) {
	mc, err := a.resolveContainer(id)
	if err != nil {
		dockerError(w, dockerStatusForError(err), err.Error())
		return
	}
	if r.Method != http.MethodPost {
		dockerError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	ticker := time.NewTicker(150 * time.Millisecond)
	defer ticker.Stop()
	for {
		a.mu.Lock()
		state := mc.State
		restarting := mc.Restarting
		code := mc.ExitCode
		a.mu.Unlock()
		if (state == "exited" || state == "dead") && !restarting {
			writeJSON(w, http.StatusOK, map[string]int{"StatusCode": code})
			return
		}
		select {
		case <-r.Context().Done():
			return
		case <-ticker.C:
		}
	}
}

func (a *Agent) handleContainerTop(w http.ResponseWriter, id string) {
	mc, err := a.resolveContainer(id)
	if err != nil {
		dockerError(w, dockerStatusForError(err), err.Error())
		return
	}
	a.mu.Lock()
	state := mc.State
	task := mc.Task
	a.mu.Unlock()
	if state != "running" || task == nil {
		dockerError(w, http.StatusConflict, fmt.Sprintf("контейнер %s не запущен", mc.Name))
		return
	}
	rows := [][]string{}
	pids := []uint32{}
	if infos, perr := task.Pids(a.ctx); perr == nil {
		for _, info := range infos {
			pids = append(pids, info.Pid)
		}
	} else {
		pids = append(pids, task.Pid())
	}
	for _, pid := range pids {
		row, ok := procTopRow(int(pid))
		if ok {
			rows = append(rows, row)
		}
	}
	sort.Slice(rows, func(i, j int) bool {
		left, _ := strconv.Atoi(rows[i][1])
		right, _ := strconv.Atoi(rows[j][1])
		return left < right
	})
	writeJSON(w, http.StatusOK, map[string]any{
		"Titles":    []string{"UID", "PID", "PPID", "C", "STIME", "TTY", "TIME", "CMD"},
		"Processes": rows,
	})
}

func procTopRow(pid int) ([]string, bool) {
	statData, err := os.ReadFile(fmt.Sprintf("/proc/%d/stat", pid))
	if err != nil {
		return nil, false
	}
	content := string(statData)
	open := strings.Index(content, "(")
	closeIdx := strings.LastIndex(content, ")")
	if open < 0 || closeIdx < open {
		return nil, false
	}
	comm := content[open+1 : closeIdx]
	fields := strings.Fields(content[closeIdx+1:])
	if len(fields) < 15 {
		return nil, false
	}
	ppid := fields[1]
	state := fields[0]
	utime, _ := strconv.ParseInt(fields[11], 10, 64)
	stime, _ := strconv.ParseInt(fields[12], 10, 64)
	totalTicks := utime + stime
	cpuSeconds := float64(totalTicks) / procClockTicks
	cmdline := ""
	if data, err := os.ReadFile(fmt.Sprintf("/proc/%d/cmdline", pid)); err == nil && len(data) > 0 {
		parts := strings.Split(strings.TrimRight(string(data), "\x00"), "\x00")
		cmdline = strings.Join(parts, " ")
	}
	if cmdline == "" {
		cmdline = "[" + comm + "]"
	}
	uid := "root"
	if status, err := os.ReadFile(fmt.Sprintf("/proc/%d/status", pid)); err == nil {
		for _, line := range strings.Split(string(status), "\n") {
			if strings.HasPrefix(line, "Uid:") {
				vals := strings.Fields(line)
				if len(vals) > 1 {
					if vals[1] == "0" {
						uid = "root"
					} else {
						uid = vals[1]
					}
				}
				break
			}
		}
	}
	return []string{
		uid,
		strconv.Itoa(pid),
		ppid,
		state,
		"0:00",
		"?",
		fmt.Sprintf("%d:%02d", int(cpuSeconds)/60, int(cpuSeconds)%60),
		cmdline,
	}, true
}

func (a *Agent) layerDiffID(desc ocispec.Descriptor) (digest.Digest, error) {
	reader, err := a.client.ContentStore().ReaderAt(a.ctx, desc)
	if err != nil {
		return "", err
	}
	defer reader.Close()
	rawHasher := sha256.New()
	section := io.NewSectionReader(reader, 0, reader.Size())
	compressed := bufio.NewReader(io.TeeReader(section, rawHasher))
	head, _ := compressed.Peek(2)
	var source io.Reader = compressed
	if len(head) == 2 && head[0] == 0x1f && head[1] == 0x8b {
		gz, gerr := gzip.NewReader(compressed)
		if gerr != nil {
			return "", gerr
		}
		defer gz.Close()
		source = gz
	}
	diffHasher := sha256.New()
	if _, err := io.Copy(diffHasher, source); err != nil {
		return "", err
	}
	if got := "sha256:" + hex.EncodeToString(rawHasher.Sum(nil)); desc.Digest != "" && got != desc.Digest.String() {
		return "", fmt.Errorf("digest слоя не сошёлся: %s != %s", got, desc.Digest)
	}
	return digest.NewDigestFromBytes(digest.SHA256, diffHasher.Sum(nil)), nil
}

func (a *Agent) handleContainerCommit(w http.ResponseWriter, r *http.Request, id string) {
	if r.Method != http.MethodPost {
		dockerError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	mc, err := a.resolveContainer(id)
	if err != nil {
		dockerError(w, dockerStatusForError(err), err.Error())
		return
	}
	query := r.URL.Query()
	repo := strings.TrimSpace(query.Get("repo"))
	tag := strings.TrimSpace(query.Get("tag"))
	comment := strings.TrimSpace(query.Get("comment"))
	author := strings.TrimSpace(query.Get("author"))
	if repo == "" {
		dockerError(w, http.StatusBadRequest, "не указан repo для нового образа")
		return
	}
	if tag == "" {
		tag = "latest"
	}
	slash := strings.LastIndex(repo, "/")
	if !strings.Contains(repo[slash+1:], ":") && !strings.Contains(repo, "@") {
		repo = repo + ":" + tag
	}
	newName := normalizeImageRef(repo)
	if newName == "" {
		dockerError(w, http.StatusBadRequest, "недопустимое имя образа")
		return
	}
	a.mu.Lock()
	imageRef := mc.ImageRef
	cmd := append([]string{}, mc.Cmd...)
	entrypoint := append([]string{}, mc.Entrypoint...)
	env := append([]string{}, mc.Env...)
	workDir := mc.WorkingDir
	user := mc.User
	labels := map[string]string{}
	for k, v := range mc.Labels {
		labels[k] = v
	}
	state := mc.State
	task := mc.Task
	a.mu.Unlock()

	baseInfo, baseErr := a.findImageRecord(imageRef)
	if baseErr != nil {
		dockerError(w, dockerStatusForError(baseErr), fmt.Sprintf("исходный образ контейнера: %v", baseErr))
		return
	}
	baseImage := containerd.NewImage(a.client, baseInfo)
	baseConfig, _, _, cfgErr := a.imageInspectConfig(baseImage)
	if cfgErr != nil {
		dockerError(w, http.StatusInternalServerError, fmt.Sprintf("конфигурация исходного образа: %v", cfgErr))
		return
	}
	configDesc, cerr := baseImage.Config(a.ctx)
	if cerr != nil {
		dockerError(w, http.StatusInternalServerError, cerr.Error())
		return
	}
	if _, rerr := a.client.ContentStore().Info(a.ctx, configDesc.Digest); rerr != nil {
		dockerError(w, http.StatusInternalServerError, fmt.Sprintf("конфигурация образа отсутствует в content store: %v", rerr))
		return
	}
	manifestBlob, merr := readContentBlob(a, baseInfo.Target)
	if merr != nil {
		dockerError(w, http.StatusInternalServerError, merr.Error())
		return
	}
	var baseManifest struct {
		Layers []ocispec.Descriptor `json:"layers"`
	}
	if uerr := json.Unmarshal(manifestBlob, &baseManifest); uerr != nil {
		dockerError(w, http.StatusInternalServerError, fmt.Sprintf("манифест исходного образа: %v", uerr))
		return
	}

	pausedByUs := false
	if state == "running" && task != nil {
		if perr := task.Pause(a.ctx); perr == nil {
			pausedByUs = true
		}
	}
	defer func() {
		if pausedByUs && task != nil {
			_ = task.Resume(a.ctx)
		}
	}()
	layerDesc, derr := rootfs.CreateDiff(a.ctx, mc.ID, a.client.SnapshotService(snapshotter), a.client.DiffService(),
		diff.WithReference("commit-"+mc.ID+"-"+strconv.FormatInt(time.Now().UnixNano(), 10)))
	if derr != nil {
		dockerError(w, http.StatusInternalServerError, fmt.Sprintf("слой изменений контейнера: %v", derr))
		return
	}
	if layerDesc.MediaType == "" {
		layerDesc.MediaType = ocispec.MediaTypeImageLayer
	}
	diffID, lerr := a.layerDiffID(layerDesc)
	if lerr != nil {
		dockerError(w, http.StatusInternalServerError, fmt.Sprintf("diff_id слоя: %v", lerr))
		return
	}
	now := time.Now().UTC()
	cfg := baseConfig
	cfg.Created = &now
	cfg.Config.Cmd = cmd
	cfg.Config.Entrypoint = entrypoint
	cfg.Config.Env = env
	cfg.Config.WorkingDir = workDir
	cfg.Config.User = user
	cfg.Config.Labels = labels
	cfg.RootFS.DiffIDs = append(append([]digest.Digest{}, cfg.RootFS.DiffIDs...), diffID)
	cfg.History = append(append([]ocispec.History{}, cfg.History...), ocispec.History{
		Created:   &now,
		CreatedBy: "stead commit " + mc.Name,
		Comment:   comment,
		Author:    author,
	})
	cfg.Author = author
	configData, jerr := json.Marshal(cfg)
	if jerr != nil {
		dockerError(w, http.StatusInternalServerError, jerr.Error())
		return
	}
	newConfigDesc := ocispec.Descriptor{
		MediaType: ocispec.MediaTypeImageConfig,
		Digest:    digest.FromBytes(configData),
		Size:      int64(len(configData)),
	}
	if werr := content.WriteBlob(a.ctx, a.client.ContentStore(), "commit-config-"+newConfigDesc.Digest.String(), bytes.NewReader(configData), newConfigDesc); werr != nil && !errdefs.IsAlreadyExists(werr) {
		dockerError(w, http.StatusInternalServerError, fmt.Sprintf("запись конфигурации: %v", werr))
		return
	}
	manifest := ocispec.Manifest{
		Versioned: specsgo.Versioned{SchemaVersion: 2},
		MediaType: ocispec.MediaTypeImageManifest,
		Config:    newConfigDesc,
		Layers:    append(append([]ocispec.Descriptor{}, baseManifest.Layers...), layerDesc),
	}
	manifestData, jerr := json.Marshal(manifest)
	if jerr != nil {
		dockerError(w, http.StatusInternalServerError, jerr.Error())
		return
	}
	manifestDesc := ocispec.Descriptor{
		MediaType: ocispec.MediaTypeImageManifest,
		Digest:    digest.FromBytes(manifestData),
		Size:      int64(len(manifestData)),
	}
	if werr := content.WriteBlob(a.ctx, a.client.ContentStore(), "commit-manifest-"+manifestDesc.Digest.String(), bytes.NewReader(manifestData), manifestDesc); werr != nil && !errdefs.IsAlreadyExists(werr) {
		dockerError(w, http.StatusInternalServerError, fmt.Sprintf("запись манифеста: %v", werr))
		return
	}
	service := a.client.ImageService()
	_, createErr := service.Create(a.ctx, images.Image{
		Name:      newName,
		Target:    manifestDesc,
		CreatedAt: now,
		UpdatedAt: now,
	})
	if createErr != nil {
		if errdefs.IsAlreadyExists(createErr) {
			_, uerr := service.Update(a.ctx, images.Image{
				Name: newName, Target: manifestDesc, CreatedAt: now, UpdatedAt: now,
			}, "target")
			if uerr != nil {
				dockerError(w, dockerStatusForError(uerr), uerr.Error())
				return
			}
		} else {
			dockerError(w, dockerStatusForError(createErr), createErr.Error())
			return
		}
	}
	a.recordEvent("image", "commit", manifestDesc.Digest.String(),
		map[string]string{"name": displayImageRef(newName)},
		fmt.Sprintf("создан образ %s из контейнера %s", displayImageRef(newName), mc.Name))
	writeJSON(w, http.StatusCreated, map[string]string{"Id": manifestDesc.Digest.String()})
}

// ---------- /info и /system/df ----------

func (a *Agent) handleSystemInfo(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		dockerError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	a.mu.Lock()
	running, paused, stopped := 0, 0, 0
	for _, mc := range a.containers {
		switch mc.State {
		case "running":
			running++
		case "paused":
			paused++
		default:
			stopped++
		}
	}
	totalContainers := len(a.containers)
	a.mu.Unlock()
	imagesList, _ := a.client.ImageService().List(a.ctx)
	memTotal := int64(0)
	if data, err := os.ReadFile("/proc/meminfo"); err == nil {
		scanner := bufio.NewScanner(bytes.NewReader(data))
		for scanner.Scan() {
			line := scanner.Text()
			if strings.HasPrefix(line, "MemTotal:") {
				fields := strings.Fields(line)
				if len(fields) >= 2 {
					if kb, perr := strconv.ParseInt(fields[1], 10, 64); perr == nil {
						memTotal = kb * 1024
					}
				}
				break
			}
		}
	}
	ncpu := 0
	if entries, err := os.ReadDir("/sys/devices/system/cpu"); err == nil {
		for _, entry := range entries {
			if strings.HasPrefix(entry.Name(), "cpu") {
				if _, err := strconv.Atoi(strings.TrimPrefix(entry.Name(), "cpu")); err == nil {
					ncpu++
				}
			}
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ID":                "stead-" + configAgentBinary,
		"Containers":        totalContainers,
		"ContainersRunning": running,
		"ContainersPaused":  paused,
		"ContainersStopped": stopped,
		"Images":            len(imagesList),
		"Driver":            "overlayfs",
		"DriverStatus":      [][]string{{"Backing Filesystem", "extfs"}},
		"LoggingDriver":     "json-file",
		"CgroupDriver":      "cgroupfs",
		"CgroupVersion":     "2",
		"OperatingSystem":   "Stead Linux",
		"OSType":            "linux",
		"Architecture":      "arm64",
		"NCPU":              ncpu,
		"MemTotal":          memTotal,
		"SwapLimit":         false,
		"KernelMemory":      false,
		"KernelMemoryTCP":   false,
		"MemoryLimit":       true,
		"CPUSet":            true,
		"CPUShares":         false,
		"CPUQuota":          true,
		"OomKillDisable":    false,
		"PidsLimit":         true,
		"IPv4Forwarding":    true,
		"BridgeNfIptables":  true,
		"BridgeNfIp6tables": true,
		"Debug":             false,
		"NFd":               0,
		"NGoroutines":       0,
		"SystemTime":        time.Now().UTC().Format(time.RFC3339Nano),
		"ServerVersion":     configAgentBinary,
		"Name":              "stead",
		"Warnings":          []string{},
	})
}

func (a *Agent) handleSystemDF(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		dockerError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	list, err := a.client.ImageService().List(a.ctx)
	if err != nil {
		dockerError(w, http.StatusInternalServerError, fmt.Sprintf("образы: %v", err))
		return
	}
	var layersSize int64
	imagesOut := make([]map[string]any, 0, len(list))
	for _, info := range list {
		size := imageSize(a, info)
		layersSize += size
		tags := []string{}
		if display := displayImageRef(info.Name); display != "" {
			tags = append(tags, display)
		}
		imagesOut = append(imagesOut, map[string]any{
			"Id":          info.Target.Digest.String(),
			"RepoTags":    tags,
			"RepoDigests": []string{},
			"Created":     info.CreatedAt.Unix(),
			"Size":        size,
			"SharedSize":  -1,
			"VirtualSize": size,
			"Containers":  0,
		})
	}
	a.mu.Lock()
	containersOut := make([]map[string]any, 0, len(a.containers))
	for _, mc := range a.containers {
		containersOut = append(containersOut, map[string]any{
			"Id": mc.ID, "Names": []string{"/" + mc.Name}, "Image": mc.ImageRef,
			"ImageID": mc.ImageID, "Command": strings.Join(mc.Cmd, " "),
			"Created": int64(mc.Created), "State": mc.State, "Status": mc.State,
			"SizeRw": 0, "SizeRootFs": 0, "Ports": []any{}, "Labels": mc.Labels,
		})
	}
	a.mu.Unlock()
	volumesOut := []map[string]any{}
	if names, verr := listVolumeNames(); verr == nil {
		for _, name := range names {
			if info, ierr := a.volumeInfoFor(name); ierr == nil {
				entry := map[string]any{
					"Name": info.Name, "Driver": info.Driver, "Mountpoint": info.Mountpoint,
					"CreatedAt": info.CreatedAt, "Labels": info.Labels, "Options": info.Options,
					"Scope":     info.Scope,
					"UsageData": map[string]any{"Size": info.UsageData.Size, "RefCount": info.UsageData.RefCount},
				}
				volumesOut = append(volumesOut, entry)
			}
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"LayersSize": layersSize,
		"Images":     imagesOut,
		"Containers": containersOut,
		"Volumes":    volumesOut,
		"BuildCache": []any{},
	})
}
