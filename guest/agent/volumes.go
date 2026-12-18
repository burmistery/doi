package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net/http"
	"os"
	"path"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"
)

const maxVolumeFileBytes int64 = 64 << 20

type volumeUsageData struct {
	Size     int64 `json:"Size"`
	RefCount int   `json:"RefCount"`
}

type volumeInfo struct {
	Name       string            `json:"Name"`
	Driver     string            `json:"Driver"`
	Mountpoint string            `json:"Mountpoint"`
	CreatedAt  string            `json:"CreatedAt"`
	Labels     map[string]string `json:"Labels"`
	Options    map[string]string `json:"Options"`
	Scope      string            `json:"Scope"`
	UsageData  volumeUsageData   `json:"UsageData"`
}

type volumeMeta struct {
	Name      string            `json:"name"`
	CreatedAt string            `json:"createdAt"`
	Labels    map[string]string `json:"labels,omitempty"`
}

type volumeFileEntry struct {
	Name       string `json:"name"`
	Path       string `json:"path"`
	IsDir      bool   `json:"isDir"`
	Size       int64  `json:"size"`
	Mode       string `json:"mode"`
	ModifiedAt string `json:"modifiedAt"`
	Symlink    string `json:"symlink,omitempty"`
}

func volumeMetaDir() string {
	return filepath.Join(filepath.Dir(volumesDir), "volume-meta")
}

func ensureVolumesRoot() error {
	if err := os.MkdirAll(volumesDir, 0o755); err != nil {
		return err
	}
	return os.MkdirAll(volumeMetaDir(), 0o755)
}

func readVolumeMeta(name string) volumeMeta {
	meta := volumeMeta{Name: name, Labels: map[string]string{}}
	data, err := os.ReadFile(filepath.Join(volumeMetaDir(), name+".json"))
	if err == nil {
		_ = json.Unmarshal(data, &meta)
	}
	if meta.Labels == nil {
		meta.Labels = map[string]string{}
	}
	return meta
}

func writeVolumeMeta(meta volumeMeta) error {
	if err := os.MkdirAll(volumeMetaDir(), 0o755); err != nil {
		return err
	}
	data, err := json.Marshal(meta)
	if err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(volumeMetaDir(), meta.Name+".json"), data, 0o644)
}

