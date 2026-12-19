package main

import (
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

// NetworkSpec — сеть/группа контейнеров. Для bridge-сетей хранит подсеть,
// шлюз и имя моста в госте; встроенные bridge/host/none не сохраняются в
// networks.json, но всегда возвращаются API.
type NetworkSpec struct {
	ID       string            `json:"id"`
	Name     string            `json:"name"`
	Driver   string            `json:"driver"`
	Subnet   string            `json:"subnet,omitempty"`
	Gateway  string            `json:"gateway,omitempty"`
	Bridge   string            `json:"bridge,omitempty"`
	Internal bool              `json:"internal,omitempty"`
	Created  string            `json:"created,omitempty"`
	Labels   map[string]string `json:"labels,omitempty"`
	Options  map[string]string `json:"options,omitempty"`
}

type networkState struct {
	Next     int            `json:"next"`
	Networks []*NetworkSpec `json:"networks"`
}

var networksStatePath = configGuestStateDir + "/networks.json"

const (
	groupSubnetBase = "172.21.0.0"
	groupSubnetBits = 24
)

func newBuiltinNetworks() map[string]*NetworkSpec {
	created := "2026-01-01T00:00:00Z"
	return map[string]*NetworkSpec{
		"bridge": {
			ID: "stead-default-bridge", Name: "bridge", Driver: "bridge",
			Subnet: configBridgeSubnet, Gateway: configBridgeGateway,
			Bridge: configBridgeName, Created: created,
		},
		"host": {ID: "host", Name: "host", Driver: "host", Created: created},
		"none": {ID: "none", Name: "none", Driver: "null", Created: created},
	}
}

func validNetworkName(name string) bool {
	if name == "" || len(name) > 63 || name == "." || name == ".." {
		return false
	}
	for i, r := range name {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') {
			continue
		}
		if i > 0 && (r == '-' || r == '_' || r == '.') {
			continue
		}
		return false
	}
	return true
}

func canonicalNetworkName(raw string) string {
	name := strings.TrimSpace(raw)
	if name == "" || name == "default" || name == configBridgeName {
		return "bridge"
	}
	return name
}

func (a *Agent) initNetwork() {
	a.netMu.Lock()
	defer a.netMu.Unlock()
	a.netMode = "host"
	if err := a.loadNetworksLocked(); err != nil {
		log.Printf("сети: %v", err)
	}
	if err := a.setupBridgeLocked(); err != nil {
		log.Printf("bridge-сеть недоступна (%v) — контейнеры будут в сети гостя", err)
		say("сеть контейнеров: bridge недоступен (%v), режим host", err)
		return
	}
	a.netMode = "bridge"
	a.bridgeUp = true
	if err := ensureDockerAPIGuardLocked(); err != nil {
		log.Printf("защита Docker API от контейнеров без группы: %v", err)
	}
	say("сеть контейнеров: bridge %s %s, NAT через eth0", bridgeName, bridgeSubnet)
}

func (a *Agent) ensureNetworkMapsLocked() {
	if a.networks == nil {
		a.networks = newBuiltinNetworks()
	}
	if a.networkIPs == nil {
		a.networkIPs = make(map[string]map[string]string)
	}
	for _, spec := range newBuiltinNetworks() {
		if _, ok := a.networks[spec.Name]; !ok {
			a.networks[spec.Name] = spec
		}
	}
	if a.networkOrder == nil {
		a.networkOrder = otherUserNetworks(a.networks)
	}
}

func otherUserNetworks(networks map[string]*NetworkSpec) []string {
	var names []string
	for name, spec := range networks {
		if name == "bridge" || name == "host" || name == "none" {
			continue
		}
		if spec != nil {
			names = append(names, name)
		}
	}
	return names
}

func (a *Agent) loadNetworksLocked() error {
	a.ensureNetworkMapsLocked()
	data, err := os.ReadFile(networksStatePath)
	if err != nil {
		if os.IsNotExist(err) {
			return nil
		}
		return fmt.Errorf("чтение %s: %w", networksStatePath, err)
	}
	var state networkState
	if err := json.Unmarshal(data, &state); err != nil {
		return fmt.Errorf("разбор %s: %w", networksStatePath, err)
	}
	if state.Next > 0 {
		a.networkNext = state.Next
	}
	for _, spec := range state.Networks {
		if spec == nil || !validNetworkName(spec.Name) || spec.Name == "bridge" || spec.Name == "host" || spec.Name == "none" {
			continue
		}
		if spec.ID == "" {
			spec.ID = randomHex(32)
		}
		if spec.Driver == "" {
			spec.Driver = "bridge"
		}
		if _, exists := a.networks[spec.Name]; exists {
			continue
		}
		a.networks[spec.Name] = spec
	}
	a.networkOrder = otherUserNetworks(a.networks)
	return nil
}

func (a *Agent) saveNetworksLocked() error {
	if err := os.MkdirAll(filepath.Dir(networksStatePath), 0o755); err != nil {
		return err
	}
	state := networkState{Next: a.networkNext}
	for _, spec := range a.networks {
		if spec.Name == "bridge" || spec.Name == "host" || spec.Name == "none" {
			continue
		}
		state.Networks = append(state.Networks, spec)
	}
	data, err := json.MarshalIndent(state, "", "  ")
	if err != nil {
		return err
	}
	tmp := networksStatePath + ".tmp"
	if err := os.WriteFile(tmp, data, 0o644); err != nil {
		return err
	}
	return os.Rename(tmp, networksStatePath)
}

