package main

import (
	"archive/tar"
	"bufio"
	"compress/gzip"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"

	containerd "github.com/containerd/containerd/v2/client"
	"github.com/containerd/containerd/v2/core/content"
	"github.com/containerd/containerd/v2/core/images"
	"github.com/containerd/errdefs"
	"github.com/opencontainers/go-digest"
	ocispec "github.com/opencontainers/image-spec/specs-go/v1"
)

func (a *Agent) findImageRecord(ref string) (images.Image, error) {
	service := a.client.ImageService()
	clean := strings.TrimSpace(ref)
	if clean != "" {
		for _, candidate := range []string{clean, normalizeImageRef(clean)} {
			if candidate == "" {
				continue
			}
			if info, err := service.Get(a.ctx, candidate); err == nil {
				return info, nil
			} else if !errdefs.IsNotFound(err) {
				return images.Image{}, err
			}
		}
	}
	list, err := service.List(a.ctx)
	if err != nil {
		return images.Image{}, err
	}
	for _, info := range list {
		display := displayImageRef(info.Name)
		digestStr := info.Target.Digest.String()
		if strings.EqualFold(display, clean) || strings.EqualFold(info.Name, clean) ||
			strings.EqualFold(digestStr, clean) ||
			(len(clean) >= 12 && strings.HasPrefix(strings.TrimPrefix(digestStr, "sha256:"), strings.TrimPrefix(clean, "sha256:"))) {
			return info, nil
		}
	}
	return images.Image{}, fmt.Errorf("%w: образ %s не найден", errdefs.ErrNotFound, ref)
}

func (a *Agent) handleImagesAction(w http.ResponseWriter, r *http.Request) {
	rest := strings.TrimPrefix(r.URL.Path, "/images/")
	switch {
	case strings.HasSuffix(rest, "/json") && r.Method == http.MethodGet:
		name, _ := url.PathUnescape(strings.TrimSuffix(rest, "/json"))
		a.handleImageInspect(w, name)
	case strings.HasSuffix(rest, "/tag") && r.Method == http.MethodPost:
		name, _ := url.PathUnescape(strings.TrimSuffix(rest, "/tag"))
		a.handleImageTag(w, r, name)
	case strings.HasSuffix(rest, "/get") && r.Method == http.MethodGet:
		name, _ := url.PathUnescape(strings.TrimSuffix(rest, "/get"))
		a.handleImageSave(w, r, []string{name})
	case strings.HasSuffix(rest, "/json"):
		dockerError(w, http.StatusMethodNotAllowed, "method not allowed")
	case strings.HasSuffix(rest, "/tag"):
		dockerError(w, http.StatusMethodNotAllowed, "method not allowed")
	default:
		dockerError(w, http.StatusNotFound, "unknown image endpoint")
	}
}

func (a *Agent) imageInspectConfig(image containerd.Image) (ocispec.Image, map[string]any, []string, error) {
	desc, err := image.Config(a.ctx)
	if err != nil {
		return ocispec.Image{}, nil, nil, err
	}
	blob, err := a.client.ContentStore().ReaderAt(a.ctx, desc)
	if err != nil {
		return ocispec.Image{}, nil, nil, err
	}
	defer blob.Close()
	data := make([]byte, blob.Size())
	if _, err := blob.ReadAt(data, 0); err != nil && err != io.EOF {
		return ocispec.Image{}, nil, nil, err
	}
	var cfg ocispec.Image
	if err := json.Unmarshal(data, &cfg); err != nil {
		return ocispec.Image{}, nil, nil, err
	}
	exposed := map[string]any{}
	for key := range cfg.Config.ExposedPorts {
		exposed[key] = map[string]any{}
	}
	volumes := map[string]any{}
	for key := range cfg.Config.Volumes {
		volumes[key] = map[string]any{}
	}
	configMap := map[string]any{
		"Hostname":     "",
		"Domainname":   "",
		"User":         cfg.Config.User,
		"AttachStdin":  false,
		"AttachStdout": false,
		"AttachStderr": false,
		"ExposedPorts": exposed,
		"Tty":          false,
		"OpenStdin":    false,
		"StdinOnce":    false,
		"Env":          append([]string{}, cfg.Config.Env...),
		"Cmd":          append([]string{}, cfg.Config.Cmd...),
		"Image":        "",
		"Volumes":      volumes,
		"WorkingDir":   cfg.Config.WorkingDir,
		"Entrypoint":   append([]string{}, cfg.Config.Entrypoint...),
		"OnBuild":      nil,
		"Labels":       cfg.Config.Labels,
		"StopSignal":   cfg.Config.StopSignal,
	}
	diffIDs := make([]string, 0, len(cfg.RootFS.DiffIDs))
	for _, d := range cfg.RootFS.DiffIDs {
		diffIDs = append(diffIDs, d.String())
	}
	return cfg, configMap, diffIDs, nil
}