func (a *Agent) volumeRefs(name string) []string {
	if a == nil {
		return nil
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	var refs []string
	for _, mc := range a.containers {
		for _, m := range mc.Mounts {
			if m.Type == "volume" && m.Name == name {
				refs = append(refs, mc.ID)
				break
			}
		}
	}
	return refs
}

func volumeSize(root string) int64 {
	var total int64
	_ = filepath.WalkDir(root, func(_ string, d fs.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		if d.Type()&os.ModeSymlink != 0 {
			return nil
		}
		if d.IsDir() {
			return nil
		}
		if info, ierr := d.Info(); ierr == nil && info.Mode().IsRegular() {
			total += info.Size()
		}
		return nil
	})
	return total
}

func (a *Agent) volumeInfoFor(name string) (volumeInfo, error) {
	if !validVolumeName(name) {
		return volumeInfo{}, fmt.Errorf("недопустимое имя тома %q", name)
	}
	root := filepath.Join(volumesDir, name)
	fi, err := os.Lstat(root)
	if err != nil {
		if os.IsNotExist(err) {
			return volumeInfo{}, os.ErrNotExist
		}
		return volumeInfo{}, err
	}
	if !fi.IsDir() || fi.Mode()&os.ModeSymlink != 0 {
		return volumeInfo{}, fmt.Errorf("том %q повреждён", name)
	}
	meta := readVolumeMeta(name)
	created := meta.CreatedAt
	if created == "" {
		created = fi.ModTime().UTC().Format(time.RFC3339Nano)
	}
	return volumeInfo{
		Name:       name,
		Driver:     "local",
		Mountpoint: root,
		CreatedAt:  created,
		Labels:     meta.Labels,
		Options:    map[string]string{},
		Scope:      "local",
		UsageData: volumeUsageData{
			Size:     volumeSize(root),
			RefCount: len(a.volumeRefs(name)),
		},
	}, nil
}

func (a *Agent) handleVolumes(w http.ResponseWriter, r *http.Request) {
	pathName := r.URL.Path
	switch {
	case pathName == "/volumes" && r.Method == http.MethodGet:
		a.handleListVolumes(w, r)
	case pathName == "/volumes/create" && r.Method == http.MethodPost:
		a.handleCreateVolume(w, r)
	case strings.HasPrefix(pathName, "/volumes/"):
		a.handleVolumeAction(w, r)
	default:
		dockerError(w, http.StatusMethodNotAllowed, "method not allowed")
	}
}

func (a *Agent) handleListVolumes(w http.ResponseWriter, _ *http.Request) {
	if err := ensureVolumesRoot(); err != nil {
		dockerError(w, http.StatusInternalServerError, err.Error())
		return
	}
	entries, err := os.ReadDir(volumesDir)
	if err != nil {
		dockerError(w, http.StatusInternalServerError, err.Error())
		return
	}
	volumes := make([]volumeInfo, 0, len(entries))
	for _, entry := range entries {
		if !entry.IsDir() || strings.HasPrefix(entry.Name(), ".") {
			continue
		}
		info, ierr := a.volumeInfoFor(entry.Name())
		if ierr != nil {
			continue
		}
		volumes = append(volumes, info)
	}
	sort.Slice(volumes, func(i, j int) bool { return volumes[i].Name < volumes[j].Name })
	writeJSON(w, http.StatusOK, map[string]any{"Volumes": volumes, "Warnings": []string{}})
}

func (a *Agent) handleCreateVolume(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Name   string            `json:"Name"`
		Driver string            `json:"Driver"`
		Labels map[string]string `json:"Labels"`
	}
	if r.Body != nil {
		if err := json.NewDecoder(io.LimitReader(r.Body, 1<<20)).Decode(&req); err != nil && !errors.Is(err, io.EOF) {
			dockerError(w, http.StatusBadRequest, "неверный JSON: "+err.Error())
			return
		}
	}
	name := strings.TrimSpace(req.Name)
	if name == "" {
		name = randomHex(12)
	}
	req.Driver = strings.TrimSpace(req.Driver)
	if req.Driver != "" && req.Driver != "local" {
		dockerError(w, http.StatusBadRequest, fmt.Sprintf("драйвер тома %q не поддерживается (только local)", req.Driver))
		return
	}
	if !validVolumeName(name) {
		dockerError(w, http.StatusBadRequest, fmt.Sprintf("недопустимое имя тома %q", name))
		return
	}
	if err := ensureVolumesRoot(); err != nil {
		dockerError(w, http.StatusInternalServerError, err.Error())
		return
	}
	root := filepath.Join(volumesDir, name)
	created := false
	if _, err := os.Lstat(root); err != nil {
		if !os.IsNotExist(err) {
			dockerError(w, http.StatusInternalServerError, err.Error())
			return
		}
		if err := os.MkdirAll(root, 0o755); err != nil {
			dockerError(w, http.StatusInternalServerError, err.Error())
			return
		}
		created = true
	}
	meta := readVolumeMeta(name)
	if meta.CreatedAt == "" {
		meta.CreatedAt = time.Now().UTC().Format(time.RFC3339Nano)
	}
	if req.Labels != nil {
		meta.Labels = req.Labels
	}
	if err := writeVolumeMeta(meta); err != nil {
		dockerError(w, http.StatusInternalServerError, err.Error())
		return
	}
	info, err := a.volumeInfoFor(name)
	if err != nil {
		dockerError(w, http.StatusInternalServerError, err.Error())
		return
	}
	status := http.StatusCreated
	if !created {
		status = http.StatusOK
	}
	a.recordEvent("volume", "create", name, map[string]string{"name": name, "driver": "local"},
		fmt.Sprintf("том %s создан", name))
	writeJSON(w, status, info)
}

