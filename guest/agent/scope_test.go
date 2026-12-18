package main

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func scopeTestAgent(t *testing.T) *Agent {
	t.Helper()
	a := testNetworkAgent(t)
	a.netMode = "bridge"
	for _, spec := range []*NetworkSpec{
		{ID: "net-web", Name: "web", Driver: "bridge", Subnet: "172.21.1.0/24", Gateway: "172.21.1.1", Bridge: "stg1"},
		{ID: "net-other", Name: "other", Driver: "bridge", Subnet: "172.21.2.0/24", Gateway: "172.21.2.1", Bridge: "stg2"},
	} {
		a.networks[spec.Name] = spec
		a.networkOrder = append(a.networkOrder, spec.Name)
	}
	for _, mc := range []*managedContainer{
		{ID: "c-web", Name: "webapp", ImageRef: "nginx:latest", NetMode: "web", State: "exited", IP: "172.21.1.2"},
		{ID: "c-web2", Name: "webdb", ImageRef: "postgres:16", NetMode: "web", State: "exited", IP: "172.21.1.3"},
		{ID: "c-other", Name: "other", ImageRef: "nginx:latest", NetMode: "other", State: "exited", IP: "172.21.2.2"},
		{ID: "c-plain", Name: "plain", ImageRef: "nginx:latest", NetMode: "bridge", State: "exited", IP: "172.18.0.2"},
	} {
		a.containers[mc.ID] = mc
	}
	a.networkIPs["web"] = map[string]string{"c-web": "172.21.1.2", "c-web2": "172.21.1.3"}
	a.networkIPs["other"] = map[string]string{"c-other": "172.21.2.2"}
	a.networkIPs["bridge"] = map[string]string{"c-plain": "172.18.0.2"}
	return a
}

const (
	webIP   = "172.21.1.2:40000"
	otherIP = "172.21.2.2:40000"
	plainIP = "172.18.0.2:40000"
	adminIP = "192.0.2.1:40000"
)

func scopeDo(t *testing.T, a *Agent, method, path, remote, body string) *httptest.ResponseRecorder {
	t.Helper()
	var reader io.Reader
	if body != "" {
		reader = strings.NewReader(body)
	}
	req := httptest.NewRequest(method, path, reader)
	req.RemoteAddr = remote
	rec := httptest.NewRecorder()
	a.ServeHTTP(rec, req)
	return rec
}

func errorMessage(t *testing.T, rec *httptest.ResponseRecorder) string {
	t.Helper()
	var payload map[string]string
	if err := json.Unmarshal(rec.Body.Bytes(), &payload); err != nil {
		t.Fatalf("ответ не JSON: %q", rec.Body.String())
	}
	return payload["message"]
}

func expectForbidden(t *testing.T, a *Agent, method, path, remote, body, wantSubstr string) {
	t.Helper()
	rec := scopeDo(t, a, method, path, remote, body)
	if rec.Code != http.StatusForbidden {
		t.Fatalf("%s %s с %s: код %d, ждали 403 (%s)", method, path, remote, rec.Code, rec.Body.String())
	}
	msg := errorMessage(t, rec)
	if !strings.Contains(msg, "доступ к Docker API ограничен") || !strings.Contains(msg, wantSubstr) {
		t.Fatalf("%s %s: текст отказа %q, ждали подстроку %q", method, path, msg, wantSubstr)
	}
}

func TestGroupCallerListsOnlyOwnContainers(t *testing.T) {
	a := scopeTestAgent(t)
	rec := scopeDo(t, a, http.MethodGet, "/containers/json?all=1", webIP, "")
	if rec.Code != http.StatusOK {
		t.Fatalf("код %d: %s", rec.Code, rec.Body.String())
	}
	var list []apiContainer
	if err := json.Unmarshal(rec.Body.Bytes(), &list); err != nil {
		t.Fatal(err)
	}
	names := make([]string, 0, len(list))
	for _, c := range list {
		names = append(names, c.Names[0])
	}
	if len(names) != 2 || !strings.Contains(strings.Join(names, ","), "/webapp") || !strings.Contains(strings.Join(names, ","), "/webdb") {
		t.Fatalf("список группы web = %v, ждали только свои контейнеры", names)
	}
	for _, foreign := range []string{"/other", "/plain"} {
		if strings.Contains(strings.Join(names, ","), foreign) {
			t.Fatalf("в списке группы web виден чужой контейнер %s: %v", foreign, names)
		}
	}

	adminRec := scopeDo(t, a, http.MethodGet, "/containers/json?all=1", adminIP, "")
	if adminRec.Code != http.StatusOK {
		t.Fatalf("приложение: код %d", adminRec.Code)
	}
	var all []apiContainer
	if err := json.Unmarshal(adminRec.Body.Bytes(), &all); err != nil {
		t.Fatal(err)
	}
	if len(all) != 4 {
		t.Fatalf("приложение видит %d контейнеров, ждали 4", len(all))
	}
	// loopback приложения (сам агент, quiesce) — тоже полный доступ.
	loopRec := scopeDo(t, a, http.MethodGet, "/containers/json?all=1", "127.0.0.1:40000", "")
	if loopRec.Code != http.StatusOK {
		t.Fatalf("loopback: код %d", loopRec.Code)
	}
}