func (a *Agent) handleImageInspect(w http.ResponseWriter, rawName string) {
	info, err := a.findImageRecord(rawName)
	if err != nil {
		dockerError(w, dockerStatusForError(err), err.Error())
		return
	}
	image := containerd.NewImage(a.client, info)
	cfg, configMap, diffIDs, err := a.imageInspectConfig(image)
	if err != nil {
		dockerError(w, http.StatusInternalServerError, fmt.Sprintf("конфигурация образа: %v", err))
		return
	}
	tags := []string{}
	if display := displayImageRef(info.Name); display != "" {
		tags = append(tags, display)
	}
	repo := info.Name
	if at := strings.Index(repo, "@"); at > 0 {
		repo = repo[:at]
	}
	repoDigest := repo + "@" + info.Target.Digest.String()
	created := info.CreatedAt
	if cfg.Created != nil && !cfg.Created.IsZero() {
		created = *cfg.Created
	}
	size := imageSize(a, info)
	writeJSON(w, http.StatusOK, map[string]any{
		"Id":              info.Target.Digest.String(),
		"RepoTags":        tags,
		"RepoDigests":     []string{repoDigest},
		"Parent":          "",
		"Comment":         "",
		"Created":         created.UTC().Format(time.RFC3339Nano),
		"Container":       "",
		"DockerVersion":   "",
		"Author":          "",
		"Config":          configMap,
		"Architecture":    cfg.Architecture,
		"Variant":         cfg.Variant,
		"Os":              cfg.OS,
		"OsVersion":       "",
		"Size":            size,
		"VirtualSize":     size,
		"GraphDriver":     map[string]any{"Name": "overlayfs", "Data": map[string]any{}},
		"RootFS":          map[string]any{"Type": "layers", "Layers": diffIDs},
		"Metadata":        map[string]any{"LastTagTime": "0001-01-01T00:00:00Z"},
		"ContainerConfig": configMap,
	})
}

func (a *Agent) handleImageTag(w http.ResponseWriter, r *http.Request, rawName string) {
	info, err := a.findImageRecord(rawName)
	if err != nil {
		dockerError(w, dockerStatusForError(err), err.Error())
		return
	}
	repo := strings.TrimSpace(r.URL.Query().Get("repo"))
	tag := strings.TrimSpace(r.URL.Query().Get("tag"))
	if repo == "" {
		dockerError(w, http.StatusBadRequest, "не указан repo")
		return
	}
	reference := repo
	if tag != "" {
		slash := strings.LastIndex(reference, "/")
		if !strings.Contains(reference[slash+1:], ":") && !strings.Contains(reference, "@") {
			reference = reference + ":" + tag
		}
	}
	normalized := normalizeImageRef(reference)
	if normalized == "" {
		dockerError(w, http.StatusBadRequest, "недопустимое имя образа")
		return
	}
	if normalized == info.Name {
		w.WriteHeader(http.StatusCreated)
		return
	}
	service := a.client.ImageService()
	now := time.Now().UTC()
	_, createErr := service.Create(a.ctx, images.Image{
		Name:      normalized,
		Target:    info.Target,
		CreatedAt: now,
		UpdatedAt: now,
	})
	if createErr != nil {
		if errdefs.IsAlreadyExists(createErr) {
			update := images.Image{
				Name:      normalized,
				Target:    info.Target,
				CreatedAt: info.CreatedAt,
				UpdatedAt: now,
			}
			if _, uerr := service.Update(a.ctx, update, "target"); uerr != nil {
				dockerError(w, dockerStatusForError(uerr), fmt.Sprintf("тег %s: %v", normalized, uerr))
				return
			}
		} else {
			dockerError(w, dockerStatusForError(createErr), fmt.Sprintf("тег %s: %v", normalized, createErr))
			return
		}
	}
	a.recordEvent("image", "tag", info.Target.Digest.String(),
		map[string]string{"name": normalized}, fmt.Sprintf("образу %s добавлен тег %s", displayImageRef(info.Name), displayImageRef(normalized)))
	w.WriteHeader(http.StatusCreated)
}

