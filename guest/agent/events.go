package main

import (
	"encoding/json"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	eventRingMax    = 500
	eventFileMax    = 512 << 10
	eventFileKeep   = 400
	eventsFileName  = "events.jsonl"
	eventSubBufSize = 256
)

// EventActor — субъект события в формате Docker `/events`.
type EventActor struct {
	ID         string            `json:"ID"`
	Attributes map[string]string `json:"Attributes,omitempty"`
}

// SteadEvent — событие движка. Поля Type/Action/Actor/scope/time/timeNano
// совместимы с Docker API `/events`, `message` — пояснение для журнала.
type SteadEvent struct {
	Type     string     `json:"Type"`
	Action   string     `json:"Action"`
	Actor    EventActor `json:"Actor"`
	Scope    string     `json:"scope"`
	Time     int64      `json:"time"`
	TimeNano int64      `json:"timeNano"`
	Message  string     `json:"message,omitempty"`
}

type eventStore struct {
	mu         sync.Mutex
	root       string
	events     []SteadEvent
	subs       map[int]chan SteadEvent
	nextSub    int
	lastNano   int64
	fileSize   int64
	writeError bool
}

func newEventStore(root string) *eventStore {
	s := &eventStore{
		root:   root,
		events: []SteadEvent{},
		subs:   make(map[int]chan SteadEvent),
	}
	s.load()
	return s
}

func (s *eventStore) filePath() string {
	return filepath.Join(s.root, eventsFileName)
}

func (s *eventStore) load() {
	data, err := os.ReadFile(s.filePath())
	if err != nil {
		return
	}
	s.fileSize = int64(len(data))
	for _, line := range strings.Split(string(data), "\n") {
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		var ev SteadEvent
		if json.Unmarshal([]byte(line), &ev) != nil || ev.Action == "" {
			continue
		}
		s.events = append(s.events, ev)
		if ev.TimeNano > s.lastNano {
			s.lastNano = ev.TimeNano
		}
	}
	if len(s.events) > eventRingMax {
		s.events = s.events[len(s.events)-eventRingMax:]
	}
}

func (s *eventStore) persistLocked(ev SteadEvent) {
	line, err := json.Marshal(ev)
	if err != nil {
		return
	}
	path := s.filePath()
	if err := os.MkdirAll(s.root, 0o755); err != nil {
		return
	}
	file, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
	if err != nil {
		s.writeError = true
		return
	}
	n, _ := file.Write(append(line, '\n'))
	_ = file.Close()
	s.fileSize += int64(n)
	if s.fileSize > eventFileMax {
		keep := s.events
		if len(keep) > eventFileKeep {
			keep = keep[len(keep)-eventFileKeep:]
		}
		var b strings.Builder
		for _, item := range keep {
			raw, err := json.Marshal(item)
			if err != nil {
				continue
			}
			b.Write(raw)
			b.WriteByte('\n')
		}
		tmp := path + ".tmp"
		if os.WriteFile(tmp, []byte(b.String()), 0o644) == nil && os.Rename(tmp, path) == nil {
			s.fileSize = int64(b.Len())
		}
	}
}

// record добавляет событие в кольцевой журнал, сохраняет на диск и будит
// подписчиков `/events`. Пустой action игнорируется.
func (s *eventStore) record(eventType, action, id string, attrs map[string]string, message string) {
	if s == nil || action == "" {
		return
	}
	now := time.Now()
	nano := now.UnixNano()
	s.mu.Lock()
	if nano <= s.lastNano {
		nano = s.lastNano + 1
	}
	s.lastNano = nano
	ev := SteadEvent{
		Type:     eventType,
		Action:   action,
		Actor:    EventActor{ID: id, Attributes: attrs},
		Scope:    "local",
		Time:     nano / int64(time.Second),
		TimeNano: nano,
		Message:  message,
	}
	s.events = append(s.events, ev)
	if len(s.events) > eventRingMax {
		s.events = s.events[len(s.events)-eventRingMax:]
	}
	s.persistLocked(ev)
	for _, ch := range s.subs {
		select {
		case ch <- ev:
		default:
		}
	}
	s.mu.Unlock()
}