// ---------- мосты, NAT и изоляция ----------

func (a *Agent) setupBridgeLocked() error {
	a.ensureNetworkMapsLocked()
	spec := a.networks["bridge"]
	if spec == nil {
		return errors.New("встроенная сеть bridge не найдена")
	}
	if err := a.setupBridgeForLocked(spec); err != nil {
		return err
	}
	for _, other := range a.networks {
		if other.Name == "bridge" || other.Driver != "bridge" || other.Bridge == "" {
			continue
		}
		if err := a.ensureDropPairLocked(other, spec); err != nil {
			log.Printf("изоляция сетей %s/%s: %v", other.Name, spec.Name, err)
		}
	}
	return nil
}

// dockerAPIInputRule — правило INPUT, закрывающее Docker API движка (порт
// агента) для контейнеров без группы. Они подключены изолированными портами
// к мосту встроенной сети, а участники групп — к отдельным мостам групп,
// поэтому DROP по интерфейсу встроенного моста пропускает API только
// участникам групп (через их мост) и приложению (hostfwd 127.0.0.1 телефона
// приходит на eth0 гостя). Из LAN и с других устройств порт недоступен.
func dockerAPIInputRule() []string {
	return []string{"INPUT", "-i", configBridgeName, "-p", "tcp", "-m", "tcp",
		"--dport", strconv.Itoa(configGuestDockerPort), "-j", "DROP"}
}

func ensureDockerAPIGuardLocked() error {
	return insertRule("", dockerAPIInputRule()...)
}

func ensureRule(table string, args ...string) error {
	bin := iptablesBin()
	base := []string{}
	if table != "" {
		base = append(base, "-t", table)
	}
	checkArgs := append(append([]string{}, base...), "-C")
	checkArgs = append(checkArgs, args...)
	if _, err := runCmd(bin, checkArgs...); err == nil {
		return nil
	}
	addArgs := append(append([]string{}, base...), "-A")
	addArgs = append(addArgs, args...)
	_, err := runCmd(bin, addArgs...)
	return err
}

func insertRule(table string, args ...string) error {
	bin := iptablesBin()
	base := []string{}
	if table != "" {
		base = append(base, "-t", table)
	}
	checkArgs := append(append([]string{}, base...), "-C")
	checkArgs = append(checkArgs, args...)
	if _, err := runCmd(bin, checkArgs...); err == nil {
		return nil
	}
	addArgs := append(append([]string{}, base...), "-I")
	addArgs = append(addArgs, args...)
	_, err := runCmd(bin, addArgs...)
	return err
}

func (a *Agent) ensureDropPairLocked(left, right *NetworkSpec) error {
	if left == nil || right == nil || left.Bridge == "" || right.Bridge == "" || left.Bridge == right.Bridge {
		return nil
	}
	return insertRule("", "FORWARD", "-i", left.Bridge, "-o", right.Bridge, "-j", "DROP")
}

func (a *Agent) setupBridgeForLocked(spec *NetworkSpec) error {
	if spec == nil || spec.Driver != "bridge" {
		return nil
	}
	if spec.Bridge == "" {
		spec.Bridge = configBridgeName
	}
	if err := os.MkdirAll(netnsDir, 0o755); err != nil {
		return fmt.Errorf("netns каталог: %w", err)
	}
	if _, err := runCmd("/sbin/ip", "link", "show", spec.Bridge); err != nil {
		if _, err := runCmd("/sbin/ip", "link", "add", spec.Bridge, "type", "bridge"); err != nil {
			return err
		}
	}
	prefix := prefixLenForSubnet(spec.Subnet)
	if _, err := runCmd("/sbin/ip", "addr", "replace", spec.Gateway+"/"+prefix, "dev", spec.Bridge); err != nil {
		return err
	}
	if _, err := runCmd("/sbin/ip", "link", "set", spec.Bridge, "up"); err != nil {
		return err
	}
	if err := os.WriteFile("/proc/sys/net/ipv4/ip_forward", []byte("1\n"), 0o644); err != nil {
		return fmt.Errorf("ip_forward: %w", err)
	}
	if !spec.Internal {
		if err := ensureRule("nat", "POSTROUTING", "-s", spec.Subnet, "!", "-o", spec.Bridge, "-j", "MASQUERADE"); err != nil {
			return fmt.Errorf("NAT: %w", err)
		}
	}
	if err := ensureRule("", "FORWARD", "-i", spec.Bridge, "-j", "ACCEPT"); err != nil {
		return fmt.Errorf("FORWARD in: %w", err)
	}
	if err := ensureRule("", "FORWARD", "-o", spec.Bridge, "-j", "ACCEPT"); err != nil {
		return fmt.Errorf("FORWARD out: %w", err)
	}
	return nil
}

