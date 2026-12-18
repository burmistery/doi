package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
)

func testNetworkAgent(t *testing.T) *Agent {
	t.Helper()
	dir := t.TempDir()
	oldState, oldNetworks := stateDir, networksStatePath
	stateDir = dir
	networksStatePath = filepath.Join(dir, "networks.json")
	t.Cleanup(func() {
		stateDir = oldState
		networksStatePath = oldNetworks
	})
	a := &Agent{
		containers: make(map[string]*managedContainer),
		networkIPs: make(map[string]map[string]string),
		usedIPs:    make(map[string]string),
	}
	a.networks = newBuiltinNetworks()
	a.networkOrder = otherUserNetworks(a.networks)
	return a
}

func TestValidNetworkName(t *testing.T) {
	for _, name := range []string{"app", "web-1", "db.primary", "A_b"} {
		if !validNetworkName(name) {
			t.Errorf("name %q should be valid", name)
		}
	}
	for _, name := range []string{"", "-bad", "has space", "slash/name", "..", strings.Repeat("a", 64)} {
		if validNetworkName(name) {
			t.Errorf("name %q should be invalid", name)
		}
	}
}

func TestCanonicalNetworkNameAndBridgePrefix(t *testing.T) {
	if got := canonicalNetworkName(""); got != "bridge" {
		t.Fatalf("empty -> %q", got)
	}
	if got := canonicalNetworkName("default"); got != "bridge" {
		t.Fatalf("default -> %q", got)
	}
	if got := canonicalNetworkName(configBridgeName); got != "bridge" {
		t.Fatalf("bridge name -> %q", got)
	}
	if got := canonicalNetworkName("backend"); got != "backend" {
		t.Fatalf("user network -> %q", got)
	}
	if got := prefixLenForSubnet("172.21.1.0/24"); got != "24" {
		t.Fatalf("prefix = %q", got)
	}
	if got := prefixLenForSubnet("10.0.0.0/16"); got != "16" {
		t.Fatalf("prefix = %q", got)
	}
}

func TestHostsFileContentWithPeers(t *testing.T) {
	content := hostsFileContentWithPeers("web", "172.21.1.2", []string{"db.local:172.21.1.3", "bad"},
		[]hostPeer{{Name: "api", IP: "172.21.1.4"}, {Name: "db", IP: "172.21.1.3"}})
	wantLines := []string{
		"127.0.0.1\tlocalhost",
		"::1\tlocalhost",
		"172.21.1.2\tweb",
		"172.21.1.4\tapi",
		"172.21.1.3\tdb",
	}
	for _, line := range wantLines {
		if !strings.Contains(content, line+"\n") {
			t.Errorf("hosts missing %q:\n%s", line, content)
		}
	}
	if !strings.Contains(content, "172.21.1.3\tdb.local") {
		t.Errorf("extraHost missing:\n%s", content)
	}
	if got := hostsFileContentWithPeers("web", "172.21.1.2", []string{"web:10.0.0.9"}, nil); strings.Contains(got, "10.0.0.9") {
		t.Errorf("extraHost must not duplicate own name:\n%s", got)
	}
}

func TestNetworkIPAMAndLookup(t *testing.T) {
	a := testNetworkAgent(t)
	spec := &NetworkSpec{
		ID: "net-1", Name: "backend", Driver: "bridge",
		Subnet: "172.21.1.0/24", Gateway: "172.21.1.1", Bridge: "stg1",
	}
	a.networks[spec.Name] = spec
	a.networkOrder = append(a.networkOrder, spec.Name)

	ip1, err := a.allocateIPForNetworkLocked(spec, "ctr1")
	if err != nil {
		t.Fatal(err)
	}
	if ip1 != "172.21.1.2" {
		t.Fatalf("first IP = %s, want 172.21.1.2 (gateway skipped)", ip1)
	}
	ip2, err := a.allocateIPForNetworkLocked(spec, "ctr2")
	if err != nil {
		t.Fatal(err)
	}
	if ip2 != "172.21.1.3" {
		t.Fatalf("second IP = %s", ip2)
	}
	// повторный запрос для того же контейнера возвращает тот же адрес
	if again, _ := a.allocateIPForNetworkLocked(spec, "ctr1"); again != ip1 {
		t.Fatalf("reallocate = %s", again)
	}
	a.netMu.Lock()
	got, err := a.resolveNetworkLocked("net-1")
	a.netMu.Unlock()
	if err != nil || got.Name != "backend" {
		t.Fatalf("resolve by ID: %v, %v", got, err)
	}
	a.netMu.Lock()
	if _, err := a.resolveNetworkLocked("missing"); err == nil {
		t.Fatal("missing network resolved")
	}
	a.netMu.Unlock()
}

