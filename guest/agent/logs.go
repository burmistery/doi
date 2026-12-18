package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	defaultLogTailLines = 400
	logTailChunk        = 32 << 10
	maxLogTailScanBytes = 32 << 20
	logSettingsFileName = "log-settings.json"
)

var logSegmentMaxBytes int64 = 4 << 20

var errLogSessionNotFound = errors.New("сеанс журнала не найден")

// LogSettings — настройки автоочистки журналов контейнеров. RetentionDays=0
// и MaxTotalBytes=0 означают «без ограничения».
type LogSettings struct {
	RetentionDays int   `json:"retentionDays"`
	MaxTotalBytes int64 `json:"maxTotalBytes"`
}

func defaultLogSettings() LogSettings {
	return LogSettings{
		RetentionDays: configLogRetentionDays,
		MaxTotalBytes: int64(configLogMaxTotalMB) << 20,
	}
}

func validateLogSettings(s LogSettings) error {
	if s.RetentionDays < 0 || s.RetentionDays > 3650 {
		return fmt.Errorf("retentionDays должно быть от 0 до 3650")
	}
	if s.MaxTotalBytes < 0 || s.MaxTotalBytes > 1<<40 {
		return fmt.Errorf("maxTotalBytes должно быть от 0 до 1 ТБ")
	}
	return nil
}

func logSettingsPath(root string) string {
	return filepath.Join(root, logSettingsFileName)
}

func loadLogSettingsFile(root string) LogSettings {
	s := defaultLogSettings()
	data, err := os.ReadFile(logSettingsPath(root))
	if err != nil {
		return s
	}
	var loaded LogSettings
	if json.Unmarshal(data, &loaded) != nil || validateLogSettings(loaded) != nil {
		return s
	}
	return loaded
}

func saveLogSettingsFile(root string, s LogSettings) error {
	if err := validateLogSettings(s); err != nil {
		return err
	}
	if err := os.MkdirAll(root, 0o755); err != nil {
		return err
	}
	data, err := json.MarshalIndent(s, "", "  ")
	if err != nil {
		return err
	}
	tmp := logSettingsPath(root) + ".tmp"
	if err := os.WriteFile(tmp, append(data, '\n'), 0o644); err != nil {
		return err
	}
	return os.Rename(tmp, logSettingsPath(root))
}

// sessionMeta — метаданные одного запуска контейнера. Хранятся в
// stateDir/containers/<id>/sessions/<номер>.json; номер сеанса растёт от 1.
type sessionMeta struct {
	ID          int    `json:"id"`
	StartedAt   string `json:"startedAt"`
	EndedAt     string `json:"endedAt,omitempty"`
	DurationMs  int64  `json:"durationMs,omitempty"`
	ExitCode    *int   `json:"exitCode,omitempty"`
	Interrupted bool   `json:"interrupted,omitempty"`
}

// LogSession — сеанс в ответе API: метаданные плюс вычисленные размер и
// признак активного запуска.
type LogSession struct {
	ID          int    `json:"id"`
	StartedAt   string `json:"startedAt"`
	EndedAt     string `json:"endedAt,omitempty"`
	DurationMs  int64  `json:"durationMs"`
	ExitCode    *int   `json:"exitCode,omitempty"`
	Interrupted bool   `json:"interrupted,omitempty"`
	Running     bool   `json:"running"`
	LogBytes    int64  `json:"logBytes"`
	Segments    int    `json:"segments,omitempty"`
}

func containerStateDir(root, containerID string) string {
	return filepath.Join(root, "containers", containerID)
}

func sessionsDir(root, containerID string) string {
	return filepath.Join(containerStateDir(root, containerID), "sessions")
}

func legacyLogPath(root, containerID string) string {
	return filepath.Join(containerStateDir(root, containerID), "log")
}

func sessionJSONPath(dir string, id int) string {
	return filepath.Join(dir, strconv.Itoa(id)+".json")
}