func (a *Agent) removeBridgeLocked(spec *NetworkSpec) {
	if spec == nil || spec.Driver != "bridge" || spec.Bridge == "" || spec.Name == "bridge" {
		return
	}
	bin := iptablesBin()
	_, _ = runCmd(bin, "-t", "nat", "-D", "POSTROUTING", "-s", spec.Subnet, "!", "-o", spec.Bridge, "-j", "MASQUERADE")
	_, _ = runCmd(bin, "-D", "FORWARD", "-i", spec.Bridge, "-j", "ACCEPT")
	_, _ = runCmd(bin, "-D", "FORWARD", "-o", spec.Bridge, "-j", "ACCEPT")
	for _, other := range a.networks {
		if other == nil || other.Bridge == "" || other.Bridge == spec.Bridge {
			continue
		}
		_, _ = runCmd(bin, "-D", "FORWARD", "-i", spec.Bridge, "-o", other.Bridge, "-j", "DROP")
		_, _ = runCmd(bin, "-D", "FORWARD", "-i", other.Bridge, "-o", spec.Bridge, "-j", "DROP")
	}
	_, _ = runCmd("/sbin/ip", "link", "set", spec.Bridge, "down")
	_, _ = runCmd("/sbin/ip", "link", "del", spec.Bridge)
}

func prefixLenForSubnet(subnet string) string {
	_, network, err := net.ParseCIDR(subnet)
	if err != nil {
		return "24"
	}
	ones, _ := network.Mask.Size()
	return strconv.Itoa(ones)
}

// ---------- адресация ----------

func (a *Agent) resolveNetworkLocked(query string) (*NetworkSpec, error) {
	query = canonicalNetworkName(query)
	if spec, ok := a.networks[query]; ok {
		return spec, nil
	}
	for _, spec := range a.networks {
		if spec.ID == query || (len(query) >= 4 && strings.HasPrefix(spec.ID, query)) {
			return spec, nil
		}
	}
	return nil, fmt.Errorf("сеть %q не найдена", query)
}

func (a *Agent) removeContainerIPLocked(id, exceptNetwork string) {
	for network, ips := range a.networkIPs {
		if network == exceptNetwork {
			continue
		}
		delete(ips, id)
	}
}

func (a *Agent) allocateIPForNetworkLocked(spec *NetworkSpec, id string) (string, error) {
	if spec == nil || spec.Subnet == "" {
		return "", fmt.Errorf("у сети %q нет подсети", spec.Name)
	}
	if ips, ok := a.networkIPs[spec.Name]; ok {
		if ip, exists := ips[id]; exists && ip != "" {
			return ip, nil
		}
	}
	_, network, err := net.ParseCIDR(spec.Subnet)
	if err != nil || network.IP.To4() == nil {
		return "", fmt.Errorf("неверная подсеть %q", spec.Subnet)
	}
	base := binary.BigEndian.Uint32(network.IP.To4())
	ones, bits := network.Mask.Size()
	size := uint32(1) << uint(bits-ones)
	if size < 4 {
		return "", fmt.Errorf("подсеть %q слишком мала", spec.Subnet)
	}
	used := map[string]bool{spec.Gateway: true}
	if ips := a.networkIPs[spec.Name]; ips != nil {
		for _, ip := range ips {
			used[ip] = true
		}
	}
	for host := uint32(2); host < size-1; host++ {
		ip := make(net.IP, 4)
		binary.BigEndian.PutUint32(ip, base+host)
		candidate := ip.String()
		if used[candidate] {
			continue
		}
		if a.networkIPs[spec.Name] == nil {
			a.networkIPs[spec.Name] = make(map[string]string)
		}
		a.networkIPs[spec.Name][id] = candidate
		return candidate, nil
	}
	return "", fmt.Errorf("в сети %q закончились адреса", spec.Name)
}

// networkMembersIsolated сообщает, что участники сети не должны видеть друг
// друга. Для встроенной bridge-сети это контейнеры без группы: каждый
// подключается к мосту изолированным портом (bridge port isolation), поэтому
// видит шлюз и внешнюю сеть, но не соседей по мосту. Участники группы
// (пользовательской сети) видят друг друга.
func networkMembersIsolated(network string) bool {
	return canonicalNetworkName(network) == "bridge"
}

// containerNetworkSteps — команды создания netns и подключения veth к мосту.
// Для сети без группы порт моста помечается isolated до поднятия линка.
func containerNetworkSteps(mc *managedContainer, spec *NetworkSpec, ip, vethPeer, prefix string) [][]string {
	steps := [][]string{
		{"/sbin/ip", "netns", "add", mc.NetNS},
		{"/sbin/ip", "-n", mc.NetNS, "link", "set", "lo", "up"},
		{"/sbin/ip", "link", "add", mc.Veth, "type", "veth", "peer", "name", vethPeer},
		{"/sbin/ip", "link", "set", vethPeer, "netns", mc.NetNS},
		{"/sbin/ip", "link", "set", mc.Veth, "master", spec.Bridge},
	}
	if networkMembersIsolated(spec.Name) {
		steps = append(steps, []string{"/sbin/ip", "link", "set", mc.Veth, "type", "bridge_slave", "isolated", "on"})
	}
	return append(steps,
		[]string{"/sbin/ip", "link", "set", mc.Veth, "up"},
		[]string{"/sbin/ip", "-n", mc.NetNS, "link", "set", vethPeer, "name", "eth0"},
		[]string{"/sbin/ip", "-n", mc.NetNS, "addr", "add", ip + "/" + prefix, "dev", "eth0"},
		[]string{"/sbin/ip", "-n", mc.NetNS, "link", "set", "eth0", "up"},
		[]string{"/sbin/ip", "-n", mc.NetNS, "route", "add", "default", "via", spec.Gateway},
	)
}