func TestNetworkJSONAndList(t *testing.T) {
	a := testNetworkAgent(t)
	mc := &managedContainer{ID: "c1234567890abcdef", Name: "web", NetMode: "backend", IP: "172.21.1.2"}
	a.containers[mc.ID] = mc
	spec := &NetworkSpec{
		ID: "net-1", Name: "backend", Driver: "bridge",
		Subnet: "172.21.1.0/24", Gateway: "172.21.1.1", Bridge: "stg1",
		Created: "2026-12-18T10:00:00Z",
	}
	a.networks[spec.Name] = spec
	a.networkOrder = append(a.networkOrder, spec.Name)
	a.networkIPs[spec.Name] = map[string]string{mc.ID: mc.IP}

	a.netMu.Lock()
	body := a.networkJSONLocked(spec)
	a.netMu.Unlock()
	raw, _ := json.Marshal(body)
	var object map[string]any
	if err := json.Unmarshal(raw, &object); err != nil {
		t.Fatal(err)
	}
	if object["Name"] != "backend" || object["Driver"] != "bridge" {
		t.Fatalf("unexpected network json: %s", raw)
	}
	ipam := object["IPAM"].(map[string]any)
	cfg := ipam["Config"].([]any)[0].(map[string]any)
	if cfg["Subnet"] != "172.21.1.0/24" || cfg["Gateway"] != "172.21.1.1" {
		t.Fatalf("unexpected ipam: %v", cfg)
	}
	containers := object["Containers"].(map[string]any)
	ep := containers[mc.ID].(map[string]any)
	if ep["IPv4Address"] != "172.21.1.2/24" || ep["Name"] != "web" {
		t.Fatalf("unexpected endpoint: %v", ep)
	}

	rec := httptest.NewRecorder()
	a.handleListNetworks(rec, httptest.NewRequest(http.MethodGet, "/networks", nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("list status = %d", rec.Code)
	}
	var list []map[string]any
	if err := json.Unmarshal(rec.Body.Bytes(), &list); err != nil {
		t.Fatal(err)
	}
	names := map[string]bool{}
	for _, item := range list {
		names[item["Name"].(string)] = true
	}
	for _, want := range []string{"bridge", "host", "none", "backend"} {
		if !names[want] {
			t.Errorf("network list missing %q", want)
		}
	}
}

func TestNetworkEndpointsBuiltinErrors(t *testing.T) {
	a := testNetworkAgent(t)
	a.netMode = "bridge"
	a.bridgeUp = true

	rec := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodDelete, "/networks/bridge", nil)
	a.handleNetworkAction(rec, req)
	if rec.Code != http.StatusForbidden {
		t.Fatalf("delete bridge status = %d, want 403", rec.Code)
	}

	// пользовательская сеть, занятая контейнером, не удаляется
	spec := &NetworkSpec{ID: "net-1", Name: "backend", Driver: "bridge",
		Subnet: "172.21.1.0/24", Gateway: "172.21.1.1", Bridge: "stg1"}
	a.networks[spec.Name] = spec
	a.networkOrder = append(a.networkOrder, spec.Name)
	a.containers["c1"] = &managedContainer{ID: "c1", Name: "web", NetMode: "backend"}
	rec = httptest.NewRecorder()
	req = httptest.NewRequest(http.MethodDelete, "/networks/backend", nil)
	a.handleNetworkAction(rec, req)
	if rec.Code != http.StatusConflict {
		t.Fatalf("delete busy network status = %d, want 409 (%s)", rec.Code, rec.Body.String())
	}
}

func TestConnectDisconnectStoppedContainer(t *testing.T) {
	a := testNetworkAgent(t)
	a.netMode = "bridge"
	a.bridgeUp = true
	spec := &NetworkSpec{ID: "net-1", Name: "backend", Driver: "bridge",
		Subnet: "172.21.1.0/24", Gateway: "172.21.1.1", Bridge: "stg1"}
	a.networks[spec.Name] = spec
	a.networkOrder = append(a.networkOrder, spec.Name)
	a.containers["cid1"] = &managedContainer{ID: "cid1", Name: "web", NetMode: "bridge", State: "exited"}

	rec := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodPost, "/networks/backend/connect",
		strings.NewReader(`{"Container":"web"}`))
	a.handleNetworkAction(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("connect status = %d: %s", rec.Code, rec.Body.String())
	}
	if got := a.containers["cid1"].NetMode; got != "backend" {
		t.Fatalf("net mode = %q", got)
	}
	rec = httptest.NewRecorder()
	req = httptest.NewRequest(http.MethodPost, "/networks/backend/disconnect",
		strings.NewReader(`{"Container":"cid1"}`))
	a.handleNetworkAction(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("disconnect status = %d: %s", rec.Code, rec.Body.String())
	}
	if got := a.containers["cid1"].NetMode; got != "bridge" {
		t.Fatalf("net mode after disconnect = %q", got)
	}
}