func sessionBaseLogPath(dir string, id int) string {
	return filepath.Join(dir, strconv.Itoa(id)+".log")
}

// sessionLogFiles возвращает сегменты журнала сеанса в хронологическом
// порядке: сначала самые старые резервные копии (`.N` с большим N), затем
// текущий `<id>.log`.
func sessionLogFiles(sdir string, id int) []string {
	entries, err := os.ReadDir(sdir)
	if err != nil {
		return nil
	}
	base := strconv.Itoa(id) + ".log"
	type segment struct {
		name string
		idx  int
	}
	var segments []segment
	for _, entry := range entries {
		if entry.IsDir() {
			continue
		}
		name := entry.Name()
		if name == base {
			segments = append(segments, segment{name: name, idx: 0})
			continue
		}
		if strings.HasPrefix(name, base+".") {
			suffix := strings.TrimPrefix(name, base+".")
			n, err := strconv.Atoi(suffix)
			if err == nil && n > 0 {
				segments = append(segments, segment{name: name, idx: n})
			}
		}
	}
	sort.Slice(segments, func(i, j int) bool { return segments[i].idx > segments[j].idx })
	out := make([]string, 0, len(segments))
	for _, seg := range segments {
		out = append(out, filepath.Join(sdir, seg.name))
	}
	return out
}

func sessionLogFilesForContainer(root, containerID string, id int) []string {
	return sessionLogFiles(sessionsDir(root, containerID), id)
}

func filesSize(paths []string) int64 {
	var total int64
	for _, path := range paths {
		if info, err := os.Stat(path); err == nil {
			total += info.Size()
		}
	}
	return total
}

func nextSessionID(sdir string) int {
	entries, err := os.ReadDir(sdir)
	if err != nil {
		return 1
	}
	maxID := 0
	for _, entry := range entries {
		name := entry.Name()
		if entry.IsDir() {
			continue
		}
		candidate := ""
		switch {
		case strings.HasSuffix(name, ".json"):
			candidate = strings.TrimSuffix(name, ".json")
		case name == "x":
			continue
		default:
			dot := strings.Index(name, ".log")
			if dot <= 0 {
				continue
			}
			candidate = name[:dot]
		}
		n, err := strconv.Atoi(candidate)
		if err == nil && n > maxID {
			maxID = n
		}
	}
	return maxID + 1
}

func readSessionMeta(path string) (sessionMeta, error) {
	var meta sessionMeta
	data, err := os.ReadFile(path)
	if err != nil {
		return meta, err
	}
	if err := json.Unmarshal(data, &meta); err != nil {
		return meta, err
	}
	return meta, nil
}

func writeJSONAtomic(path string, value any) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	data, err := json.MarshalIndent(value, "", "  ")
	if err != nil {
		return err
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, append(data, '\n'), 0o644); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

func writeSessionStart(root, containerID string, id int, startedAt string) error {
	meta := sessionMeta{ID: id, StartedAt: startedAt}
	return writeJSONAtomic(sessionJSONPath(sessionsDir(root, containerID), id), meta)
}

func finishLogSessionAt(root, containerID string, id int, endedAt string, exitCode int) error {
	if id <= 0 {
		return nil
	}
	path := sessionJSONPath(sessionsDir(root, containerID), id)
	meta, err := readSessionMeta(path)
	if err != nil {
		if !os.IsNotExist(err) {
			return err
		}
		meta = sessionMeta{ID: id, StartedAt: endedAt}
	}
	meta.EndedAt = endedAt
	code := exitCode
	meta.ExitCode = &code
	meta.Interrupted = false
	meta.DurationMs = durationBetween(meta.StartedAt, endedAt)
	return writeJSONAtomic(path, meta)
}

func durationBetween(startRaw, endRaw string) int64 {
	start, errStart := time.Parse(time.RFC3339Nano, startRaw)
	end, errEnd := time.Parse(time.RFC3339Nano, endRaw)
	if errStart != nil || errEnd != nil || end.Before(start) {
		return 0
	}
	return end.Sub(start).Milliseconds()
}