func (a *Agent) handleVolumeAction(w http.ResponseWriter, r *http.Request) {
	rest := strings.TrimPrefix(r.URL.Path, "/volumes/")
	parts := strings.SplitN(rest, "/", 2)
	name := parts[0]
	action := ""
	if len(parts) == 2 {
		action = strings.Trim(parts[1], "/")
	}
	if !validVolumeName(name) {
		dockerError(w, http.StatusBadRequest, fmt.Sprintf("недопустимое имя тома %q", name))
		return
	}
	switch {
	case action == "" && r.Method == http.MethodGet:
		info, err := a.volumeInfoFor(name)
		if err != nil {
			if errors.Is(err, os.ErrNotExist) {
				dockerError(w, http.StatusNotFound, fmt.Sprintf("том %s не найден", name))
				return
			}
			dockerError(w, http.StatusBadRequest, err.Error())
			return
		}
		writeJSON(w, http.StatusOK, info)
	case action == "" && r.Method == http.MethodDelete:
		a.handleRemoveVolume(w, r, name)
	case action == "files" || action == "files/content" || action == "files/mkdir" || action == "files/rename" || action == "files/stat":
		a.handleVolumeFiles(w, r, name, action)
	default:
		dockerError(w, http.StatusNotFound, "unknown volume endpoint")
	}
}

func (a *Agent) handleRemoveVolume(w http.ResponseWriter, r *http.Request, name string) {
	force := r.URL.Query().Get("force") == "1" || strings.EqualFold(r.URL.Query().Get("force"), "true")
	refs := a.volumeRefs(name)
	if len(refs) > 0 && !force {
		dockerError(w, http.StatusConflict,
			fmt.Sprintf("том %s используется контейнерами (%s); передайте force=1 для удаления", name, strings.Join(shortIDs(refs), ", ")))
		return
	}
	root := filepath.Join(volumesDir, name)
	if _, err := os.Lstat(root); err != nil {
		if os.IsNotExist(err) {
			dockerError(w, http.StatusNotFound, fmt.Sprintf("том %s не найден", name))
			return
		}
		dockerError(w, http.StatusInternalServerError, err.Error())
		return
	}
	if err := os.RemoveAll(root); err != nil {
		dockerError(w, http.StatusInternalServerError, err.Error())
		return
	}
	_ = os.Remove(filepath.Join(volumeMetaDir(), name+".json"))
	a.recordEvent("volume", "destroy", name, map[string]string{"name": name},
		fmt.Sprintf("том %s удалён", name))
	w.WriteHeader(http.StatusNoContent)
}

func shortIDs(ids []string) []string {
	out := make([]string, 0, len(ids))
	for _, id := range ids {
		if len(id) > 12 {
			id = id[:12]
		}
		out = append(out, id)
	}
	return out
}

// ---------- файлы томов ----------

var errVolumePathEscape = errors.New("путь выходит за пределы тома")

// cleanVolumePath приводит путь внутри тома к виду `/a/b`. Пустой путь — корень.
// Сегменты `..` и NUL запрещены: иначе `../../etc/passwd` молча стал бы `/etc`.
func cleanVolumePath(raw string) (string, error) {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		raw = "/"
	}
	if strings.ContainsRune(raw, 0) {
		return "", fmt.Errorf("в пути есть NUL")
	}
	raw = strings.ReplaceAll(raw, "\\", "/")
	if !strings.HasPrefix(raw, "/") {
		raw = "/" + raw
	}
	for _, segment := range strings.Split(raw, "/") {
		if segment == ".." {
			return "", errVolumePathEscape
		}
	}
	cleaned := path.Clean(raw)
	if cleaned == "." {
		cleaned = "/"
	}
	if !strings.HasPrefix(cleaned, "/") {
		return "", errVolumePathEscape
	}
	return cleaned, nil
}