func (a *Agent) handleImagePrune(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		dockerError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	list, err := a.client.ImageService().List(a.ctx)
	if err != nil {
		dockerError(w, http.StatusInternalServerError, fmt.Sprintf("образы: %v", err))
		return
	}
	used := map[string]bool{}
	a.mu.Lock()
	for _, mc := range a.containers {
		used[strings.TrimSpace(mc.ImageID)] = true
		used[strings.TrimSpace(mc.ImageRef)] = true
		if mc.ImageID != "" {
			used[strings.TrimPrefix(mc.ImageID, "sha256:")] = true
		}
	}
	a.mu.Unlock()
	var deleted []map[string]string
	var reclaimed int64
	for _, info := range list {
		name := info.Name
		if displayImageRef(name) == "" {
			continue // образ без тега: не удаляем без явного запроса
		}
		digest := info.Target.Digest.String()
		if used[name] || used[digest] || used[strings.TrimPrefix(digest, "sha256:")] || used[displayImageRef(name)] {
			continue
		}
		size := imageSize(a, info)
		if err := a.client.ImageService().Delete(a.ctx, name); err != nil {
			continue
		}
		reclaimed += size
		deleted = append(deleted, map[string]string{"Deleted": name})
	}
	if deleted == nil {
		deleted = []map[string]string{}
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ImagesDeleted":  deleted,
		"SpaceReclaimed": reclaimed,
	})
}

type saveManifestEntry struct {
	Config   string   `json:"Config"`
	RepoTags []string `json:"RepoTags"`
	Layers   []string `json:"Layers"`
}

type saveLayer struct {
	path string
	file string
	temp string
}

type saveImage struct {
	info       images.Image
	configData []byte
	configName string
	layers     []saveLayer
	tags       []string
}

func readContentBlob(a *Agent, desc ocispec.Descriptor) ([]byte, error) {
	reader, err := a.client.ContentStore().ReaderAt(a.ctx, desc)
	if err != nil {
		return nil, err
	}
	defer reader.Close()
	data := make([]byte, reader.Size())
	if _, err := reader.ReadAt(data, 0); err != nil && err != io.EOF {
		return nil, err
	}
	return data, nil
}