func finalizeInterruptedSessions(root string) {
	containersRoot := filepath.Join(root, "containers")
	entries, err := os.ReadDir(containersRoot)
	if err != nil {
		return
	}
	now := nowRFC3339Nano()
	for _, entry := range entries {
		if !entry.IsDir() {
			continue
		}
		sdir := filepath.Join(containersRoot, entry.Name(), "sessions")
		files, err := os.ReadDir(sdir)
		if err != nil {
			continue
		}
		for _, file := range files {
			if file.IsDir() || !strings.HasSuffix(file.Name(), ".json") {
				continue
			}
			path := filepath.Join(sdir, file.Name())
			meta, err := readSessionMeta(path)
			if err != nil || meta.EndedAt != "" {
				continue
			}
			meta.EndedAt = now
			code := -1
			meta.ExitCode = &code
			meta.Interrupted = true
			meta.DurationMs = durationBetween(meta.StartedAt, now)
			_ = writeJSONAtomic(path, meta)
		}
	}
}

func listLogSessions(root, containerID string, containerRunning bool) ([]LogSession, error) {
	sdir := sessionsDir(root, containerID)
	entries, err := os.ReadDir(sdir)
	if err != nil {
		if os.IsNotExist(err) {
			return []LogSession{}, nil
		}
		return nil, err
	}
	out := make([]LogSession, 0, len(entries))
	for _, entry := range entries {
		if entry.IsDir() || !strings.HasSuffix(entry.Name(), ".json") {
			continue
		}
		meta, err := readSessionMeta(filepath.Join(sdir, entry.Name()))
		if err != nil || meta.ID <= 0 {
			continue
		}
		files := sessionLogFiles(sdir, meta.ID)
		active := meta.EndedAt == ""
		out = append(out, LogSession{
			ID:          meta.ID,
			StartedAt:   meta.StartedAt,
			EndedAt:     meta.EndedAt,
			DurationMs:  meta.DurationMs,
			ExitCode:    meta.ExitCode,
			Interrupted: meta.Interrupted,
			Running:     active && containerRunning,
			LogBytes:    filesSize(files),
			Segments:    len(files),
		})
	}
	sort.Slice(out, func(i, j int) bool { return out[i].ID > out[j].ID })
	return out, nil
}

func latestSessionID(root, containerID string) (int, bool) {
	sdir := sessionsDir(root, containerID)
	entries, err := os.ReadDir(sdir)
	if err != nil {
		return 0, false
	}
	maxID := 0
	for _, entry := range entries {
		if entry.IsDir() || !strings.HasSuffix(entry.Name(), ".json") {
			continue
		}
		if meta, err := readSessionMeta(filepath.Join(sdir, entry.Name())); err == nil && meta.ID > maxID {
			maxID = meta.ID
		}
	}
	return maxID, maxID > 0
}

func latestLogPath(root, containerID string) string {
	if id, ok := latestSessionID(root, containerID); ok {
		return sessionBaseLogPath(sessionsDir(root, containerID), id)
	}
	return legacyLogPath(root, containerID)
}

func deleteSessionFiles(root, containerID string, id int) int64 {
	sdir := sessionsDir(root, containerID)
	files := append(sessionLogFiles(sdir, id), sessionJSONPath(sdir, id))
	var freed int64
	for _, path := range files {
		if info, err := os.Stat(path); err == nil {
			freed += info.Size()
		}
		_ = os.Remove(path)
	}
	return freed
}