func TestGroupCallerForeignContainerForbidden(t *testing.T) {
	a := scopeTestAgent(t)
	cases := []struct{ method, path string }{
		{http.MethodGet, "/containers/c-other/json"},
		{http.MethodDelete, "/containers/c-other"},
		{http.MethodPost, "/containers/c-other/start"},
		{http.MethodPost, "/containers/c-other/stop"},
		{http.MethodPost, "/containers/c-other/restart"},
		{http.MethodPost, "/containers/c-other/exec"},
		{http.MethodPost, "/containers/c-other/attach"},
		{http.MethodGet, "/containers/c-other/logs"},
		{http.MethodGet, "/containers/c-other/stats"},
		{http.MethodPost, "/containers/c-other/rename?name=x"},
		{http.MethodPost, "/containers/c-other/pause"},
		{http.MethodPost, "/containers/c-other/unpause"},
		{http.MethodPost, "/containers/c-other/wait"},
		{http.MethodGet, "/containers/c-other/top"},
		{http.MethodPost, "/containers/c-other/commit"},
		{http.MethodGet, "/containers/c-plain/json"},
		{http.MethodDelete, "/containers/c-plain"},
		{http.MethodPost, "/containers/c-plain/start"},
	}
	for _, tc := range cases {
		expectForbidden(t, a, tc.method, tc.path, webIP, "", "другой группе")
	}
	// Свой контейнер — доступен.
	rec := scopeDo(t, a, http.MethodGet, "/containers/c-web/json", webIP, "")
	if rec.Code != http.StatusOK {
		t.Fatalf("свой контейнер: код %d (%s)", rec.Code, rec.Body.String())
	}
}

func TestGroupCallerNetworksScopedToOwnGroup(t *testing.T) {
	a := scopeTestAgent(t)
	rec := scopeDo(t, a, http.MethodGet, "/networks", webIP, "")
	if rec.Code != http.StatusOK {
		t.Fatalf("список сетей: код %d", rec.Code)
	}
	var networks []map[string]any
	if err := json.Unmarshal(rec.Body.Bytes(), &networks); err != nil {
		t.Fatal(err)
	}
	if len(networks) != 1 || networks[0]["Name"] != "web" {
		t.Fatalf("группа web видит сети %v, ждали только свою", networks)
	}
	if own := scopeDo(t, a, http.MethodGet, "/networks/web", webIP, ""); own.Code != http.StatusOK {
		t.Fatalf("своя сеть: код %d", own.Code)
	}
	for _, path := range []string{"/networks/other", "/networks/bridge", "/networks/host"} {
		expectForbidden(t, a, http.MethodGet, path, webIP, "", "другой группе")
	}
	expectForbidden(t, a, http.MethodPost, "/networks/create", webIP, `{"Name":"new"}`, "только приложению")
	expectForbidden(t, a, http.MethodDelete, "/networks/web", webIP, "", "только приложению")
	expectForbidden(t, a, http.MethodPost, "/networks/other/connect", webIP, `{"Container":"c-web"}`, "другой группе")
	// Чужой контейнер нельзя подключить/отключить в своей сети.
	expectForbidden(t, a, http.MethodPost, "/networks/web/connect", webIP, `{"Container":"c-other"}`, "другой группе")
	expectForbidden(t, a, http.MethodPost, "/networks/web/disconnect", webIP, `{"Container":"c-other"}`, "другой группе")
	// Свой контейнер в своей сети: авторизация проходит (409 «уже в сети», не 403).
	ownConnect := scopeDo(t, a, http.MethodPost, "/networks/web/connect", webIP, `{"Container":"c-web"}`)
	if ownConnect.Code != http.StatusConflict {
		t.Fatalf("свой контейнер в своей сети: код %d (%s), ждали 409", ownConnect.Code, ownConnect.Body.String())
	}
	// Приложение видит все сети.
	adminRec := scopeDo(t, a, http.MethodGet, "/networks", adminIP, "")
	var adminNetworks []map[string]any
	_ = json.Unmarshal(adminRec.Body.Bytes(), &adminNetworks)
	if len(adminNetworks) < 5 {
		t.Fatalf("приложение видит %d сетей, ждали все", len(adminNetworks))
	}
}

