package main

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func testVolumeAgent(t *testing.T) (*Agent, string) {
	t.Helper()
	saved := volumesDir
	root := t.TempDir()
	volumesDir = filepath.Join(root, "volumes")
	t.Cleanup(func() { volumesDir = saved })
	agent := &Agent{containers: map[string]*managedContainer{}}
	return agent, root
}

func volumeRequest(t *testing.T, agent *Agent, method, target string, body []byte) *httptest.ResponseRecorder {
	t.Helper()
	req := httptest.NewRequest(method, target, bytes.NewReader(body))
	rec := httptest.NewRecorder()
	agent.ServeHTTP(rec, req)
	return rec
}

func TestVolumeCRUDAndRefCount(t *testing.T) {
	agent, _ := testVolumeAgent(t)
	rec := volumeRequest(t, agent, http.MethodPost, "/volumes/create", []byte(`{"Name":"html","Labels":{"app":"web"}}`))
	if rec.Code != http.StatusCreated {
		t.Fatalf("create: %d %s", rec.Code, rec.Body.String())
	}
	var info volumeInfo
	if err := json.Unmarshal(rec.Body.Bytes(), &info); err != nil {
		t.Fatal(err)
	}
	if info.Name != "html" || info.Driver != "local" || info.Labels["app"] != "web" {
		t.Fatalf("неожиданный volume info: %+v", info)
	}
	rec = volumeRequest(t, agent, http.MethodGet, "/volumes", nil)
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), `"html"`) {
		t.Fatalf("list: %d %s", rec.Code, rec.Body.String())
	}

	// Контейнер ссылается на том — удаление без force должно дать 409.
	agent.mu.Lock()
	agent.containers["aaaa1111"] = &managedContainer{
		ID: "aaaa1111", Name: "web", Mounts: []MountSpec{{Type: "volume", Name: "html", Target: "/data"}},
	}
	agent.mu.Unlock()
	rec = volumeRequest(t, agent, http.MethodDelete, "/volumes/html", nil)
	if rec.Code != http.StatusConflict {
		t.Fatalf("удаление занятого тома: %d %s", rec.Code, rec.Body.String())
	}
	rec = volumeRequest(t, agent, http.MethodDelete, "/volumes/html?force=1", nil)
	if rec.Code != http.StatusNoContent {
		t.Fatalf("удаление с force: %d %s", rec.Code, rec.Body.String())
	}
	if _, err := os.Stat(filepath.Join(volumesDir, "html")); !os.IsNotExist(err) {
		t.Fatalf("каталог тома не удалён: %v", err)
	}
	rec = volumeRequest(t, agent, http.MethodGet, "/volumes/html", nil)
	if rec.Code != http.StatusNotFound {
		t.Fatalf("удалённый том должен быть 404, получили %d", rec.Code)
	}
}