// clearContainerLogsOnDisk очищает журналы контейнера. При активном
// sessionLogWriter его текущий сеанс не удаляется, а обнуляется (Reset).
func clearContainerLogsOnDisk(root, containerID string, sessionID *int, writer *sessionLogWriter) (int64, error) {
	var freed int64
	sdir := sessionsDir(root, containerID)
	if sessionID != nil {
		if *sessionID == 0 {
			path := legacyLogPath(root, containerID)
			if info, err := os.Stat(path); err == nil {
				freed += info.Size()
				if err := os.Remove(path); err != nil {
					return freed, err
				}
			}
			return freed, nil
		}
		if writer != nil && !writer.closed && writer.sessionID == *sessionID {
			return 0, writer.Reset()
		}
		if _, err := os.Stat(sessionJSONPath(sdir, *sessionID)); os.IsNotExist(err) && len(sessionLogFiles(sdir, *sessionID)) == 0 {
			return 0, errLogSessionNotFound
		}
		return deleteSessionFiles(root, containerID, *sessionID), nil
	}

	activeID := 0
	if writer != nil && !writer.closed {
		activeID = writer.sessionID
		if err := writer.Reset(); err != nil {
			return 0, err
		}
		// Активный сеанс остаётся в списке (без строк); остальные удаляем.
		entries, _ := os.ReadDir(sdir)
		for _, entry := range entries {
			if entry.IsDir() {
				continue
			}
			name := entry.Name()
			if strings.HasPrefix(name, strconv.Itoa(activeID)+".json") {
				continue
			}
			if strings.HasPrefix(name, strconv.Itoa(activeID)+".log") {
				continue
			}
			info, _ := entry.Info()
			if info != nil {
				freed += info.Size()
			}
			_ = os.Remove(filepath.Join(sdir, name))
		}
		legacy := legacyLogPath(root, containerID)
		if info, err := os.Stat(legacy); err == nil {
			freed += info.Size()
			_ = os.Remove(legacy)
		}
		return freed, nil
	}
	entries, _ := os.ReadDir(sdir)
	for _, entry := range entries {
		if entry.IsDir() {
			continue
		}
		info, _ := entry.Info()
		if info != nil {
			freed += info.Size()
		}
		_ = os.Remove(filepath.Join(sdir, entry.Name()))
	}
	legacy := legacyLogPath(root, containerID)
	if info, err := os.Stat(legacy); err == nil {
		freed += info.Size()
		_ = os.Remove(legacy)
	}
	return freed, nil
}

type logPruneReport struct {
	DeletedSessions int   `json:"deletedSessions"`
	FreedBytes      int64 `json:"freedBytes"`
	TotalBytes      int64 `json:"totalBytes"`
	SessionCount    int   `json:"sessionCount"`
	ContainerCount  int   `json:"containerCount"`
	RetentionDays   int   `json:"retentionDays"`
	MaxTotalBytes   int64 `json:"maxTotalBytes"`
}

func logsReport(root string, settings LogSettings) logPruneReport {
	report := logPruneReport{
		RetentionDays: settings.RetentionDays,
		MaxTotalBytes: settings.MaxTotalBytes,
	}
	containersRoot := filepath.Join(root, "containers")
	entries, err := os.ReadDir(containersRoot)
	if err != nil {
		return report
	}
	for _, entry := range entries {
		if !entry.IsDir() {
			continue
		}
		dir := filepath.Join(containersRoot, entry.Name())
		containerHasLogs := false
		sdir := filepath.Join(dir, "sessions")
		if sessionEntries, err := os.ReadDir(sdir); err == nil {
			for _, se := range sessionEntries {
				if se.IsDir() {
					continue
				}
				name := se.Name()
				if strings.HasSuffix(name, ".json") {
					report.SessionCount++
					continue
				}
				if name == "" || !strings.Contains(name, ".log") {
					continue
				}
				if info, err := se.Info(); err == nil {
					report.TotalBytes += info.Size()
					containerHasLogs = true
				}
			}
		}
		if info, err := os.Stat(filepath.Join(dir, "log")); err == nil {
			report.TotalBytes += info.Size()
			containerHasLogs = true
		}
		if sessionEntries, err := os.ReadDir(sdir); err == nil {
			for _, se := range sessionEntries {
				if !se.IsDir() && strings.Contains(se.Name(), ".log") {
					containerHasLogs = true
				}
			}
		}
		if containerHasLogs {
			report.ContainerCount++
		}
	}
	return report
}