func TestGroupCallerSharedResourcesReadOnlyAndSystemForbidden(t *testing.T) {
	a := scopeTestAgent(t)
	savedVolumes := volumesDir
	volumesDir = filepath.Join(t.TempDir(), "volumes")
	t.Cleanup(func() { volumesDir = savedVolumes })
	if err := os.MkdirAll(filepath.Join(volumesDir, "data"), 0o755); err != nil {
		t.Fatal(err)
	}

	// Чтение разрешено.
	for _, path := range []string{"/_ping", "/version", "/volumes", "/volumes/data"} {
		rec := scopeDo(t, a, http.MethodGet, path, webIP, "")
		if rec.Code == http.StatusForbidden {
			t.Fatalf("GET %s запрещён контейнеру группы: %s", path, rec.Body.String())
		}
	}
	// Чтение образов (list/inspect/get) и томов проверяем на правиле доступа:
	// обработчикам нужен containerd-клиент, поэтому проверяем авторизацию.
	for _, path := range []string{"/images/json", "/images/nginx:latest/json", "/images/nginx:latest/get", "/images/get?names=nginx:latest"} {
		req := httptest.NewRequest(http.MethodGet, path, nil)
		if !a.authorizeAPIRequest(httptest.NewRecorder(), req, callerScope{group: "web", ip: "172.21.1.2"}) {
			t.Errorf("чтение %s запрещено контейнеру группы", path)
		}
	}
	// Запись в общие ресурсы, системные маршруты и сборка — 403.
	forbidden := []struct {
		method, path, body, want string
	}{
		{http.MethodPost, "/images/create?fromImage=nginx", "", "только для чтения"},
		{http.MethodPost, "/images/load", "", "только для чтения"},
		{http.MethodDelete, "/images/nginx:latest", "", "только для чтения"},
		{http.MethodPost, "/images/prune", "", "только для чтения"},
		{http.MethodPost, "/images/nginx/tag?repo=x&tag=y", "", "только для чтения"},
		{http.MethodPost, "/build", "", "только приложению"},
		{http.MethodPost, "/volumes/create", `{"Name":"data"}`, "только для чтения"},
		{http.MethodDelete, "/volumes/data", "", "только для чтения"},
		{http.MethodPost, "/volumes/prune", "", "только для чтения"},
		{http.MethodPost, "/volumes/data/files/mkdir", `{}`, "только для чтения"},
		{http.MethodDelete, "/volumes/data/files/content", "", "только для чтения"},
		{http.MethodGet, "/events", "", "только приложению"},
		{http.MethodGet, "/info", "", "только приложению"},
		{http.MethodGet, "/system/df", "", "только приложению"},
		{http.MethodGet, "/_stead/logs", "", "только приложению"},
		{http.MethodPost, "/_stead/quiesce", "", "только приложению"},
		{http.MethodPost, "/containers/prune", "", "только приложению"},
	}
	for _, tc := range forbidden {
		expectForbidden(t, a, tc.method, tc.path, webIP, tc.body, tc.want)
	}
}

func TestNoGroupAndUnknownBridgeSourcesDenied(t *testing.T) {
	a := scopeTestAgent(t)
	expectForbidden(t, a, http.MethodGet, "/containers/json", plainIP, "", "контейнер без группы")
	expectForbidden(t, a, http.MethodGet, "/containers/json", "172.18.0.99:40000", "", "без группы")
	expectForbidden(t, a, http.MethodGet, "/containers/json", "172.21.1.99:40000", "", "неизвестный адрес")
	expectForbidden(t, a, http.MethodGet, "/version", plainIP, "", "контейнер без группы")
}