// handleImageSave отдаёт образ(ы) в формате OCI image layout tar:
// oci-layout, index.json и blobs/sha256/<digest> без перепаковки слоёв.
func (a *Agent) handleImageSave(w http.ResponseWriter, r *http.Request, names []string) {
	if len(names) == 0 {
		for _, raw := range r.URL.Query()["names"] {
			for _, n := range strings.Split(raw, ",") {
				if trimmed := strings.TrimSpace(n); trimmed != "" {
					names = append(names, trimmed)
				}
			}
		}
	}
	if len(names) == 0 {
		dockerError(w, http.StatusBadRequest, "не указаны образы (names)")
		return
	}
	type saveEntry struct {
		cont     ocispec.Descriptor
		refName  string
		manifest ocispec.Manifest
		config   ocispec.Descriptor
	}
	entries := make([]saveEntry, 0, len(names))
	blobs := map[string]ocispec.Descriptor{}
	for _, rawName := range names {
		info, err := a.findImageRecord(rawName)
		if err != nil {
			dockerError(w, dockerStatusForError(err), err.Error())
			return
		}
		manifestBlob, err := readContentBlob(a, info.Target)
		if err != nil {
			dockerError(w, http.StatusInternalServerError, err.Error())
			return
		}
		var manifest ocispec.Manifest
		if err := json.Unmarshal(manifestBlob, &manifest); err != nil {
			dockerError(w, http.StatusInternalServerError, fmt.Sprintf("манифест образа: %v", err))
			return
		}
		// Проверяем, что конфигурация и все слои есть в content store и их
		// digest'ы сходятся с дескрипторами.
		checkBlob := func(desc ocispec.Descriptor) error {
			if desc.Digest == "" || desc.Size < 0 {
				return fmt.Errorf("дескриптор %s без digest/размера", desc.MediaType)
			}
			if _, err := a.client.ContentStore().Info(a.ctx, desc.Digest); err != nil {
				return fmt.Errorf("блоб %s отсутствует: %w", desc.Digest, err)
			}
			blobs[desc.Digest.String()] = desc
			return nil
		}
		if err := checkBlob(info.Target); err != nil {
			dockerError(w, http.StatusInternalServerError, err.Error())
			return
		}
		if err := checkBlob(manifest.Config); err != nil {
			dockerError(w, http.StatusInternalServerError, err.Error())
			return
		}
		for _, layer := range manifest.Layers {
			if err := checkBlob(layer); err != nil {
				dockerError(w, http.StatusInternalServerError, err.Error())
				return
			}
		}
		entries = append(entries, saveEntry{
			cont:     info.Target,
			refName:  displayImageRef(info.Name),
			manifest: manifest,
			config:   manifest.Config,
		})
	}
	indexManifests := make([]ocispec.Descriptor, 0, len(entries))
	for _, entry := range entries {
		annotations := map[string]string{}
		if entry.refName != "" {
			annotations[ocispec.AnnotationRefName] = entry.refName
		}
		desc := entry.cont
		desc.Annotations = annotations
		indexManifests = append(indexManifests, desc)
	}
	indexData, _ := json.Marshal(map[string]any{
		"schemaVersion": 2,
		"mediaType":     ocispec.MediaTypeImageIndex,
		"manifests":     indexManifests,
	})
	layoutData := []byte(`{"imageLayoutVersion":"1.0.0"}`)
	w.Header().Set("Content-Type", "application/x-tar")
	w.Header().Set("Content-Disposition", `attachment; filename="images.tar"`)
	w.WriteHeader(http.StatusOK)
	tw := tar.NewWriter(w)
	writeBytes := func(name string, data []byte) error {
		if err := tw.WriteHeader(&tar.Header{Name: name, Mode: 0o644, Size: int64(len(data)), ModTime: time.Now()}); err != nil {
			return err
		}
		_, err := tw.Write(data)
		return err
	}
	if err := writeBytes("oci-layout", layoutData); err != nil {
		return
	}
	if err := writeBytes("index.json", indexData); err != nil {
		return
	}
	digests := make([]string, 0, len(blobs))
	for d := range blobs {
		digests = append(digests, d)
	}
	// Порядок: конфигурации, затем слои, затем манифесты — так удобнее читать.
	mediaRank := func(desc ocispec.Descriptor) int {
		switch {
		case strings.Contains(desc.MediaType, "config"):
			return 0
		case strings.Contains(desc.MediaType, "manifest"):
			return 2
		default:
			return 1
		}
	}
	for i := 0; i < len(digests); i++ {
		for j := i + 1; j < len(digests); j++ {
			left := blobs[digests[i]]
			right := blobs[digests[j]]
			if mediaRank(right) < mediaRank(left) {
				digests[i], digests[j] = digests[j], digests[i]
			}
		}
	}
	for _, digestKey := range digests {
		desc := blobs[digestKey]
		reader, err := a.client.ContentStore().ReaderAt(a.ctx, desc)
		if err != nil {
			return
		}
		header := &tar.Header{
			Name: "blobs/sha256/" + strings.TrimPrefix(digestKey, "sha256:"),
			Mode: 0o644, Size: desc.Size, ModTime: time.Now(),
		}
		if err := tw.WriteHeader(header); err != nil {
			_ = reader.Close()
			return
		}
		_, err = io.CopyN(tw, io.NewSectionReader(reader, 0, desc.Size), desc.Size)
		_ = reader.Close()
		if err != nil {
			return
		}
	}
	_ = tw.Close()
}