func parseLogTime(raw string) time.Time {
	if raw == "" {
		return time.Time{}
	}
	if t, err := time.Parse(time.RFC3339Nano, raw); err == nil {
		return t
	}
	if t, err := time.Parse(time.RFC3339, raw); err == nil {
		return t
	}
	return time.Time{}
}

type pruneCandidate struct {
	containerID string
	id          int
	endTime     time.Time
	size        int64
}

func pruneLogs(root string, settings LogSettings, now time.Time) (logPruneReport, error) {
	if err := validateLogSettings(settings); err != nil {
		return logPruneReport{}, err
	}
	containersRoot := filepath.Join(root, "containers")
	entries, err := os.ReadDir(containersRoot)
	if err != nil {
		if os.IsNotExist(err) {
			report := logsReport(root, settings)
			return report, nil
		}
		return logPruneReport{}, err
	}
	var candidates []pruneCandidate
	var activeSize int64
	for _, entry := range entries {
		if !entry.IsDir() {
			continue
		}
		sdir := filepath.Join(containersRoot, entry.Name(), "sessions")
		files, err := os.ReadDir(sdir)
		if err != nil {
			continue
		}
		for _, file := range files {
			if file.IsDir() || !strings.HasSuffix(file.Name(), ".json") {
				continue
			}
			meta, err := readSessionMeta(filepath.Join(sdir, file.Name()))
			if err != nil || meta.ID <= 0 {
				continue
			}
			size := filesSize(sessionLogFiles(sdir, meta.ID))
			if meta.EndedAt == "" {
				activeSize += size
				continue
			}
			endTime := parseLogTime(meta.EndedAt)
			if endTime.IsZero() {
				endTime = parseLogTime(meta.StartedAt)
			}
			candidates = append(candidates, pruneCandidate{
				containerID: entry.Name(),
				id:          meta.ID,
				endTime:     endTime,
				size:        size,
			})
		}
	}
	report := logsReport(root, settings)
	var freed int64
	deleted := 0
	removeCandidate := func(c pruneCandidate) {
		freed += deleteSessionFiles(root, c.containerID, c.id)
		deleted++
	}
	if settings.RetentionDays > 0 {
		cutoff := now.Add(-time.Duration(settings.RetentionDays) * 24 * time.Hour)
		kept := candidates[:0]
		for _, c := range candidates {
			if !c.endTime.IsZero() && c.endTime.Before(cutoff) {
				removeCandidate(c)
				continue
			}
			kept = append(kept, c)
		}
		candidates = kept
	}
	if settings.MaxTotalBytes > 0 {
		var total int64 = activeSize
		for _, c := range candidates {
			total += c.size
		}
		sort.Slice(candidates, func(i, j int) bool { return candidates[i].endTime.Before(candidates[j].endTime) })
		for _, c := range candidates {
			if total <= settings.MaxTotalBytes {
				break
			}
			removeCandidate(c)
			total -= c.size
		}
	}
	report = logsReport(root, settings)
	report.DeletedSessions = deleted
	report.FreedBytes = freed
	return report, nil
}

// sessionLogWriter — писатель журнала одного сеанса с ротацией по размеру.
// containerd пишет stdout/stderr через него; старые сегменты удаляются, когда
// журнал сеанса превышает общий лимит хранения.
type sessionLogWriter struct {
	mu          sync.Mutex
	root        string
	containerID string
	sessionID   int
	maxTotal    int64
	segmentMax  int64
	current     *os.File
	currentSize int64
	totalBytes  int64
	closed      bool
}