func volumeRoot(name string) (string, error) {
	if !validVolumeName(name) {
		return "", fmt.Errorf("недопустимое имя тома %q", name)
	}
	root := filepath.Join(volumesDir, name)
	fi, err := os.Lstat(root)
	if err != nil {
		if os.IsNotExist(err) {
			return "", os.ErrNotExist
		}
		return "", err
	}
	if !fi.IsDir() || fi.Mode()&os.ModeSymlink != 0 {
		return "", fmt.Errorf("том %q повреждён", name)
	}
	return root, nil
}

// resolveVolumePath проверяет каждый существующий компонент пути: симлинки
// запрещены, чтобы ссылка внутри тома не увела чтение/запись наружу.
// allowMissing разрешает отсутствующие конечные компоненты (для записи/mkdir).
func resolveVolumePath(root, raw string, allowMissing bool) (string, string, error) {
	cleaned, err := cleanVolumePath(raw)
	if err != nil {
		return "", "", err
	}
	if cleaned == "/" {
		return root, "/", nil
	}
	segments := strings.Split(strings.TrimPrefix(cleaned, "/"), "/")
	current := root
	for i, segment := range segments {
		next := filepath.Join(current, segment)
		fi, statErr := os.Lstat(next)
		if statErr != nil {
			if os.IsNotExist(statErr) {
				if !allowMissing {
					return "", "", os.ErrNotExist
				}
				current = next
				continue
			}
			return "", "", statErr
		}
		if fi.Mode()&os.ModeSymlink != 0 {
			return "", "", fmt.Errorf("символические ссылки запрещены: %s", path.Join(append([]string{"/"}, segments[:i+1]...)...))
		}
		if i < len(segments)-1 && !fi.IsDir() {
			return "", "", fmt.Errorf("%s не каталог", path.Join(append([]string{"/"}, segments[:i+1]...)...))
		}
		current = next
	}
	return current, cleaned, nil
}

func volumeFileEntryFor(root, rel string, info os.FileInfo) volumeFileEntry {
	entry := volumeFileEntry{
		Name:       info.Name(),
		Path:       path.Join("/", filepath.ToSlash(rel)),
		IsDir:      info.IsDir(),
		Size:       info.Size(),
		Mode:       info.Mode().String(),
		ModifiedAt: info.ModTime().UTC().Format(time.RFC3339Nano),
	}
	if info.Mode()&os.ModeSymlink != 0 {
		entry.Symlink, _ = os.Readlink(filepath.Join(root, rel))
		entry.Size = 0
	}
	return entry
}

func (a *Agent) handleVolumeFiles(w http.ResponseWriter, r *http.Request, name, action string) {
	root, err := volumeRoot(name)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			dockerError(w, http.StatusNotFound, fmt.Sprintf("том %s не найден", name))
			return
		}
		dockerError(w, http.StatusBadRequest, err.Error())
		return
	}
	query := r.URL.Query()
	switch action {
	case "files":
		switch r.Method {
		case http.MethodGet:
			a.handleVolumeListFiles(w, r, name, root)
		case http.MethodDelete:
			a.handleVolumeDeleteFile(w, r, name, root)
		default:
			dockerError(w, http.StatusMethodNotAllowed, "method not allowed")
		}
	case "files/content":
		switch r.Method {
		case http.MethodGet, http.MethodHead:
			a.handleVolumeReadFile(w, r, name, root)
		case http.MethodPut, http.MethodPost:
			a.handleVolumeWriteFile(w, r, name, root)
		default:
			dockerError(w, http.StatusMethodNotAllowed, "method not allowed")
		}
	case "files/mkdir":
		if r.Method != http.MethodPost && r.Method != http.MethodPut {
			dockerError(w, http.StatusMethodNotAllowed, "method not allowed")
			return
		}
		target, display, err := resolveVolumePath(root, query.Get("path"), true)
		if err != nil {
			volumeFileError(w, err)
			return
		}
		if fi, statErr := os.Lstat(target); statErr == nil {
			if !fi.IsDir() {
				dockerError(w, http.StatusConflict, fmt.Sprintf("%s уже существует и не каталог", display))
				return
			}
		} else if err := os.MkdirAll(target, 0o755); err != nil {
			dockerError(w, http.StatusInternalServerError, err.Error())
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"path": display, "created": true})
	case "files/rename":
		if r.Method != http.MethodPost && r.Method != http.MethodPut {
			dockerError(w, http.StatusMethodNotAllowed, "method not allowed")
			return
		}
		a.handleVolumeRename(w, r, name, root)
	case "files/stat":
		if r.Method != http.MethodGet && r.Method != http.MethodHead {
			dockerError(w, http.StatusMethodNotAllowed, "method not allowed")
			return
		}
		target, display, err := resolveVolumePath(root, query.Get("path"), false)
		if err != nil {
			volumeFileError(w, err)
			return
		}
		fi, err := os.Lstat(target)
		if err != nil {
			volumeFileError(w, err)
			return
		}
		rel, _ := filepath.Rel(root, target)
		if display == "/" {
			rel = "."
		}
		entry := volumeFileEntryFor(root, rel, fi)
		entry.Path = display
		if display == "/" {
			entry.Name = ""
		}
		writeJSON(w, http.StatusOK, entry)
	}
}