func (a *Agent) ensureContainerNetworkLocked(mc *managedContainer) error {
	a.ensureNetworkMapsLocked()
	mode := canonicalNetworkName(mc.NetMode)
	if mode == "host" {
		mc.IP = "127.0.0.1"
		a.writeContainerFiles(mc.ID, mc.Name, mode, mc.IP, mc.ExtraHosts)
		return nil
	}
	spec, err := a.resolveNetworkLocked(mode)
	if err != nil {
		return err
	}
	mode = spec.Name
	mc.NetMode = mode
	if spec.Driver == "null" || mode == "none" {
		mc.IP = ""
		return a.ensureIsolatedNetNSLocked(mc)
	}
	if spec.Driver != "bridge" {
		return fmt.Errorf("сеть %q: драйвер %q не поддерживается", spec.Name, spec.Driver)
	}
	if mode == "bridge" {
		if !a.bridgeUp {
			if err := a.setupBridgeLocked(); err != nil {
				return fmt.Errorf("bridge %s недоступен: %w", spec.Bridge, err)
			}
			a.bridgeUp = true
		}
		// Без правила, закрывающего API со встроенного моста, контейнер без
		// группы увидел бы Docker API движка — контейнер не запускаем.
		if err := ensureDockerAPIGuardLocked(); err != nil {
			return fmt.Errorf("защита Docker API от контейнеров без группы: %w", err)
		}
	} else if err := a.setupBridgeForLocked(spec); err != nil {
		return fmt.Errorf("сеть %s: %w", spec.Name, err)
	}
	// Изоляция с остальными bridge-сетями.
	for _, other := range a.networks {
		if other == nil || other.Name == spec.Name || other.Driver != "bridge" || other.Bridge == "" {
			continue
		}
		if err := a.ensureDropPairLocked(spec, other); err != nil {
			log.Printf("изоляция %s/%s: %v", spec.Name, other.Name, err)
		}
	}
	a.removeContainerIPLocked(mc.ID, spec.Name)
	ip, err := a.allocateIPForNetworkLocked(spec, mc.ID)
	if err != nil {
		return err
	}
	mc.IP = ip
	if mc.NetNS == "" {
		mc.NetNS = "st-" + mc.ID[:8]
	}
	if mc.Veth == "" {
		mc.Veth = "tv" + mc.ID[:8]
	}
	vethPeer := "tc" + mc.ID[:8]
	prefix := prefixLenForSubnet(spec.Subnet)

	_, _ = runCmd("/sbin/ip", "netns", "del", mc.NetNS)
	_, _ = runCmd("/sbin/ip", "link", "del", mc.Veth)

	steps := containerNetworkSteps(mc, spec, ip, vethPeer, prefix)
	for _, step := range steps {
		if _, err := runCmd(step[0], step[1:]...); err != nil {
			_, _ = runCmd("/sbin/ip", "link", "del", mc.Veth)
			_, _ = runCmd("/sbin/ip", "netns", "del", mc.NetNS)
			return fmt.Errorf("сеть контейнера %s: %w", mc.Name, err)
		}
	}
	return nil
}

func (a *Agent) ensureIsolatedNetNSLocked(mc *managedContainer) error {
	if mc.NetNS == "" {
		mc.NetNS = "st-" + mc.ID[:8]
	}
	_, _ = runCmd("/sbin/ip", "netns", "del", mc.NetNS)
	steps := [][]string{
		{"/sbin/ip", "netns", "add", mc.NetNS},
		{"/sbin/ip", "-n", mc.NetNS, "link", "set", "lo", "up"},
	}
	for _, step := range steps {
		if _, err := runCmd(step[0], step[1:]...); err != nil {
			return fmt.Errorf("сеть контейнера %s (none): %w", mc.Name, err)
		}
	}
	return nil
}

func (a *Agent) cleanupNetwork(mc *managedContainer) {
	if mc == nil {
		return
	}
	a.netMu.Lock()
	a.removeContainerIPLocked(mc.ID, "")
	if mc.Veth != "" {
		_, _ = runCmd("/sbin/ip", "link", "del", mc.Veth)
	}
	if mc.NetNS != "" && mc.NetMode != "host" {
		_, _ = runCmd("/sbin/ip", "netns", "del", mc.NetNS)
	}
	mc.IP = ""
	a.netMu.Unlock()
}

// allocateIPLocked — совместимая обёртка для старого кода/тестов.
func (a *Agent) allocateIPLocked(id string) string {
	a.netMu.Lock()
	defer a.netMu.Unlock()
	a.ensureNetworkMapsLocked()
	ip, _ := a.allocateIPForNetworkLocked(a.networks["bridge"], id)
	return ip
}

// ---------- /etc/hosts участников сети ----------

// apiHostAlias — имя Docker API движка в /etc/hosts участника группы.
const apiHostAlias = "stead-api"

type hostPeer struct {
	Name string
	IP   string
}