func newSessionLogWriter(root, containerID string, settings LogSettings) (*sessionLogWriter, error) {
	sdir := sessionsDir(root, containerID)
	if err := os.MkdirAll(sdir, 0o755); err != nil {
		return nil, err
	}
	id := nextSessionID(sdir)
	segmentMax := logSegmentMaxBytes
	maxTotal := settings.MaxTotalBytes
	if maxTotal > 0 && maxTotal < segmentMax*2 {
		segmentMax = maxTotal / 2
		if segmentMax < 4096 {
			segmentMax = maxTotal
		}
		if segmentMax < 1024 {
			segmentMax = 1024
		}
	}
	base := sessionBaseLogPath(sdir, id)
	// На случай остатков от прерванного запуска с тем же номером.
	_ = os.Remove(base)
	file, err := os.OpenFile(base, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o644)
	if err != nil {
		return nil, err
	}
	return &sessionLogWriter{
		root:        root,
		containerID: containerID,
		sessionID:   id,
		maxTotal:    maxTotal,
		segmentMax:  segmentMax,
		current:     file,
	}, nil
}

func (w *sessionLogWriter) sessionDir() string {
	return sessionsDir(w.root, w.containerID)
}

func (w *sessionLogWriter) Write(p []byte) (int, error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.closed || w.current == nil {
		return 0, os.ErrClosed
	}
	if len(p) == 0 {
		return 0, nil
	}
	if w.currentSize > 0 && w.currentSize+int64(len(p)) > w.segmentMax {
		if err := w.rotateLocked(); err != nil {
			return 0, err
		}
	}
	n, err := w.current.Write(p)
	if n > 0 {
		w.currentSize += int64(n)
		w.totalBytes += int64(n)
	}
	if err == nil && w.maxTotal > 0 && w.totalBytes > w.maxTotal {
		_ = w.trimOldBackupsLocked()
	}
	return n, err
}

func (w *sessionLogWriter) rotateLocked() error {
	if w.current != nil {
		_ = w.current.Close()
		w.current = nil
	}
	dir := w.sessionDir()
	base := strconv.Itoa(w.sessionID) + ".log"
	// Сдвигаем старые копии: .1 -> .2, .2 -> .3 и т.д.
	entries, _ := os.ReadDir(dir)
	maxBackup := 0
	for _, entry := range entries {
		name := entry.Name()
		if strings.HasPrefix(name, base+".") {
			if n, err := strconv.Atoi(strings.TrimPrefix(name, base+".")); err == nil && n > maxBackup {
				maxBackup = n
			}
		}
	}
	for i := maxBackup; i >= 1; i-- {
		_ = os.Rename(filepath.Join(dir, fmt.Sprintf("%s.%d", base, i)), filepath.Join(dir, fmt.Sprintf("%s.%d", base, i+1)))
	}
	_ = os.Rename(filepath.Join(dir, base), filepath.Join(dir, base+".1"))
	file, err := os.OpenFile(filepath.Join(dir, base), os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o644)
	if err != nil {
		return err
	}
	w.current = file
	w.currentSize = 0
	return nil
}

func (w *sessionLogWriter) trimOldBackupsLocked() error {
	dir := w.sessionDir()
	base := strconv.Itoa(w.sessionID) + ".log"
	for w.totalBytes > w.maxTotal {
		entries, err := os.ReadDir(dir)
		if err != nil {
			return err
		}
		oldest := 0
		oldestPath := ""
		for _, entry := range entries {
			name := entry.Name()
			if strings.HasPrefix(name, base+".") {
				if n, err := strconv.Atoi(strings.TrimPrefix(name, base+".")); err == nil && n > oldest {
					oldest = n
					oldestPath = filepath.Join(dir, name)
				}
			}
		}
		if oldestPath == "" {
			return nil
		}
		info, err := os.Stat(oldestPath)
		if err == nil {
			w.totalBytes -= info.Size()
			if w.totalBytes < 0 {
				w.totalBytes = 0
			}
		}
		if err := os.Remove(oldestPath); err != nil {
			return err
		}
	}
	return nil
}