func TestBridgeWithoutGroupDoesNotSeeMembers(t *testing.T) {
	a := testNetworkAgent(t)
	a.containers["c1"] = &managedContainer{ID: "c1", Name: "one", NetMode: "bridge", IP: "172.18.0.2"}
	a.containers["c2"] = &managedContainer{ID: "c2", Name: "two", NetMode: "bridge", IP: "172.18.0.3"}
	a.networkIPs["bridge"] = map[string]string{"c1": "172.18.0.2", "c2": "172.18.0.3"}

	if peers := a.networkPeers("bridge", "c1"); len(peers) != 0 {
		t.Fatalf("bridge peers = %v, want none", peers)
	}
	a.refreshNetworkHosts("bridge")
	hosts1, err := os.ReadFile(filepath.Join(stateDir, "containers", "c1", "hosts"))
	if err != nil {
		t.Fatal(err)
	}
	text1 := string(hosts1)
	if !strings.Contains(text1, "172.18.0.2\tone") {
		t.Errorf("hosts без своего адреса:\n%s", text1)
	}
	for _, neighbor := range []string{"172.18.0.3", "two"} {
		if strings.Contains(text1, neighbor) {
			t.Errorf("в hosts контейнера без группы попал сосед %q:\n%s", neighbor, text1)
		}
	}

	// Участники группы по-прежнему видят друг друга.
	a.containers["c3"] = &managedContainer{ID: "c3", Name: "db", NetMode: "backend", IP: "172.21.1.2"}
	a.containers["c4"] = &managedContainer{ID: "c4", Name: "api", NetMode: "backend", IP: "172.21.1.3"}
	a.networkIPs["backend"] = map[string]string{"c3": "172.21.1.2", "c4": "172.21.1.3"}
	if peers := a.networkPeers("backend", "c3"); len(peers) != 1 || peers[0].IP != "172.21.1.3" {
		t.Fatalf("backend peers = %v", peers)
	}
	a.refreshNetworkHosts("backend")
	hosts3, err := os.ReadFile(filepath.Join(stateDir, "containers", "c3", "hosts"))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(hosts3), "172.21.1.3\tapi") {
		t.Errorf("в hosts контейнера группы нет соседа api:\n%s", hosts3)
	}
}

func TestContainerNetworkStepsIsolateBridgeOnly(t *testing.T) {
	mc := &managedContainer{ID: "c1234567890", NetNS: "st-c123456", Veth: "tvc12345"}
	bridge := &NetworkSpec{Name: "bridge", Driver: "bridge", Bridge: "stead0",
		Subnet: "172.18.0.0/16", Gateway: "172.18.0.1"}
	group := &NetworkSpec{Name: "backend", Driver: "bridge", Bridge: "stg1",
		Subnet: "172.21.1.0/24", Gateway: "172.21.1.1"}
	isolatedStep := "/sbin/ip link set tvc12345 type bridge_slave isolated on"
	hasIsolated := func(steps [][]string) bool {
		for _, step := range steps {
			if strings.Join(step, " ") == isolatedStep {
				return true
			}
		}
		return false
	}
	bridgeSteps := containerNetworkSteps(mc, bridge, "172.18.0.2", "tcc12345", "16")
	if !hasIsolated(bridgeSteps) {
		t.Fatalf("для контейнера без группы нет изоляции порта: %v", bridgeSteps)
	}
	groupSteps := containerNetworkSteps(mc, group, "172.21.1.2", "tcc12345", "24")
	if hasIsolated(groupSteps) {
		t.Fatalf("участник группы не должен быть изолирован: %v", groupSteps)
	}
}

func TestDockerAPIInputRuleDropsGroupWithoutBridge(t *testing.T) {
	rule := strings.Join(dockerAPIInputRule(), " ")
	want := "INPUT -i " + configBridgeName + " -p tcp -m tcp --dport " + strconv.Itoa(configGuestDockerPort) + " -j DROP"
	if rule != want {
		t.Fatalf("правило INPUT = %q, ждали %q", rule, want)
	}
}

func TestGroupHostsExposeAPIOnlyForGroups(t *testing.T) {
	a := testNetworkAgent(t)
	spec := &NetworkSpec{
		ID: "net-1", Name: "backend", Driver: "bridge",
		Subnet: "172.21.1.0/24", Gateway: "172.21.1.1", Bridge: "stg1",
	}
	a.networks[spec.Name] = spec
	a.networkOrder = append(a.networkOrder, spec.Name)
	a.containers["c1"] = &managedContainer{ID: "c1", Name: "one", NetMode: "bridge", IP: "172.18.0.2"}
	a.containers["c3"] = &managedContainer{ID: "c3", Name: "api", NetMode: "backend", IP: "172.21.1.2"}
	a.networkIPs["bridge"] = map[string]string{"c1": "172.18.0.2"}
	a.networkIPs["backend"] = map[string]string{"c3": "172.21.1.2"}

	a.refreshNetworkHosts("backend")
	hosts, err := os.ReadFile(filepath.Join(stateDir, "containers", "c3", "hosts"))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(hosts), "172.21.1.1\t"+apiHostAlias+"\n") {
		t.Errorf("в hosts участника группы нет %s:\n%s", apiHostAlias, hosts)
	}

	a.refreshNetworkHosts("bridge")
	hosts, err = os.ReadFile(filepath.Join(stateDir, "containers", "c1", "hosts"))
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(hosts), apiHostAlias) || strings.Contains(string(hosts), "172.21.1.1") {
		t.Errorf("в hosts контейнера без группы попал API движка:\n%s", hosts)
	}
}
