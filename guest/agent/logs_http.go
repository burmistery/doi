package main

import (
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

func parseBoolQuery(raw string) bool {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "1", "true", "yes", "on":
		return true
	default:
		return false
	}
}

func (a *Agent) containerRunning(id string) bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	mc, ok := a.containers[id]
	if !ok {
		return false
	}
	return mc.State == "running" || mc.State == "restarting"
}

func (a *Agent) handleContainerLogs(w http.ResponseWriter, r *http.Request, id string) {
	if r.Method == http.MethodDelete {
		a.handleContainerLogsDelete(w, r, id)
		return
	}
	if r.Method != http.MethodGet {
		dockerError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	mc, err := a.resolveContainer(id)
	if err != nil {
		dockerError(w, dockerStatusForError(err), err.Error())
		return
	}
	query := r.URL.Query()

	tail := defaultLogTailLines
	tailAll := false
	if raw, ok := query["tail"]; ok && len(raw) > 0 {
		trimmed := strings.ToLower(strings.TrimSpace(raw[0]))
		if trimmed == "all" {
			tailAll = true
			tail = -1
		} else if trimmed == "" {
			tail = defaultLogTailLines
		} else {
			parsed, perr := strconv.Atoi(trimmed)
			if perr != nil || parsed < 0 {
				dockerError(w, http.StatusBadRequest, "tail должен быть числом >= 0 или all")
				return
			}
			tail = parsed
		}
	}
	offset := int64(-1)
	if raw := strings.TrimSpace(query.Get("offset")); raw != "" {
		parsed, perr := strconv.ParseInt(raw, 10, 64)
		if perr != nil || parsed < 0 {
			dockerError(w, http.StatusBadRequest, "offset должен быть числом >= 0")
			return
		}
		offset = parsed
	}
	follow := parseBoolQuery(query.Get("follow"))

	running := mc.State == "running" || mc.State == "restarting"
	sessionParam := strings.ToLower(strings.TrimSpace(query.Get("session")))
	latestID, hasLatest := latestSessionID(stateDir, mc.ID)
	legacyPath := legacyLogPath(stateDir, mc.ID)
	legacyExists := false
	if info, err := os.Stat(legacyPath); err == nil && info.Size() >= 0 {
		legacyExists = true
	}

	var files []string
	sessionID := 0
	requestedLatest := false
	selectedLegacy := false
	switch {
	case sessionParam == "" || sessionParam == "latest":
		requestedLatest = true
		if hasLatest {
			sessionID = latestID
			files = sessionLogFilesForContainer(stateDir, mc.ID, latestID)
		} else if legacyExists {
			selectedLegacy = true
			files = []string{legacyPath}
		}
	case sessionParam == "all":
		if follow {
			dockerError(w, http.StatusBadRequest, "follow поддерживается только для одного сеанса")
			return
		}
		if sessions, err := listLogSessions(stateDir, mc.ID, running); err == nil {
			// listLogSessions отдаёт новые первыми — для чтения нужен
			// хронологический порядок.
			for i := len(sessions) - 1; i >= 0; i-- {
				files = append(files, sessionLogFilesForContainer(stateDir, mc.ID, sessions[i].ID)...)
			}
		}
		if legacyExists {
			files = append([]string{legacyPath}, files...)
		}
		sessionID = -1
	default:
		parsed, perr := strconv.Atoi(sessionParam)
		if perr != nil || parsed < 0 {
			dockerError(w, http.StatusBadRequest, "session должен быть номером сеанса, latest или all")
			return
		}
		if parsed == 0 {
			selectedLegacy = true
			sessionID = 0
			if legacyExists {
				files = []string{legacyPath}
			}
		} else {
			sessionID = parsed
			if _, err := os.Stat(sessionJSONPath(sessionsDir(stateDir, mc.ID), parsed)); err != nil {
				files = sessionLogFilesForContainer(stateDir, mc.ID, parsed)
				if len(files) == 0 {
					dockerError(w, http.StatusNotFound, "сеанс журнала не найден")
					return
				}
			} else {
				files = sessionLogFilesForContainer(stateDir, mc.ID, parsed)
			}
			requestedLatest = parsed == latestID
		}
	}

	w.Header().Set("Content-Type", "application/vnd.docker.raw-stream")
	w.Header().Set("Cache-Control", "no-cache")
	w.WriteHeader(http.StatusOK)
	flusher, _ := w.(http.Flusher)
	flush := func() {
		if flusher != nil {
			flusher.Flush()
		}
	}

	total := logsTotalSize(files)
	if offset >= 0 {
		start := offset
		if start > total {
			start = total
		}
		_, _ = writeLogsRange(w, files, start, total)
		flush()
	} else if tailAll {
		_, _ = writeLogsRange(w, files, 0, total)
		flush()
	} else if tail > 0 {
		data, _ := readLogsTail(files, tail)
		_, _ = w.Write(data)
		flush()
	}
	if !follow {
		return
	}
	if !running {
		return
	}
	if !selectedLegacy && !requestedLatest {
		// Завершённый старый сеанс не растёт — отдали его и выходим.
		return
	}

	lastOffset := total
	for {
		select {
		case <-r.Context().Done():
			return
		default:
		}
		currentSession := 0
		state := ""
		a.mu.Lock()
		if current, ok := a.containers[mc.ID]; ok {
			currentSession = current.SessionID
			state = current.State
		}
		a.mu.Unlock()

		if requestedLatest && currentSession > 0 && currentSession != sessionID {
			// Контейнер перезапустился в новом сеансе: дописываем остаток
			// старого и переключаемся на новый, чтобы follow не терял строки.
			oldFiles := sessionLogFilesForContainer(stateDir, mc.ID, sessionID)
			oldTotal := logsTotalSize(oldFiles)
			if oldTotal > lastOffset {
				_, _ = writeLogsRange(w, oldFiles, lastOffset, oldTotal)
				flush()
			}
			sessionID = currentSession
			files = sessionLogFilesForContainer(stateDir, mc.ID, sessionID)
			lastOffset = 0
		}

		if selectedLegacy {
			files = []string{legacyPath}
		} else if sessionID > 0 {
			files = sessionLogFilesForContainer(stateDir, mc.ID, sessionID)
		}
		total = logsTotalSize(files)
		if total < lastOffset {
			// Ротация/очистка удалили старые сегменты — начинаем с начала
			// доступного журнала, чтобы клиент не пропустил строки.
			lastOffset = 0
		}
		if total > lastOffset {
			_, _ = writeLogsRange(w, files, lastOffset, total)
			flush()
			lastOffset = total
		}
		if state != "running" && state != "restarting" {
			// Финальный догон после завершения задачи.
			files = sessionLogFilesForContainer(stateDir, mc.ID, sessionID)
			total = logsTotalSize(files)
			if total > lastOffset {
				_, _ = writeLogsRange(w, files, lastOffset, total)
				flush()
			}
			return
		}
		select {
		case <-r.Context().Done():
			return
		case <-time.After(200 * time.Millisecond):
		}
	}
}

func (a *Agent) handleContainerLogsDelete(w http.ResponseWriter, r *http.Request, id string) {
	mc, err := a.resolveContainer(id)
	if err != nil {
		dockerError(w, dockerStatusForError(err), err.Error())
		return
	}
	var sessionID *int
	if raw := strings.TrimSpace(r.URL.Query().Get("session")); raw != "" {
		parsed, perr := strconv.Atoi(raw)
		if perr != nil || parsed < 0 {
			dockerError(w, http.StatusBadRequest, "session должен быть числом >= 0")
			return
		}
		sessionID = &parsed
	}
	a.mu.Lock()
	writer := mc.Log
	a.mu.Unlock()
	freed, err := clearContainerLogsOnDisk(stateDir, mc.ID, sessionID, writer)
	if errors.Is(err, errLogSessionNotFound) {
		dockerError(w, http.StatusNotFound, "сеанс журнала не найден")
		return
	}
	if err != nil {
		dockerError(w, http.StatusInternalServerError, "очистка журнала: "+err.Error())
		return
	}
	attrs := map[string]string{"name": mc.Name, "image": mc.ImageRef, "freedBytes": strconv.FormatInt(freed, 10)}
	if sessionID != nil {
		attrs["session"] = strconv.Itoa(*sessionID)
	}
	a.recordEvent("container", "logs-clear", mc.ID, attrs, "журнал контейнера очищен")
	w.WriteHeader(http.StatusNoContent)
}

func (a *Agent) handleContainerLogSessions(w http.ResponseWriter, r *http.Request, id string) {
	if r.Method != http.MethodGet {
		dockerError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	mc, err := a.resolveContainer(id)
	if err != nil {
		dockerError(w, dockerStatusForError(err), err.Error())
		return
	}
	running := mc.State == "running" || mc.State == "restarting"
	sessions, err := listLogSessions(stateDir, mc.ID, running)
	if err != nil {
		dockerError(w, http.StatusInternalServerError, "список сеансов: "+err.Error())
		return
	}
	var total int64
	for _, session := range sessions {
		total += session.LogBytes
	}
	legacy := false
	if info, err := os.Stat(legacyLogPath(stateDir, mc.ID)); err == nil {
		legacy = true
		total += info.Size()
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"containerId": mc.ID,
		"name":        mc.Name,
		"running":     running,
		"totalBytes":  total,
		"legacy":      legacy,
		"sessions":    sessions,
	})
}

// clearAllLogs очищает журналы всех контейнеров. Активные сеансы работающих
// контейнеров обнуляются, но не удаляются из списка сеансов.
func (a *Agent) clearAllLogs() (int64, error) {
	a.logsMu.Lock()
	defer a.logsMu.Unlock()
	type entry struct {
		id     string
		writer *sessionLogWriter
	}
	a.mu.Lock()
	entries := make([]entry, 0, len(a.containers))
	for id, mc := range a.containers {
		entries = append(entries, entry{id: id, writer: mc.Log})
	}
	a.mu.Unlock()
	seen := map[string]bool{}
	var freed int64
	for _, item := range entries {
		seen[item.id] = true
		n, err := clearContainerLogsOnDisk(stateDir, item.id, nil, item.writer)
		if err != nil {
			return freed, err
		}
		freed += n
	}
	containersRoot := filepath.Join(stateDir, "containers")
	if dirs, err := os.ReadDir(containersRoot); err == nil {
		for _, dir := range dirs {
			if !dir.IsDir() || seen[dir.Name()] {
				continue
			}
			n, err := clearContainerLogsOnDisk(stateDir, dir.Name(), nil, nil)
			if err != nil {
				return freed, err
			}
			freed += n
		}
	}
	return freed, nil
}

func (a *Agent) pruneLogsNow() logPruneReport {
	a.logsMu.Lock()
	defer a.logsMu.Unlock()
	settings := loadLogSettingsFile(stateDir)
	report, err := pruneLogs(stateDir, settings, time.Now())
	if err != nil {
		// Отчёт всё равно возвращаем: UI не должен падать из-за ошибки очистки.
		report = logsReport(stateDir, settings)
		report.RetentionDays = settings.RetentionDays
		report.MaxTotalBytes = settings.MaxTotalBytes
	}
	return report
}

func (a *Agent) runLogMaintenance() {
	a.pruneLogsNow()
	ticker := time.NewTicker(10 * time.Minute)
	defer ticker.Stop()
	for range ticker.C {
		a.pruneLogsNow()
	}
}

func (a *Agent) handleSteadLogs(w http.ResponseWriter, r *http.Request) {
	switch r.Method {
	case http.MethodGet:
		settings := loadLogSettingsFile(stateDir)
		report := logsReport(stateDir, settings)
		writeJSON(w, http.StatusOK, map[string]any{
			"totalBytes":     report.TotalBytes,
			"sessionCount":   report.SessionCount,
			"containerCount": report.ContainerCount,
			"retentionDays":  report.RetentionDays,
			"maxTotalBytes":  report.MaxTotalBytes,
			"defaults":       defaultLogSettings(),
		})
	case http.MethodPost, http.MethodPut:
		var payload struct {
			RetentionDays int   `json:"retentionDays"`
			MaxTotalBytes int64 `json:"maxTotalBytes"`
			MaxTotalMB    int64 `json:"maxTotalMB"`
		}
		if r.Body != nil {
			if err := json.NewDecoder(io.LimitReader(r.Body, 1<<20)).Decode(&payload); err != nil && err != io.EOF {
				dockerError(w, http.StatusBadRequest, "неверный JSON: "+err.Error())
				return
			}
		}
		settings := LogSettings{RetentionDays: payload.RetentionDays, MaxTotalBytes: payload.MaxTotalBytes}
		if payload.MaxTotalBytes == 0 && payload.MaxTotalMB > 0 {
			settings.MaxTotalBytes = payload.MaxTotalMB << 20
		}
		if err := validateLogSettings(settings); err != nil {
			dockerError(w, http.StatusBadRequest, err.Error())
			return
		}
		if err := saveLogSettingsFile(stateDir, settings); err != nil {
			dockerError(w, http.StatusInternalServerError, "настройки журналов: "+err.Error())
			return
		}
		a.logsMu.Lock()
		report, err := pruneLogs(stateDir, settings, time.Now())
		a.logsMu.Unlock()
		if err != nil {
			dockerError(w, http.StatusInternalServerError, "очистка журналов: "+err.Error())
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{
			"totalBytes":      report.TotalBytes,
			"sessionCount":    report.SessionCount,
			"containerCount":  report.ContainerCount,
			"retentionDays":   report.RetentionDays,
			"maxTotalBytes":   report.MaxTotalBytes,
			"deletedSessions": report.DeletedSessions,
			"freedBytes":      report.FreedBytes,
		})
	case http.MethodDelete:
		freed, err := a.clearAllLogs()
		if err != nil {
			dockerError(w, http.StatusInternalServerError, "очистка журналов: "+err.Error())
			return
		}
		settings := loadLogSettingsFile(stateDir)
		report := logsReport(stateDir, settings)
		writeJSON(w, http.StatusOK, map[string]any{
			"freedBytes":     freed,
			"totalBytes":     report.TotalBytes,
			"sessionCount":   report.SessionCount,
			"containerCount": report.ContainerCount,
			"retentionDays":  report.RetentionDays,
			"maxTotalBytes":  report.MaxTotalBytes,
		})
	default:
		dockerError(w, http.StatusMethodNotAllowed, "method not allowed")
	}
}

func (a *Agent) handleSteadLogsPrune(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		dockerError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	report := a.pruneLogsNow()
	writeJSON(w, http.StatusOK, map[string]any{
		"deletedSessions": report.DeletedSessions,
		"freedBytes":      report.FreedBytes,
		"totalBytes":      report.TotalBytes,
		"sessionCount":    report.SessionCount,
		"containerCount":  report.ContainerCount,
		"retentionDays":   report.RetentionDays,
		"maxTotalBytes":   report.MaxTotalBytes,
	})
}