func (w *sessionLogWriter) Reset() error {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.closed {
		return nil
	}
	if w.current != nil {
		_ = w.current.Close()
		w.current = nil
	}
	dir := w.sessionDir()
	base := strconv.Itoa(w.sessionID) + ".log"
	entries, _ := os.ReadDir(dir)
	for _, entry := range entries {
		name := entry.Name()
		if strings.HasPrefix(name, base+".") {
			_ = os.Remove(filepath.Join(dir, name))
		}
	}
	file, err := os.OpenFile(filepath.Join(dir, base), os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o644)
	if err != nil {
		return err
	}
	w.current = file
	w.currentSize = 0
	w.totalBytes = 0
	return nil
}

func (w *sessionLogWriter) Close() error {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.closed {
		return nil
	}
	w.closed = true
	if w.current != nil {
		err := w.current.Close()
		w.current = nil
		return err
	}
	return nil
}

// readLogsTail читает последние maxLines строк из набора сегментов журнала
// (в хронологическом порядке), не загружая в память весь большой журнал.
func readLogsTail(files []string, maxLines int) ([]byte, error) {
	if maxLines <= 0 || len(files) == 0 {
		return nil, nil
	}
	var buf []byte
	lines := 0
	scanned := 0
	truncatedFront := false
	for i := len(files) - 1; i >= 0 && lines < maxLines; i-- {
		file, err := os.Open(files[i])
		if err != nil {
			if os.IsNotExist(err) {
				continue
			}
			return nil, err
		}
		info, err := file.Stat()
		if err != nil {
			file.Close()
			return nil, err
		}
		size := info.Size()
		pos := size
		for pos > 0 && lines < maxLines && scanned < maxLogTailScanBytes {
			start := pos - logTailChunk
			if start < 0 {
				start = 0
			}
			chunk := make([]byte, pos-start)
			if _, err := file.ReadAt(chunk, start); err != nil && err != io.EOF {
				file.Close()
				return nil, err
			}
			buf = append(chunk, buf...)
			lines += bytes.Count(chunk, []byte{'\n'})
			scanned += len(chunk)
			pos = start
		}
		file.Close()
		if pos > 0 || scanned >= maxLogTailScanBytes {
			truncatedFront = true
		}
	}
	if truncatedFront {
		if i := bytes.IndexByte(buf, '\n'); i >= 0 {
			buf = buf[i+1:]
		} else {
			buf = nil
		}
	}
	return tailLines(buf, maxLines), nil
}

func streamFileRange(w io.Writer, path string, offset, until int64) (int64, error) {
	file, err := os.Open(path)
	if err != nil {
		if os.IsNotExist(err) {
			return 0, nil
		}
		return 0, err
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		return 0, err
	}
	size := info.Size()
	if until >= 0 && until < size {
		size = until
	}
	if offset >= size {
		return 0, nil
	}
	if offset < 0 {
		offset = 0
	}
	if offset > 0 {
		if _, err := file.Seek(offset, io.SeekStart); err != nil {
			return 0, err
		}
	}
	return io.Copy(w, io.LimitReader(file, size-offset))
}

// writeLogsRange пишет байты [offset, until) из конкатенации файлов сеанса.
func writeLogsRange(w io.Writer, files []string, offset, until int64) (int64, error) {
	var pos int64
	var written int64
	for _, path := range files {
		info, err := os.Stat(path)
		if err != nil {
			if os.IsNotExist(err) {
				continue
			}
			return written, err
		}
		size := info.Size()
		fileStart := pos
		fileEnd := pos + size
		pos = fileEnd
		if until >= 0 && offset >= fileEnd {
			continue
		}
		startAt := int64(0)
		if offset > fileStart {
			startAt = offset - fileStart
		}
		endAt := size
		if until >= 0 && until < fileEnd {
			endAt = until - fileStart
			if endAt < 0 {
				endAt = 0
			}
		}
		n, err := streamFileRange(w, path, startAt, endAt)
		written += n
		if err != nil {
			return written, err
		}
		if until >= 0 && pos >= until {
			break
		}
	}
	return written, nil
}

func logsTotalSize(files []string) int64 {
	return filesSize(files)
}