func volumeFileError(w http.ResponseWriter, err error) {
	switch {
	case errors.Is(err, errVolumePathEscape):
		dockerError(w, http.StatusBadRequest, err.Error())
	case errors.Is(err, os.ErrNotExist):
		dockerError(w, http.StatusNotFound, "файл или каталог не найден")
	default:
		dockerError(w, http.StatusBadRequest, err.Error())
	}
}

func (a *Agent) handleVolumeListFiles(w http.ResponseWriter, r *http.Request, name, root string) {
	dirPath, display, err := resolveVolumePath(root, r.URL.Query().Get("path"), false)
	if err != nil {
		volumeFileError(w, err)
		return
	}
	fi, err := os.Lstat(dirPath)
	if err != nil {
		volumeFileError(w, err)
		return
	}
	if !fi.IsDir() {
		dockerError(w, http.StatusBadRequest, fmt.Sprintf("%s не каталог", display))
		return
	}
	entries, err := os.ReadDir(dirPath)
	if err != nil {
		dockerError(w, http.StatusInternalServerError, err.Error())
		return
	}
	result := make([]volumeFileEntry, 0, len(entries))
	for _, entry := range entries {
		info, ierr := entry.Info()
		if ierr != nil {
			continue
		}
		rel, rerr := filepath.Rel(root, filepath.Join(dirPath, entry.Name()))
		if rerr != nil {
			continue
		}
		result = append(result, volumeFileEntryFor(root, rel, info))
	}
	sort.Slice(result, func(i, j int) bool {
		if result[i].IsDir != result[j].IsDir {
			return result[i].IsDir
		}
		return result[i].Name < result[j].Name
	})
	writeJSON(w, http.StatusOK, map[string]any{
		"volume":  name,
		"path":    display,
		"entries": result,
		"size":    volumeSize(root),
	})
}