// handleImageLoad принимает OCI image layout tar и раскладывает образы в
// containerd (content store и снапшоты), проверяя digest каждого блоба.
func (a *Agent) handleImageLoad(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		dockerError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	reader, err := unpackLoadArchive(r)
	if err != nil {
		dockerError(w, http.StatusBadRequest, err.Error())
		return
	}
	defer reader.Close()
	stream := io.Reader(reader)
	buffered := bufio.NewReader(stream)
	head, _ := buffered.Peek(2)
	if len(head) == 2 && head[0] == 0x1f && head[1] == 0x8b {
		gz, gerr := gzip.NewReader(buffered)
		if gerr != nil {
			dockerError(w, http.StatusBadRequest, "архив не читается: "+gerr.Error())
			return
		}
		defer gz.Close()
		stream = gz
	} else {
		stream = buffered
	}
	tarReader := tar.NewReader(stream)
	var indexData []byte
	loadedBlobs := map[digest.Digest]bool{}
	cs := a.client.ContentStore()
	for {
		header, terr := tarReader.Next()
		if terr == io.EOF {
			break
		}
		if terr != nil {
			dockerError(w, http.StatusBadRequest, "tar архива образа: "+terr.Error())
			return
		}
		name := strings.TrimPrefix(header.Name, "./")
		switch {
		case name == "index.json":
			data, rerr := io.ReadAll(io.LimitReader(tarReader, 16<<20))
			if rerr != nil {
				dockerError(w, http.StatusBadRequest, rerr.Error())
				return
			}
			indexData = data
		case strings.HasPrefix(name, "blobs/sha256/"):
			hexDigest := strings.TrimPrefix(name, "blobs/sha256/")
			expected := digest.NewDigestFromEncoded(digest.SHA256, hexDigest)
			if err := expected.Validate(); err != nil {
				dockerError(w, http.StatusBadRequest, fmt.Sprintf("недопустимый digest блоба %q", name))
				return
			}
			if header.Size > 4<<30 {
				dockerError(w, http.StatusBadRequest, "блоб слишком большой")
				return
			}
			desc := ocispec.Descriptor{MediaType: ocispec.MediaTypeImageLayer, Digest: expected, Size: header.Size}
			writer, werr := cs.Writer(a.ctx, content.WithDescriptor(desc), content.WithRef("load-"+hexDigest))
			if werr != nil {
				if errdefs.IsAlreadyExists(werr) {
					// Блоб уже есть; дочитываем и проверяем digest на лету.
					hasher := sha256.New()
					if _, cerr := io.CopyN(hasher, tarReader, header.Size); cerr != nil {
						dockerError(w, http.StatusBadRequest, cerr.Error())
						return
					}
					got := digest.NewDigestFromBytes(digest.SHA256, hasher.Sum(nil))
					if got != expected {
						dockerError(w, http.StatusBadRequest, fmt.Sprintf("digest блоба не сошёлся: %s != %s", got, expected))
						return
					}
					loadedBlobs[expected] = true
					continue
				}
				dockerError(w, http.StatusInternalServerError, "content store: "+werr.Error())
				return
			}
			hasher := sha256.New()
			if _, cerr := io.CopyN(io.MultiWriter(writer, hasher), tarReader, header.Size); cerr != nil {
				_ = writer.Close()
				dockerError(w, http.StatusBadRequest, cerr.Error())
				return
			}
			got := digest.NewDigestFromBytes(digest.SHA256, hasher.Sum(nil))
			if got != expected {
				_ = writer.Close()
				dockerError(w, http.StatusBadRequest, fmt.Sprintf("digest блоба не сошёлся: %s != %s", got, expected))
				return
			}
			if cerr := writer.Commit(a.ctx, header.Size, expected); cerr != nil && !errdefs.IsAlreadyExists(cerr) {
				_ = writer.Close()
				dockerError(w, http.StatusInternalServerError, "запись блоба: "+cerr.Error())
				return
			}
			_ = writer.Close()
			loadedBlobs[expected] = true
		}
	}
	if len(indexData) == 0 {
		dockerError(w, http.StatusBadRequest, "в архиве нет index.json (ожидается OCI image layout)")
		return
	}
	var index ocispec.Index
	if err := json.Unmarshal(indexData, &index); err != nil {
		dockerError(w, http.StatusBadRequest, "index.json: "+err.Error())
		return
	}
	service := a.client.ImageService()
	var loaded []string
	for _, desc := range index.Manifests {
		refName := ""
		if desc.Annotations != nil {
			refName = strings.TrimSpace(desc.Annotations[ocispec.AnnotationRefName])
		}
		if refName == "" {
			dockerError(w, http.StatusBadRequest, "манифест в index.json без тега (annotation org.opencontainers.image.ref.name)")
			return
		}
		normalized := normalizeImageRef(refName)
		if normalized == "" {
			dockerError(w, http.StatusBadRequest, "недопустимое имя образа: "+refName)
			return
		}
		// Проверяем manifest.json и конфиг по digest, чтобы не создать битую запись.
		if _, ok := loadedBlobs[desc.Digest]; !ok {
			if _, ierr := cs.Info(a.ctx, desc.Digest); ierr != nil {
				dockerError(w, http.StatusBadRequest, fmt.Sprintf("в архиве нет манифеста %s", desc.Digest))
				return
			}
		}
		manifestBlob, rerr := readContentBlob(a, ocispec.Descriptor{MediaType: desc.MediaType, Digest: desc.Digest, Size: desc.Size})
		if rerr != nil {
			dockerError(w, http.StatusBadRequest, fmt.Sprintf("манифест %s: %v", desc.Digest, rerr))
			return
		}
		if digest.FromBytes(manifestBlob) != desc.Digest {
			dockerError(w, http.StatusBadRequest, "digest манифеста не сошёлся с index.json")
			return
		}
		var manifest ocispec.Manifest
		if err := json.Unmarshal(manifestBlob, &manifest); err != nil {
			dockerError(w, http.StatusBadRequest, "манифест: "+err.Error())
			return
		}
		for _, item := range append([]ocispec.Descriptor{manifest.Config}, manifest.Layers...) {
			blob, berr := readContentBlob(a, item)
			if berr != nil {
				dockerError(w, http.StatusBadRequest, fmt.Sprintf("блоб %s: %v", item.Digest, berr))
				return
			}
			if digest.FromBytes(blob) != item.Digest {
				dockerError(w, http.StatusBadRequest, fmt.Sprintf("digest блоба %s не сошёлся", item.Digest))
				return
			}
		}
		now := time.Now().UTC()
		_, cerr := service.Create(a.ctx, images.Image{
			Name: normalized, Target: desc, CreatedAt: now, UpdatedAt: now,
		})
		if cerr != nil {
			if errdefs.IsAlreadyExists(cerr) {
				_, _ = service.Update(a.ctx, images.Image{Name: normalized, Target: desc, CreatedAt: now, UpdatedAt: now}, "target")
			} else {
				dockerError(w, http.StatusInternalServerError, cerr.Error())
				return
			}
		}
		image := containerd.NewImage(a.client, images.Image{Name: normalized, Target: desc})
		if err := image.Unpack(a.ctx, snapshotter); err != nil {
			dockerError(w, http.StatusInternalServerError, fmt.Sprintf("образ %s загружен, но не разложен: %v", refName, err))
			return
		}
		loaded = append(loaded, refName)
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusOK)
	for _, line := range loaded {
		data, _ := json.Marshal(map[string]string{"stream": "Loaded image: " + line + "\n"})
		_, _ = w.Write(append(data, '\n'))
	}
}

func unpackLoadArchive(r *http.Request) (io.ReadCloser, error) {
	return r.Body, nil
}

// streamContentBlob читает слой, проверяя digest сжатого блоба, и
// распаковывает gzip при необходимости.
func streamContentBlob(a *Agent, desc ocispec.Descriptor, dst io.Writer) error {
	reader, err := a.client.ContentStore().ReaderAt(a.ctx, desc)
	if err != nil {
		return err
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
			return gerr
		}
		defer gz.Close()
		source = gz
	}
	if _, err := io.Copy(dst, source); err != nil {
		return err
	}
	if desc.Digest != "" {
		got := digest.NewDigestFromBytes(digest.SHA256, rawHasher.Sum(nil))
		if got != desc.Digest {
			return fmt.Errorf("digest слоя не сошёлся: %s != %s", got, desc.Digest)
		}
	}
	return nil
}