func (a *Agent) networkPeers(network, excludeID string) []hostPeer {
	a.netMu.Lock()
	defer a.netMu.Unlock()
	network = canonicalNetworkName(network)
	if network == "host" || network == "none" || networkMembersIsolated(network) {
		return nil
	}
	ips := a.networkIPs[network]
	if len(ips) == 0 {
		return nil
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	peers := make([]hostPeer, 0, len(ips))
	for id, ip := range ips {
		if id == excludeID || ip == "" {
			continue
		}
		mc := a.containers[id]
		if mc == nil || canonicalNetworkName(mc.NetMode) != network {
			continue
		}
		peers = append(peers, hostPeer{Name: shortHostname(mc.Name), IP: ip})
	}
	return peers
}

// refreshNetworkHosts переписывает /etc/hosts всем контейнерам сети, чтобы
// они видели имена и адреса друг друга. У контейнеров без группы (bridge)
// соседей нет — в файле остаётся только собственное имя. Вызывается при
// старте, остановке, переименовании и удалении участников.
func (a *Agent) refreshNetworkHosts(network string) {
	network = canonicalNetworkName(network)
	a.netMu.Lock()
	peers := func() []hostPeer {
		if network == "host" || network == "none" || networkMembersIsolated(network) {
			return nil
		}
		ips := a.networkIPs[network]
		if len(ips) == 0 {
			return nil
		}
		peers := make([]hostPeer, 0, len(ips))
		for id, ip := range ips {
			if ip == "" {
				continue
			}
			a.mu.Lock()
			mc := a.containers[id]
			a.mu.Unlock()
			if mc == nil || canonicalNetworkName(mc.NetMode) != network {
				continue
			}
			peers = append(peers, hostPeer{Name: shortHostname(mc.Name), IP: ip})
		}
		// Участник группы видит Docker API движка по постоянному имени
		// stead-api — это шлюз его моста. Безгрупповым имя не добавляем: с
		// моста встроенной сети API закрыт правилом INPUT.
		if spec := a.networks[network]; spec != nil && spec.Driver == "bridge" && spec.Gateway != "" {
			peers = append(peers, hostPeer{Name: apiHostAlias, IP: spec.Gateway})
		}
		return peers
	}()
	type target struct {
		id, name, mode, ip, hostname      string
		extra, dns, dnsSearch, dnsOptions []string
	}
	var targets []target
	a.mu.Lock()
	for _, mc := range a.containers {
		if canonicalNetworkName(mc.NetMode) != network {
			continue
		}
		targets = append(targets, target{
			id: mc.ID, name: mc.Name, mode: mc.NetMode, ip: mc.IP, hostname: mc.Hostname,
			extra: append([]string{}, mc.ExtraHosts...),
			dns:   append([]string{}, mc.DNS...), dnsSearch: append([]string{}, mc.DNSSearch...), dnsOptions: append([]string{}, mc.DNSOptions...),
		})
	}
	a.mu.Unlock()
	a.netMu.Unlock()
	for _, t := range targets {
		own := peers
		filtered := make([]hostPeer, 0, len(own))
		for _, peer := range own {
			if peer.Name != shortHostname(t.name) || network == "host" || network == "none" {
				filtered = append(filtered, peer)
			}
		}
		a.writeContainerFilesOptions(containerFileOptions{
			ID: t.id, Name: t.name, Hostname: t.hostname, Mode: t.mode, IP: t.ip,
			ExtraHosts: t.extra, DNS: t.dns, DNSSearch: t.dnsSearch, DNSOptions: t.dnsOptions, Peers: filtered,
		})
	}
}

func (a *Agent) refreshAllNetworkHosts() {
	a.netMu.Lock()
	names := make([]string, 0, len(a.networks))
	for name := range a.networks {
		names = append(names, name)
	}
	a.netMu.Unlock()
	for _, name := range names {
		a.refreshNetworkHosts(name)
	}
}

// ---------- Docker API /networks ----------

func (a *Agent) handleNetworks(w http.ResponseWriter, r *http.Request) {
	path := r.URL.Path
	switch {
	case path == "/networks" && r.Method == http.MethodGet:
		a.handleListNetworks(w, r)
	case path == "/networks/create" && r.Method == http.MethodPost:
		a.handleCreateNetwork(w, r)
	case strings.HasPrefix(path, "/networks/"):
		a.handleNetworkAction(w, r)
	default:
		dockerError(w, http.StatusMethodNotAllowed, "method not allowed")
	}
}

func (a *Agent) networkJSONLocked(spec *NetworkSpec) map[string]any {
	ipam := map[string]any{"Driver": "default", "Config": []map[string]any{}}
	prefix := "24"
	if spec.Subnet != "" {
		prefix = prefixLenForSubnet(spec.Subnet)
		ipam["Config"] = []map[string]any{{"Subnet": spec.Subnet, "Gateway": spec.Gateway}}
	}
	containers := map[string]any{}
	if spec.Driver == "bridge" && spec.Name != "host" && spec.Name != "none" {
		for id, ip := range a.networkIPs[spec.Name] {
			a.mu.Lock()
			mc := a.containers[id]
			a.mu.Unlock()
			if mc == nil || canonicalNetworkName(mc.NetMode) != spec.Name || ip == "" {
				continue
			}
			containers[id] = map[string]any{
				"Name":        mc.Name,
				"EndpointID":  id[:minInt(len(id), 12)] + spec.ID[:minInt(len(spec.ID), 12)],
				"MacAddress":  "",
				"IPv4Address": ip + "/" + prefix,
				"IPv6Address": "",
			}
		}
	}
	options := spec.Options
	if options == nil {
		options = map[string]string{}
	}
	labels := spec.Labels
	if labels == nil {
		labels = map[string]string{}
	}
	out := map[string]any{
		"Name":       spec.Name,
		"Id":         spec.ID,
		"Created":    spec.Created,
		"Scope":      "local",
		"Driver":     spec.Driver,
		"EnableIPv6": false,
		"IPAM":       ipam,
		"Internal":   spec.Internal,
		"Attachable": false,
		"Ingress":    false,
		"ConfigFrom": map[string]any{"Network": ""},
		"ConfigOnly": false,
		"Containers": containers,
		"Options":    options,
		"Labels":     labels,
	}
	if spec.Bridge != "" && spec.Name != "bridge" {
		options["com.docker.network.bridge.name"] = spec.Bridge
	}
	return out
}

func (a *Agent) handleListNetworks(w http.ResponseWriter, r *http.Request) {
	scope := scopeFromContext(r)
	a.netMu.Lock()
	a.ensureNetworkMapsLocked()
	if !scope.admin {
		out := make([]map[string]any, 0, 1)
		if spec := a.networks[scope.group]; spec != nil {
			out = append(out, a.networkJSONLocked(spec))
		}
		a.netMu.Unlock()
		writeJSON(w, http.StatusOK, out)
		return
	}
	out := make([]map[string]any, 0, len(a.networks))
	seen := map[string]bool{}
	for _, name := range []string{"bridge", "host", "none"} {
		if spec := a.networks[name]; spec != nil {
			out = append(out, a.networkJSONLocked(spec))
			seen[name] = true
		}
	}
	for _, name := range a.networkOrder {
		if seen[name] {
			continue
		}
		if spec := a.networks[name]; spec != nil {
			out = append(out, a.networkJSONLocked(spec))
			seen[name] = true
		}
	}
	for name, spec := range a.networks {
		if !seen[name] {
			out = append(out, a.networkJSONLocked(spec))
		}
	}
	a.netMu.Unlock()
	writeJSON(w, http.StatusOK, out)
}

func (a *Agent) handleNetworkAction(w http.ResponseWriter, r *http.Request) {
	rest := strings.TrimPrefix(r.URL.Path, "/networks/")
	parts := strings.SplitN(rest, "/", 2)
	query := parts[0]
	action := ""
	if len(parts) == 2 {
		action = strings.Trim(parts[1], "/")
	}
	a.netMu.Lock()
	a.ensureNetworkMapsLocked()
	spec, err := a.resolveNetworkLocked(query)
	a.netMu.Unlock()
	if err != nil {
		dockerError(w, http.StatusNotFound, err.Error())
		return
	}
	switch {
	case action == "" && r.Method == http.MethodGet:
		a.netMu.Lock()
		body := a.networkJSONLocked(spec)
		a.netMu.Unlock()
		writeJSON(w, http.StatusOK, body)
	case action == "" && r.Method == http.MethodDelete:
		a.handleRemoveNetwork(w, spec)
	case action == "connect" && r.Method == http.MethodPost:
		a.handleConnectNetwork(w, r, spec)
	case action == "disconnect" && r.Method == http.MethodPost:
		a.handleDisconnectNetwork(w, r, spec)
	default:
		dockerError(w, http.StatusNotFound, "unknown network endpoint")
	}
}

func (a *Agent) nextGroupSubnetLocked() (subnet, gateway, bridge string, index int, err error) {
	used := map[string]bool{}
	for _, spec := range a.networks {
		if spec.Subnet != "" {
			used[spec.Subnet] = true
		}
	}
	start := a.networkNext
	if start < 1 {
		start = 1
	}
	for idx := start; idx < 250; idx++ {
		candidate := fmt.Sprintf("172.21.%d.0/24", idx)
		if used[candidate] || overlapsSubnet(candidate, configBridgeSubnet) {
			continue
		}
		return candidate, fmt.Sprintf("172.21.%d.1", idx), fmt.Sprintf("stg%d", idx), idx, nil
	}
	return "", "", "", 0, errors.New("свободные подсети для групп закончились")
}

func overlapsSubnet(a, b string) bool {
	_, na, errA := net.ParseCIDR(a)
	_, nb, errB := net.ParseCIDR(b)
	if errA != nil || errB != nil {
		return false
	}
	return na.Contains(nb.IP) || nb.Contains(na.IP)
}

func bridgeNameFromOptions(options map[string]string) string {
	name := strings.TrimSpace(options["com.docker.network.bridge.name"])
	if name == "" || len(name) > 15 {
		return ""
	}
	for _, r := range name {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '_' || r == '-' {
			continue
		}
		return ""
	}
	return name
}

func (a *Agent) handleCreateNetwork(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Name       string            `json:"Name"`
		Driver     string            `json:"Driver"`
		Internal   bool              `json:"Internal"`
		EnableIPv6 bool              `json:"EnableIPv6"`
		Labels     map[string]string `json:"Labels"`
		Options    map[string]string `json:"Options"`
		IPAM       *struct {
			Driver string `json:"Driver"`
			Config []struct {
				Subnet  string `json:"Subnet"`
				Gateway string `json:"Gateway"`
			} `json:"Config"`
		} `json:"IPAM"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil && !errors.Is(err, os.ErrClosed) {
		dockerError(w, http.StatusBadRequest, "неверный JSON: "+err.Error())
		return
	}
	name := strings.TrimSpace(req.Name)
	if !validNetworkName(name) {
		dockerError(w, http.StatusBadRequest, fmt.Sprintf("недопустимое имя сети %q", name))
		return
	}
	if name == "bridge" || name == "host" || name == "none" {
		dockerError(w, http.StatusForbidden, fmt.Sprintf("сеть %q встроенная", name))
		return
	}
	if req.Driver != "" && req.Driver != "bridge" {
		dockerError(w, http.StatusBadRequest, fmt.Sprintf("драйвер сети %q не поддерживается (только bridge)", req.Driver))
		return
	}
	a.netMu.Lock()
	defer a.netMu.Unlock()
	a.ensureNetworkMapsLocked()
	if _, exists := a.networks[name]; exists {
		dockerError(w, http.StatusConflict, fmt.Sprintf("сеть %q уже существует", name))
		return
	}
	var subnet, gateway, bridge string
	var nextIndex int
	if req.IPAM != nil && len(req.IPAM.Config) > 0 {
		cfg := req.IPAM.Config[0]
		subnet = strings.TrimSpace(cfg.Subnet)
		gateway = strings.TrimSpace(cfg.Gateway)
	}
	if subnet != "" {
		ip, ipnet, err := net.ParseCIDR(subnet)
		if err != nil || ip.To4() == nil {
			dockerError(w, http.StatusBadRequest, fmt.Sprintf("неверная подсеть %q", subnet))
			return
		}
		subnet = ipnet.String()
		if gateway == "" {
			first := ip.Mask(ipnet.Mask).To4()
			first[3]++
			gateway = first.String()
		}
		gw := net.ParseIP(gateway).To4()
		if gw == nil || !ipnet.Contains(gw) {
			dockerError(w, http.StatusBadRequest, fmt.Sprintf("шлюз %q не входит в подсеть %q", gateway, subnet))
			return
		}
		for _, existing := range a.networks {
			if existing.Subnet != "" && overlapsSubnet(existing.Subnet, subnet) {
				dockerError(w, http.StatusConflict, fmt.Sprintf("подсеть %s пересекается с сетью %s", subnet, existing.Name))
				return
			}
		}
	}
	if subnet == "" {
		var idx int
		var err error
		subnet, gateway, bridge, idx, err = a.nextGroupSubnetLocked()
		if err != nil {
			dockerError(w, http.StatusConflict, err.Error())
			return
		}
		nextIndex = idx
	}
	if bridge == "" {
		bridge = bridgeNameFromOptions(req.Options)
	}
	if bridge == "" {
		if nextIndex == 0 {
			nextIndex = a.networkNext
			if nextIndex < 1 {
				nextIndex = 1
			}
		}
		bridge = fmt.Sprintf("stg%d", nextIndex)
		for {
			used := false
			for _, existing := range a.networks {
				if existing.Bridge == bridge {
					used = true
					break
				}
			}
			if !used {
				break
			}
			nextIndex++
			bridge = fmt.Sprintf("stg%d", nextIndex)
		}
	}
	spec := &NetworkSpec{
		ID:       randomHex(32),
		Name:     name,
		Driver:   "bridge",
		Subnet:   subnet,
		Gateway:  gateway,
		Bridge:   bridge,
		Internal: req.Internal,
		Created:  time.Now().UTC().Format(time.RFC3339Nano),
		Labels:   req.Labels,
		Options:  req.Options,
	}
	if err := a.setupBridgeForLocked(spec); err != nil {
		dockerError(w, http.StatusInternalServerError, fmt.Sprintf("создание моста %s: %v", bridge, err))
		return
	}
	for _, other := range a.networks {
		if other == nil || other.Driver != "bridge" || other.Bridge == "" {
			continue
		}
		_ = a.ensureDropPairLocked(spec, other)
	}
	a.networks[name] = spec
	a.networkOrder = append(a.networkOrder, name)
	if nextIndex >= a.networkNext {
		a.networkNext = nextIndex + 1
	}
	if err := a.saveNetworksLocked(); err != nil {
		log.Printf("сеть %s: сохранение: %v", name, err)
	}
	a.recordEvent("network", "create", spec.ID, map[string]string{"name": name, "subnet": subnet},
		fmt.Sprintf("сеть %s создана (%s, шлюз %s)", name, subnet, gateway))
	writeJSON(w, http.StatusCreated, map[string]any{"Id": spec.ID, "Warning": ""})
}

func (a *Agent) networkInUseLocked(name string) []string {
	var ids []string
	a.mu.Lock()
	defer a.mu.Unlock()
	for id, mc := range a.containers {
		if canonicalNetworkName(mc.NetMode) == name {
			ids = append(ids, id)
		}
	}
	return ids
}

func (a *Agent) handleRemoveNetwork(w http.ResponseWriter, spec *NetworkSpec) {
	if spec.Name == "bridge" || spec.Name == "host" || spec.Name == "none" {
		dockerError(w, http.StatusForbidden, fmt.Sprintf("сеть %q встроенная и не удаляется", spec.Name))
		return
	}
	a.netMu.Lock()
	defer a.netMu.Unlock()
	if ids := a.networkInUseLocked(spec.Name); len(ids) > 0 {
		dockerError(w, http.StatusConflict,
			fmt.Sprintf("сеть %s используется контейнерами (%s)", spec.Name, strings.Join(shortIDs(ids), ", ")))
		return
	}
	a.removeBridgeLocked(spec)
	delete(a.networks, spec.Name)
	delete(a.networkIPs, spec.Name)
	filtered := a.networkOrder[:0]
	for _, name := range a.networkOrder {
		if name != spec.Name {
			filtered = append(filtered, name)
		}
	}
	a.networkOrder = filtered
	if err := a.saveNetworksLocked(); err != nil {
		log.Printf("сеть %s: сохранение: %v", spec.Name, err)
	}
	a.recordEvent("network", "destroy", spec.ID, map[string]string{"name": spec.Name},
		fmt.Sprintf("сеть %s удалена", spec.Name))
	w.WriteHeader(http.StatusNoContent)
}

func (a *Agent) updateContainerNetworkLabels(mc *managedContainer) {
	if a.client == nil {
		return
	}
	container, err := a.client.LoadContainer(a.ctx, mc.ID)
	if err != nil {
		return
	}
	cfg := mc.toConfig()
	_, _ = container.SetLabels(a.ctx, map[string]string{
		"stead.netmode": mc.NetMode,
		"stead.config":  mustJSON(cfg),
	})
}

func (a *Agent) handleConnectNetwork(w http.ResponseWriter, r *http.Request, spec *NetworkSpec) {
	if spec.Name == "host" || spec.Name == "none" || spec.Driver == "null" {
		dockerError(w, http.StatusBadRequest, fmt.Sprintf("к сети %s подключить контейнер нельзя", spec.Name))
		return
	}
	var req struct {
		Container      string          `json:"Container"`
		EndpointConfig json.RawMessage `json:"EndpointConfig"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		dockerError(w, http.StatusBadRequest, "неверный JSON: "+err.Error())
		return
	}
	mc, err := a.resolveContainer(req.Container)
	if err != nil {
		dockerError(w, dockerStatusForError(err), err.Error())
		return
	}
	if scope := scopeFromContext(r); !scope.admin && !mcInGroup(mc, scope.group) {
		forbidAPI(w, r, scope, fmt.Sprintf("контейнер %s принадлежит другой группе", mc.Name))
		return
	}
	a.mu.Lock()
	running := mc.State == "running"
	previous := canonicalNetworkName(mc.NetMode)
	a.mu.Unlock()
	if previous == spec.Name {
		dockerError(w, http.StatusConflict, fmt.Sprintf("контейнер %s уже в сети %s", mc.Name, spec.Name))
		return
	}
	if previous != "bridge" && previous != "host" && previous != "none" {
		dockerError(w, http.StatusBadRequest,
			fmt.Sprintf("контейнер %s уже в сети %s: поддерживается одна сеть/группа на контейнер", mc.Name, previous))
		return
	}
	if running {
		dockerError(w, http.StatusConflict, "остановите контейнер перед перемещением в другую сеть")
		return
	}
	a.netMu.Lock()
	a.removeContainerIPLocked(mc.ID, "")
	mc.NetMode = spec.Name
	a.mu.Lock()
	mc.NetMode = spec.Name
	a.mu.Unlock()
	a.netMu.Unlock()
	a.updateContainerNetworkLabels(mc)
	a.refreshNetworkHosts(previous)
	a.refreshNetworkHosts(spec.Name)
	w.WriteHeader(http.StatusOK)
}