func (a *Agent) handleVolumeReadFile(w http.ResponseWriter, r *http.Request, name, root string) {
	target, display, err := resolveVolumePath(root, r.URL.Query().Get("path"), false)
	if err != nil {
		volumeFileError(w, err)
		return
	}
	if display == "/" {
		dockerError(w, http.StatusBadRequest, "нужно указать путь к файлу")
		return
	}
	fi, err := os.Lstat(target)
	if err != nil {
		volumeFileError(w, err)
		return
	}
	if fi.IsDir() {
		dockerError(w, http.StatusBadRequest, fmt.Sprintf("%s — каталог, а не файл", display))
		return
	}
	if !fi.Mode().IsRegular() {
		dockerError(w, http.StatusBadRequest, "поддерживаются только обычные файлы")
		return
	}
	if fi.Size() > maxVolumeFileBytes {
		dockerError(w, http.StatusRequestEntityTooLarge,
			fmt.Sprintf("файл %s больше %d МиБ; увеличьте лимит или откройте его через терминал", display, maxVolumeFileBytes>>20))
		return
	}
	data, err := os.ReadFile(target)
	if err != nil {
		dockerError(w, http.StatusInternalServerError, err.Error())
		return
	}
	contentType := http.DetectContentType(data)
	w.Header().Set("Content-Type", contentType)
	w.Header().Set("X-Stead-Volume", name)
	w.Header().Set("X-Stead-Path", display)
	w.Header().Set("X-Stead-Size", strconv.FormatInt(int64(len(data)), 10))
	w.Header().Set("X-Stead-Mode", fi.Mode().String())
	w.Header().Set("X-Stead-Modified-At", fi.ModTime().UTC().Format(time.RFC3339Nano))
	if r.URL.Query().Get("download") == "1" {
		w.Header().Set("Content-Disposition", fmt.Sprintf("attachment; filename=%q", filepath.Base(target)))
	}
	if r.Method == http.MethodHead {
		w.Header().Set("Content-Length", strconv.FormatInt(fi.Size(), 10))
		w.WriteHeader(http.StatusOK)
		return
	}
	_, _ = w.Write(data)
}

func (a *Agent) handleVolumeWriteFile(w http.ResponseWriter, r *http.Request, name, root string) {
	target, display, err := resolveVolumePath(root, r.URL.Query().Get("path"), true)
	if err != nil {
		volumeFileError(w, err)
		return
	}
	if display == "/" {
		dockerError(w, http.StatusBadRequest, "нельзя записать файл по пути корня тома")
		return
	}
	if fi, statErr := os.Lstat(target); statErr == nil {
		if fi.IsDir() {
			dockerError(w, http.StatusConflict, fmt.Sprintf("%s — каталог", display))
			return
		}
		if !fi.Mode().IsRegular() {
			dockerError(w, http.StatusBadRequest, "поддерживаются только обычные файлы")
			return
		}
	}
	body, err := io.ReadAll(io.LimitReader(r.Body, maxVolumeFileBytes+1))
	if err != nil {
		dockerError(w, http.StatusBadRequest, err.Error())
		return
	}
	if int64(len(body)) > maxVolumeFileBytes {
		dockerError(w, http.StatusRequestEntityTooLarge,
			fmt.Sprintf("файл больше %d МиБ; уменьшите размер или используйте загрузку частями", maxVolumeFileBytes>>20))
		return
	}
	parent := filepath.Dir(target)
	if err := os.MkdirAll(parent, 0o755); err != nil {
		dockerError(w, http.StatusInternalServerError, err.Error())
		return
	}
	mode := os.FileMode(0o644)
	if fi, statErr := os.Lstat(target); statErr == nil {
		mode = fi.Mode().Perm()
	}
	tmp, err := os.CreateTemp(parent, ".stead-tmp-*")
	if err != nil {
		dockerError(w, http.StatusInternalServerError, err.Error())
		return
	}
	tmpName := tmp.Name()
	cleanup := func() {
		_ = tmp.Close()
		_ = os.Remove(tmpName)
	}
	if _, err := tmp.Write(body); err != nil {
		cleanup()
		dockerError(w, http.StatusInternalServerError, err.Error())
		return
	}
	if err := tmp.Chmod(mode); err != nil {
		cleanup()
		dockerError(w, http.StatusInternalServerError, err.Error())
		return
	}
	if err := tmp.Close(); err != nil {
		_ = os.Remove(tmpName)
		dockerError(w, http.StatusInternalServerError, err.Error())
		return
	}
	if err := os.Rename(tmpName, target); err != nil {
		_ = os.Remove(tmpName)
		dockerError(w, http.StatusInternalServerError, err.Error())
		return
	}
	fi, err := os.Lstat(target)
	if err != nil {
		dockerError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"volume": name,
		"path":   display,
		"size":   int64(len(body)),
		"mode":   fi.Mode().String(),
	})
}