func (s *eventStore) recent(limit int) []SteadEvent {
	if s == nil {
		return []SteadEvent{}
	}
	if limit <= 0 {
		limit = 200
	}
	if limit > eventRingMax {
		limit = eventRingMax
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	start := len(s.events) - limit
	if start < 0 {
		start = 0
	}
	out := make([]SteadEvent, len(s.events)-start)
	copy(out, s.events[start:])
	return out
}

func (s *eventStore) subscribe() (int, chan SteadEvent) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.nextSub++
	id := s.nextSub
	ch := make(chan SteadEvent, eventSubBufSize)
	s.subs[id] = ch
	return id, ch
}

func (s *eventStore) unsubscribe(id int) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if ch, ok := s.subs[id]; ok {
		delete(s.subs, id)
		close(ch)
	}
}

// snapshotSince возвращает копию событий после since (включительно при
// равенстве) и до until (если until не ноль).
func (s *eventStore) snapshotSince(since, until time.Time) []SteadEvent {
	if s == nil {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	out := make([]SteadEvent, 0, len(s.events))
	for _, ev := range s.events {
		evTime := time.Unix(0, ev.TimeNano)
		if !since.IsZero() && evTime.Before(since) {
			continue
		}
		if !until.IsZero() && evTime.After(until) {
			continue
		}
		out = append(out, ev)
	}
	return out
}

type eventFilter struct {
	types      map[string]bool
	actions    map[string]bool
	containers map[string]bool
}

func parseEventFilters(raw string) (eventFilter, error) {
	var filter eventFilter
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return filter, nil
	}
	var generic map[string]any
	if err := json.Unmarshal([]byte(raw), &generic); err != nil {
		return filter, err
	}
	parseSet := func(value any) map[string]bool {
		out := map[string]bool{}
		switch typed := value.(type) {
		case map[string]any:
			for k, v := range typed {
				if flag, ok := v.(bool); !ok || flag {
					out[k] = true
				}
			}
		case []any:
			for _, item := range typed {
				if text, ok := item.(string); ok {
					out[text] = true
				}
			}
		}
		return out
	}
	if value, ok := generic["type"]; ok {
		filter.types = parseSet(value)
	}
	if value, ok := generic["event"]; ok {
		filter.actions = parseSet(value)
	}
	if value, ok := generic["container"]; ok {
		filter.containers = parseSet(value)
	}
	return filter, nil
}

func (f eventFilter) matches(ev SteadEvent) bool {
	if len(f.types) > 0 && !f.types[ev.Type] {
		return false
	}
	if len(f.actions) > 0 && !f.actions[ev.Action] {
		return false
	}
	if len(f.containers) > 0 {
		matched := false
		for want := range f.containers {
			if ev.Actor.ID == want || strings.HasPrefix(ev.Actor.ID, want) ||
				ev.Actor.Attributes["name"] == want {
				matched = true
				break
			}
		}
		if !matched {
			return false
		}
	}
	return true
}

func parseEventTime(raw string) (time.Time, error) {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return time.Time{}, nil
	}
	if seconds, err := strconv.ParseFloat(raw, 64); err == nil {
		sec := int64(seconds)
		nsec := int64((seconds - float64(sec)) * 1e9)
		return time.Unix(sec, nsec), nil
	}
	if t, err := time.Parse(time.RFC3339Nano, raw); err == nil {
		return t, nil
	}
	return time.Parse(time.RFC3339, raw)
}

func writeEventLine(w http.ResponseWriter, flusher http.Flusher, ev SteadEvent) {
	raw, err := json.Marshal(ev)
	if err != nil {
		return
	}
	_, _ = w.Write(append(raw, '\n'))
	if flusher != nil {
		flusher.Flush()
	}
}