func (a *Agent) handleDisconnectNetwork(w http.ResponseWriter, r *http.Request, spec *NetworkSpec) {
	if spec.Name == "bridge" || spec.Name == "host" || spec.Name == "none" {
		dockerError(w, http.StatusForbidden, fmt.Sprintf("отключить контейнер от встроенной сети %s нельзя", spec.Name))
		return
	}
	var req struct {
		Container string `json:"Container"`
		Force     bool   `json:"Force"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		dockerError(w, http.StatusBadRequest, "неверный JSON: "+err.Error())
		return
	}
	mc, err := a.resolveContainer(req.Container)
	if err != nil {
		dockerError(w, dockerStatusForError(err), err.Error())
		return
	}
	if scope := scopeFromContext(r); !scope.admin && !mcInGroup(mc, scope.group) {
		forbidAPI(w, r, scope, fmt.Sprintf("контейнер %s принадлежит другой группе", mc.Name))
		return
	}
	a.mu.Lock()
	running := mc.State == "running"
	current := canonicalNetworkName(mc.NetMode)
	a.mu.Unlock()
	if current != spec.Name {
		dockerError(w, http.StatusNotFound, fmt.Sprintf("контейнер %s не подключён к сети %s", mc.Name, spec.Name))
		return
	}
	if running {
		dockerError(w, http.StatusConflict, "остановите контейнер перед отключением от сети")
		return
	}
	fallback := "bridge"
	if a.netMode == "host" {
		fallback = "host"
	}
	a.netMu.Lock()
	a.removeContainerIPLocked(mc.ID, "")
	a.mu.Lock()
	mc.NetMode = fallback
	a.mu.Unlock()
	a.netMu.Unlock()
	a.updateContainerNetworkLabels(mc)
	a.refreshNetworkHosts(spec.Name)
	a.refreshNetworkHosts(fallback)
	w.WriteHeader(http.StatusOK)
}

func minInt(a, b int) int {
	if a < b {
		return a
	}
	return b
}

var _ = netip.Addr{}