func TestCreateContainerScopedToOwnGroup(t *testing.T) {
	a := scopeTestAgent(t)
	rejectCases := []struct{ body, want string }{
		{`{"Image":"nginx","HostConfig":{"NetworkMode":"other"}}`, "другой группе"},
		{`{"Image":"nginx","HostConfig":{"NetworkMode":"host"}}`, "недоступна контейнеру группы"},
		{`{"Image":"nginx","HostConfig":{"NetworkMode":"bridge"}}`, "недоступна контейнеру группы"},
		{`{"Image":"nginx","HostConfig":{"NetworkMode":"none"}}`, "недоступна контейнеру группы"},
		{`{"Image":"nginx","NetworkingConfig":{"EndpointsConfig":{"other":{}}}}`, "другой группе"},
		{`{"Image":"nginx","HostConfig":{"Privileged":true}}`, "привилегированный"},
		{`{"Image":"nginx","HostConfig":{"Binds":["/etc:/host"]}}`, "bind-монтирование"},
		{`{"Image":"nginx","HostConfig":{"Mounts":[{"Type":"volume","Source":"missing","Target":"/data"}]}}`, "не найден"},
		{`{"Image":"nginx","HostConfig":{"PortBindings":{"80/tcp":[{"HostPort":"2375"}]}}}`, "публикация порта"},
		{`{"Image":"nginx","HostConfig":{"PortBindings":{"80/tcp":[{"HostPort":"2376"}]}}}`, "публикация порта"},
	}
	for _, tc := range rejectCases {
		expectForbidden(t, a, http.MethodPost, "/containers/create?name=x", webIP, tc.body, tc.want)
	}
	// Проверка чистой логики: своя сеть (по имени и по ID) и пустая/default допускаются.
	for _, mode := range []string{"", "default", "web", "net-web"} {
		if err := a.authorizeGroupCreate(&CreateRequest{}, &CreateHostConfig{NetworkMode: mode}, callerScope{group: "web"}); err != nil {
			t.Errorf("режим сети %q: %v", mode, err)
		}
	}
	// Existing volume разрешён (проверяем helper, без containerd).
	savedVolumes := volumesDir
	volumesDir = filepath.Join(t.TempDir(), "volumes")
	t.Cleanup(func() { volumesDir = savedVolumes })
	if err := os.MkdirAll(filepath.Join(volumesDir, "data"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := authorizeGroupMounts([]MountSpec{{Type: "volume", Name: "data", Target: "/data", ReadOnly: true}}); err != nil {
		t.Errorf("существующий том только для чтения отклонён: %v", err)
	}
	if err := authorizeGroupMounts([]MountSpec{{Type: "volume", Name: "data", Target: "/data"}}); err == nil {
		t.Error("том на запись должен отклоняться контейнеру группы")
	}
}

func TestExecScopedToGroup(t *testing.T) {
	a := scopeTestAgent(t)
	a.execs = map[string]*execSession{
		"ex-web":   {ID: "ex-web", ContainerID: "c-web"},
		"ex-other": {ID: "ex-other", ContainerID: "c-other"},
	}
	if rec := scopeDo(t, a, http.MethodGet, "/exec/ex-web/json", webIP, ""); rec.Code != http.StatusOK {
		t.Fatalf("свой exec: код %d (%s)", rec.Code, rec.Body.String())
	}
	expectForbidden(t, a, http.MethodGet, "/exec/ex-other/json", webIP, "", "другой группы")
	expectForbidden(t, a, http.MethodPost, "/exec/ex-other/start", webIP, "", "другой группы")
	if rec := scopeDo(t, a, http.MethodGet, "/exec/unknown/json", webIP, ""); rec.Code != http.StatusNotFound {
		t.Fatalf("неизвестный exec: код %d, ждали 404", rec.Code)
	}
}

func TestForeignContainerNamePrefixForbidden(t *testing.T) {
	a := scopeTestAgent(t)
	// Префикс ID чужого контейнера не превращается в 404.
	expectForbidden(t, a, http.MethodGet, "/containers/c-oth/json", webIP, "", "другой группе")
	// Несуществующий контейнер — обычный 404, без утечки чужого.
	if rec := scopeDo(t, a, http.MethodGet, "/containers/nosuch/json", webIP, ""); rec.Code != http.StatusNotFound {
		t.Fatalf("несуществующий контейнер: код %d, ждали 404", rec.Code)
	}
}