func (a *Agent) handleVolumeDeleteFile(w http.ResponseWriter, r *http.Request, name, root string) {
	target, display, err := resolveVolumePath(root, r.URL.Query().Get("path"), false)
	if err != nil {
		volumeFileError(w, err)
		return
	}
	if display == "/" {
		dockerError(w, http.StatusBadRequest, "нельзя удалить корень тома; удалите том целиком")
		return
	}
	fi, err := os.Lstat(target)
	if err != nil {
		volumeFileError(w, err)
		return
	}
	recursive := r.URL.Query().Get("recursive") == "1" || strings.EqualFold(r.URL.Query().Get("recursive"), "true")
	if fi.IsDir() {
		entries, rerr := os.ReadDir(target)
		if rerr != nil {
			dockerError(w, http.StatusInternalServerError, rerr.Error())
			return
		}
		if len(entries) > 0 && !recursive {
			dockerError(w, http.StatusConflict, fmt.Sprintf("каталог %s не пуст; передайте recursive=1", display))
			return
		}
		if err := os.RemoveAll(target); err != nil {
			dockerError(w, http.StatusInternalServerError, err.Error())
			return
		}
	} else if err := os.Remove(target); err != nil {
		dockerError(w, http.StatusInternalServerError, err.Error())
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (a *Agent) handleVolumeRename(w http.ResponseWriter, r *http.Request, name, root string) {
	query := r.URL.Query()
	from := query.Get("from")
	to := query.Get("to")
	if strings.TrimSpace(from) == "" || strings.TrimSpace(to) == "" {
		dockerError(w, http.StatusBadRequest, "нужны параметры from и to")
		return
	}
	source, sourceDisplay, err := resolveVolumePath(root, from, false)
	if err != nil {
		volumeFileError(w, err)
		return
	}
	if sourceDisplay == "/" {
		dockerError(w, http.StatusBadRequest, "нельзя перемещать корень тома")
		return
	}
	dest, destDisplay, err := resolveVolumePath(root, to, true)
	if err != nil {
		volumeFileError(w, err)
		return
	}
	if destDisplay == "/" || destDisplay == sourceDisplay {
		dockerError(w, http.StatusBadRequest, "недопустимый путь назначения")
		return
	}
	overwrite := query.Get("overwrite") == "1"
	if _, err := os.Lstat(dest); err == nil {
		if !overwrite {
			dockerError(w, http.StatusConflict, fmt.Sprintf("%s уже существует", destDisplay))
			return
		}
		if err := os.RemoveAll(dest); err != nil {
			dockerError(w, http.StatusInternalServerError, err.Error())
			return
		}
	}
	if err := os.MkdirAll(filepath.Dir(dest), 0o755); err != nil {
		dockerError(w, http.StatusInternalServerError, err.Error())
		return
	}
	move := query.Get("move") != "0"
	if move {
		if err := os.Rename(source, dest); err != nil {
			dockerError(w, http.StatusInternalServerError, err.Error())
			return
		}
	} else if err := copyVolumeTree(source, dest); err != nil {
		dockerError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"from": sourceDisplay, "to": destDisplay, "moved": move})
}

func copyVolumeTree(source, dest string) error {
	info, err := os.Lstat(source)
	if err != nil {
		return err
	}
	if info.Mode()&os.ModeSymlink != 0 {
		return fmt.Errorf("символические ссылки не копируются")
	}
	if !info.IsDir() {
		if !info.Mode().IsRegular() {
			return fmt.Errorf("копируются только обычные файлы и каталоги")
		}
		data, err := os.ReadFile(source)
		if err != nil {
			return err
		}
		return os.WriteFile(dest, data, info.Mode().Perm())
	}
	if err := os.MkdirAll(dest, info.Mode().Perm()); err != nil {
		return err
	}
	entries, err := os.ReadDir(source)
	if err != nil {
		return err
	}
	for _, entry := range entries {
		if err := copyVolumeTree(filepath.Join(source, entry.Name()), filepath.Join(dest, entry.Name())); err != nil {
			return err
		}
	}
	return nil
}