func TestVolumeFileOperations(t *testing.T) {
	agent, _ := testVolumeAgent(t)
	volumeRequest(t, agent, http.MethodPost, "/volumes/create", []byte(`{"Name":"site"}`))
	rec := volumeRequest(t, agent, http.MethodPut, "/volumes/site/files/content?path=/index.html", []byte("<h1>hi</h1>"))
	if rec.Code != http.StatusOK {
		t.Fatalf("write: %d %s", rec.Code, rec.Body.String())
	}
	rec = volumeRequest(t, agent, http.MethodGet, "/volumes/site/files/content?path=/index.html", nil)
	if rec.Code != http.StatusOK || rec.Body.String() != "<h1>hi</h1>" {
		t.Fatalf("read: %d %q", rec.Code, rec.Body.String())
	}
	rec = volumeRequest(t, agent, http.MethodHead, "/volumes/site/files/content?path=/index.html", nil)
	if rec.Code != http.StatusOK || rec.Header().Get("X-Stead-Size") != "11" {
		t.Fatalf("head: %d %s", rec.Code, rec.Header().Get("X-Stead-Size"))
	}
	// Вложенные каталоги создаются при записи, список показывает файл.
	rec = volumeRequest(t, agent, http.MethodGet, "/volumes/site/files?path=/", nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("list: %d %s", rec.Code, rec.Body.String())
	}
	var listing struct {
		Entries []volumeFileEntry `json:"entries"`
		Size    int64             `json:"size"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &listing); err != nil {
		t.Fatal(err)
	}
	if len(listing.Entries) != 1 || listing.Entries[0].Name != "index.html" || listing.Size != 11 {
		t.Fatalf("список: %+v", listing)
	}
	// mkdir, копия и перемещение.
	rec = volumeRequest(t, agent, http.MethodPost, "/volumes/site/files/mkdir?path=/assets", nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("mkdir: %d %s", rec.Code, rec.Body.String())
	}
	rec = volumeRequest(t, agent, http.MethodPost, "/volumes/site/files/rename?from=/index.html&to=/assets/copy.html&move=0", nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("copy: %d %s", rec.Code, rec.Body.String())
	}
	rec = volumeRequest(t, agent, http.MethodPost, "/volumes/site/files/rename?from=/assets/copy.html&to=/assets/moved.html", nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("rename: %d %s", rec.Code, rec.Body.String())
	}
	if _, err := os.Stat(filepath.Join(volumesDir, "site", "assets", "moved.html")); err != nil {
		t.Fatalf("перемещённый файл не найден: %v", err)
	}
	// Непустой каталог удаляется только с recursive=1.
	rec = volumeRequest(t, agent, http.MethodDelete, "/volumes/site/files?path=/assets", nil)
	if rec.Code != http.StatusConflict {
		t.Fatalf("удаление непустого каталога без recursive: %d", rec.Code)
	}
	rec = volumeRequest(t, agent, http.MethodDelete, "/volumes/site/files?path=/assets&recursive=1", nil)
	if rec.Code != http.StatusNoContent {
		t.Fatalf("удаление каталога с recursive: %d %s", rec.Code, rec.Body.String())
	}
}

func TestVolumePathSafety(t *testing.T) {
	agent, _ := testVolumeAgent(t)
	volumeRequest(t, agent, http.MethodPost, "/volumes/create", []byte(`{"Name":"safe"}`))
	root := filepath.Join(volumesDir, "safe")
	if err := os.WriteFile(filepath.Join(root, "ok.txt"), []byte("ok"), 0o644); err != nil {
		t.Fatal(err)
	}
	outside := filepath.Join(t.TempDir(), "secret.txt")
	if err := os.WriteFile(outside, []byte("secret"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outside, filepath.Join(root, "link.txt")); err != nil {
		t.Fatal(err)
	}
	for _, raw := range []string{
		"/volumes/safe/files/content?path=" + url.QueryEscape("../../etc/passwd"),
		"/volumes/safe/files/content?path=" + url.QueryEscape("/../secret"),
		"/volumes/safe/files/content?path=/link.txt",
		"/volumes/safe/files/content?path=/../",
	} {
		rec := volumeRequest(t, agent, http.MethodGet, raw, nil)
		if rec.Code != http.StatusBadRequest {
			t.Fatalf("%s: ожидали 400, получили %d", raw, rec.Code)
		}
	}
	rec := volumeRequest(t, agent, http.MethodPut, "/volumes/safe/files/content?path="+url.QueryEscape("/link.txt"), []byte("boom"))
	if rec.Code != http.StatusBadRequest {
		t.Fatalf("запись через симлинк должна быть 400, получили %d", rec.Code)
	}
	rec = volumeRequest(t, agent, http.MethodDelete, "/volumes/safe/files?path=/", nil)
	if rec.Code != http.StatusBadRequest {
		t.Fatalf("удаление корня тома должно быть 400, получили %d", rec.Code)
	}
}

func TestVolumeFileLimit(t *testing.T) {
	agent, _ := testVolumeAgent(t)
	volumeRequest(t, agent, http.MethodPost, "/volumes/create", []byte(`{"Name":"big"}`))
	big := bytes.Repeat([]byte("x"), int(maxVolumeFileBytes)+1)
	rec := volumeRequest(t, agent, http.MethodPut, "/volumes/big/files/content?path=/big.bin", big)
	if rec.Code != http.StatusRequestEntityTooLarge {
		t.Fatalf("ожидали 413, получили %d", rec.Code)
	}
}