// handleEvents — Docker API `GET /events`: поток NDJSON. Без `since` отдаёт
// только новые события; с `since` сначала прошлые из дискового журнала, затем
// поток. `until` закрывает поток в указанное время.
func (a *Agent) handleEvents(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		dockerError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	since, err := parseEventTime(r.URL.Query().Get("since"))
	if err != nil {
		dockerError(w, http.StatusBadRequest, "неверный since: "+err.Error())
		return
	}
	until, err := parseEventTime(r.URL.Query().Get("until"))
	if err != nil {
		dockerError(w, http.StatusBadRequest, "неверный until: "+err.Error())
		return
	}
	filter, err := parseEventFilters(r.URL.Query().Get("filters"))
	if err != nil {
		dockerError(w, http.StatusBadRequest, "неверный filters: "+err.Error())
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-cache")
	w.WriteHeader(http.StatusOK)
	flusher, _ := w.(http.Flusher)
	if flusher != nil {
		flusher.Flush()
	}

	subID, ch := a.events.subscribe()
	defer a.events.unsubscribe(subID)

	now := time.Now()
	var lastNano int64
	if !since.IsZero() {
		snapshotUntil := now
		if !until.IsZero() && until.Before(snapshotUntil) {
			snapshotUntil = until
		}
		for _, ev := range a.events.snapshotSince(since, snapshotUntil) {
			if ev.TimeNano > lastNano {
				lastNano = ev.TimeNano
			}
			if filter.matches(ev) {
				writeEventLine(w, flusher, ev)
			}
		}
	}
	if !until.IsZero() && !until.After(now) {
		return
	}
	var untilTimer <-chan time.Time
	if !until.IsZero() {
		timer := time.NewTimer(time.Until(until))
		defer timer.Stop()
		untilTimer = timer.C
	}
	for {
		select {
		case <-r.Context().Done():
			return
		case <-untilTimer:
			return
		case ev, ok := <-ch:
			if !ok {
				return
			}
			if ev.TimeNano <= lastNano {
				continue
			}
			if !since.IsZero() && ev.TimeNano < since.UnixNano() {
				continue
			}
			if !until.IsZero() && ev.TimeNano > until.UnixNano() {
				return
			}
			if filter.matches(ev) {
				writeEventLine(w, flusher, ev)
			}
		}
	}
}

// handleSteadEvents — `GET /_stead/events?limit=N&since=...&until=...`:
// отдаёт последние события JSON-массивом (для журнала событий в приложении).
func (a *Agent) handleSteadEvents(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		dockerError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	limit := 200
	if raw := strings.TrimSpace(r.URL.Query().Get("limit")); raw != "" {
		if parsed, err := strconv.Atoi(raw); err == nil && parsed > 0 {
			limit = parsed
		}
	}
	since, err := parseEventTime(r.URL.Query().Get("since"))
	if err != nil {
		dockerError(w, http.StatusBadRequest, "неверный since: "+err.Error())
		return
	}
	until, err := parseEventTime(r.URL.Query().Get("until"))
	if err != nil {
		dockerError(w, http.StatusBadRequest, "неверный until: "+err.Error())
		return
	}
	events := a.events.recent(limit)
	if !since.IsZero() || !until.IsZero() {
		filtered := events[:0]
		for _, ev := range events {
			ts := time.Unix(0, ev.TimeNano)
			if !since.IsZero() && ts.Before(since) {
				continue
			}
			if !until.IsZero() && ts.After(until) {
				continue
			}
			filtered = append(filtered, ev)
		}
		events = filtered
	}
	writeJSON(w, http.StatusOK, map[string]any{"events": events})
}

// recordEvent — безопасная обёртка для обработчиков агента: если журнал
// событий не инициализирован (например, в юнит-тестах), событие не пишется.
func (a *Agent) recordEvent(eventType, action, id string, attrs map[string]string, message string) {
	if a == nil || a.events == nil {
		return
	}
	a.events.record(eventType, action, id, attrs, message)
}

var _ io.Writer = (*sessionLogWriter)(nil)
