package main

import (
	"bufio"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"time"
)

func TestEventStoreRecordPersistReload(t *testing.T) {
	root := t.TempDir()
	store := newEventStore(root)
	store.record("container", "create", "abc123", map[string]string{"name": "demo", "image": "nginx"}, "создан")
	store.record("container", "start", "abc123", map[string]string{"name": "demo"}, "запущен")
	store.record("container", "die", "abc123", map[string]string{"name": "demo", "exitCode": "0"}, "завершён")

	events := store.recent(10)
	if len(events) != 3 {
		t.Fatalf("ожидалось 3 события, получено %d", len(events))
	}
	actions := []string{events[0].Action, events[1].Action, events[2].Action}
	if strings.Join(actions, ",") != "create,start,die" {
		t.Fatalf("неверный порядок событий: %v", actions)
	}
	if events[0].Scope != "local" || events[0].Type != "container" || events[0].Actor.Attributes["name"] != "demo" {
		t.Fatalf("неверное событие: %+v", events[0])
	}
	if events[0].TimeNano >= events[1].TimeNano || events[1].TimeNano >= events[2].TimeNano {
		t.Fatalf("время событий должно строго расти: %d %d %d", events[0].TimeNano, events[1].TimeNano, events[2].TimeNano)
	}

	reloaded := newEventStore(root)
	again := reloaded.recent(10)
	if len(again) != 3 || again[2].Action != "die" {
		t.Fatalf("события не восстановились с диска: %+v", again)
	}

	for i := 0; i < eventRingMax+20; i++ {
		reloaded.record("container", "tick", "abc123", map[string]string{"name": "demo"}, "")
	}
	if got := len(reloaded.recent(eventRingMax + 100)); got != eventRingMax {
		t.Fatalf("кольцо должно ограничиваться %d событиями, получено %d", eventRingMax, got)
	}
	if got := len(reloaded.recent(5)); got != 5 {
		t.Fatalf("limit=5 дал %d событий", got)
	}
}

func TestEventFiltersAndTimeParsing(t *testing.T) {
	filter, err := parseEventFilters(`{"type":{"container":true},"event":{"start":true},"container":{"abc":{"x":1}}}`)
	if err != nil {
		t.Fatalf("parseEventFilters: %v", err)
	}
	// Неверный формат container-фильтра должен обрабатываться как множество.
	filter, err = parseEventFilters(`{"type":["container"],"event":["start"],"container":["abc123"]}`)
	if err != nil {
		t.Fatalf("parseEventFilters: %v", err)
	}
	ev := SteadEvent{Type: "container", Action: "start", Actor: EventActor{ID: "abc123", Attributes: map[string]string{"name": "demo"}}}
	if !filter.matches(ev) {
		t.Fatalf("событие должно подходить под фильтр")
	}
	if filter.matches(SteadEvent{Type: "container", Action: "die", Actor: ev.Actor}) {
		t.Fatalf("die не должен проходить фильтр event=start")
	}
	if filter.matches(SteadEvent{Type: "image", Action: "start", Actor: ev.Actor}) {
		t.Fatalf("image не должен проходить фильтр type=container")
	}
	if _, err := parseEventFilters("{bad"); err == nil {
		t.Fatalf("битый filters должен давать ошибку")
	}

	ts, err := parseEventTime("1700000000.5")
	if err != nil || ts.Unix() != 1700000000 || ts.Nanosecond() != 500000000 {
		t.Fatalf("parseEventTime unix: %v %v", ts, err)
	}
	now := time.Now().UTC().Truncate(time.Second)
	ts, err = parseEventTime(now.Format(time.RFC3339))
	if err != nil || !ts.Equal(now) {
		t.Fatalf("parseEventTime RFC3339: %v %v", ts, err)
	}
	if _, err := parseEventTime("not-a-date"); err == nil {
		t.Fatalf("неверное время должно отклоняться")
	}
}

func TestHandleEventsHistoricalAndFilters(t *testing.T) {
	store := newEventStore(t.TempDir())
	store.record("container", "create", "abc123", map[string]string{"name": "demo"}, "создан")
	store.record("container", "start", "abc123", map[string]string{"name": "demo"}, "запущен")
	agent := &Agent{events: store}

	since := url.QueryEscape(time.Now().Add(-time.Hour).UTC().Format(time.RFC3339Nano))
	until := url.QueryEscape(time.Now().Add(50 * time.Millisecond).UTC().Format(time.RFC3339Nano))
	req := httptest.NewRequest(http.MethodGet, "/events?since="+since+"&until="+until, nil)
	rec := httptest.NewRecorder()
	agent.handleEvents(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("код ответа /events: %d", rec.Code)
	}
	lines := strings.Split(strings.TrimSpace(rec.Body.String()), "\n")
	if len(lines) != 2 {
		t.Fatalf("ожидалось 2 события, получено %d: %q", len(lines), rec.Body.String())
	}
	var parsed SteadEvent
	if err := json.Unmarshal([]byte(lines[0]), &parsed); err != nil || parsed.Action != "create" {
		t.Fatalf("первое событие не create: %+v %v", parsed, err)
	}

	untilPast := url.QueryEscape(time.Now().UTC().Format(time.RFC3339Nano))
	filters := url.QueryEscape(`{"event":["start"]}`)
	req = httptest.NewRequest(http.MethodGet, "/events?since="+since+"&until="+untilPast+"&filters="+filters, nil)
	rec = httptest.NewRecorder()
	agent.handleEvents(rec, req)
	lines = strings.Split(strings.TrimSpace(rec.Body.String()), "\n")
	if len(lines) != 1 || !strings.Contains(lines[0], `"Action":"start"`) {
		t.Fatalf("фильтр event=start вернул: %q", rec.Body.String())
	}

	// GET /_stead/events — последние события массивом.
	req = httptest.NewRequest(http.MethodGet, "/_stead/events?limit=1", nil)
	rec = httptest.NewRecorder()
	agent.handleSteadEvents(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("код ответа /_stead/events: %d", rec.Code)
	}
	var payload struct {
		Events []SteadEvent `json:"events"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &payload); err != nil || len(payload.Events) != 1 {
		t.Fatalf("/_stead/events: %v %+v", err, payload)
	}
	if payload.Events[0].Action != "start" {
		t.Fatalf("последнее событие должно быть start: %+v", payload.Events[0])
	}
}

func TestHandleEventsLiveSubscription(t *testing.T) {
	store := newEventStore(t.TempDir())
	agent := &Agent{events: store}
	server := httptest.NewServer(http.HandlerFunc(agent.handleEvents))
	defer server.Close()
	resp, err := http.Get(server.URL + "/events")
	if err != nil {
		t.Fatalf("GET /events: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("код ответа /events: %d", resp.StatusCode)
	}
	store.record("container", "stop", "abc123", map[string]string{"name": "demo"}, "остановлен")
	lineCh := make(chan string, 1)
	go func() {
		scanner := bufio.NewScanner(resp.Body)
		if scanner.Scan() {
			lineCh <- scanner.Text()
		}
		close(lineCh)
	}()
	select {
	case line, ok := <-lineCh:
		if !ok || !strings.Contains(line, `"Action":"stop"`) {
			t.Fatalf("живой поток не получил событие: %q", line)
		}
	case <-time.After(2 * time.Second):
		t.Fatalf("живой поток не прислал событие")
	}
}
