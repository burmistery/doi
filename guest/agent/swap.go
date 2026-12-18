package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
)

// planSwapSizeMB выбирает размер swap-файла: не больше запрошенного и не
// больше, чем позволяет свободное место на data.img (оставляем 512 МБ).
// 0 — swap не включаем (места не хватает или запрошено 0).
func planSwapSizeMB(requestedMB int, freeBytes uint64) int {
	if requestedMB <= 0 {
		return 0
	}
	limit := requestedMB
	if maxBytes := int64(freeBytes) - (512 << 20); maxBytes > 0 {
		bySpace := int(maxBytes / (1 << 20))
		if bySpace < limit {
			limit = bySpace
		}
	} else {
		return 0
	}
	// Кратно 128 МБ: меньше файла — меньше мусора на диске.
	limit = (limit / 128) * 128
	if limit < 128 {
		return 0
	}
	if limit > 8192 {
		limit = 8192
	}
	return limit
}

func swapActive(path string) bool {
	data, err := os.ReadFile("/proc/swaps")
	if err != nil {
		return false
	}
	for _, line := range strings.Split(string(data), "\n") {
		fields := strings.Fields(line)
		if len(fields) > 0 && fields[0] == path {
			return true
		}
	}
	return false
}

func freeBytesAt(path string) uint64 {
	var stat syscall.Statfs_t
	if err := syscall.Statfs(path, &stat); err != nil {
		return 0
	}
	return uint64(stat.Bavail) * uint64(stat.Bsize)
}

func runSwapTool(name string, args ...string) error {
	path, err := exec.LookPath(name)
	if err != nil {
		return fmt.Errorf("%s не найден: %w", name, err)
	}
	cmd := exec.Command(path, args...)
	output, err := cmd.CombinedOutput()
	if err != nil {
		text := strings.TrimSpace(string(output))
		if text == "" {
			return fmt.Errorf("%s: %w", name, err)
		}
		return fmt.Errorf("%s: %w: %s", name, err, text)
	}
	return nil
}

func allocateFile(path string, bytes int64) error {
	// fallocate на ext4 выделяет блоки сразу; если его нет — пишем нулями.
	if err := runSwapTool("fallocate", "-l", strconv.FormatInt(bytes, 10), path); err == nil {
		return nil
	}
	file, err := os.OpenFile(path, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o600)
	if err != nil {
		return err
	}
	defer file.Close()
	buf := make([]byte, 1<<20)
	remaining := bytes
	for remaining > 0 {
		chunk := int64(len(buf))
		if remaining < chunk {
			chunk = remaining
		}
		if _, err := file.Write(buf[:chunk]); err != nil {
			return err
		}
		remaining -= chunk
	}
	return file.Sync()
}

// ensureSwap поднимает swap-файл на data.img. Вызывается в фоне при старте
// агента: ошибка не должна валить Docker API, только журнал/консоль.
func ensureSwap() {
	requested := configGuestSwapMB
	if requested <= 0 {
		log.Printf("swap: отключён (guest.swapMB=%d)", requested)
		return
	}
	path := filepath.Join(stateDir, "swapfile")
	if swapActive(path) {
		if info, err := os.Stat(path); err == nil {
			log.Printf("swap: уже активен %d МБ на %s", info.Size()>>20, path)
		}
		return
	}
	if err := os.MkdirAll(stateDir, 0o755); err != nil {
		say("swap: каталог состояния: %v", err)
		return
	}
	targetMB := planSwapSizeMB(requested, freeBytesAt(stateDir))
	if targetMB <= 0 {
		say("swap: не включён — на data.img не хватает места (запрошено %d МБ)", requested)
		log.Printf("swap: пропущен, запрошено %d МБ", requested)
		return
	}
	targetBytes := int64(targetMB) << 20
	if info, err := os.Stat(path); err == nil && info.Size() != targetBytes {
		if swapActive(path) {
			_ = runSwapTool("swapoff", path)
		}
		if err := os.Remove(path); err != nil {
			say("swap: не удалось удалить старый swap-файл: %v", err)
			return
		}
	}
	if _, statErr := os.Stat(path); errors.Is(statErr, os.ErrNotExist) {
		if err := allocateFile(path, targetBytes); err != nil {
			say("swap: файл %d МБ не создан: %v", targetMB, err)
			return
		}
	}
	_ = os.Chmod(path, 0o600)
	if err := runSwapTool("mkswap", path); err != nil {
		say("swap: mkswap не сработал: %v", err)
		return
	}
	if err := runSwapTool("swapon", path); err != nil {
		say("swap: swapon не сработал: %v", err)
		return
	}
	say("swap: включён %d МБ (%s, запрошено %d МБ)", targetMB, path, requested)
	log.Printf("swap: включён %d МБ на %s", targetMB, path)
}

// handleGuestResize расширяет файловую систему диска данных после того, как
// iPhone увеличил data.img: resize2fs /dev/vdb и отчёт о новом размере.
func (a *Agent) handleGuestResize(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		dockerError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	device := configGuestDataDevice
	resizeOutput := ""
	resizeErr := ""
	if err := runSwapTool("resize2fs", device); err != nil {
		resizeErr = err.Error()
		log.Printf("resize2fs %s: %v", device, err)
	} else {
		resizeOutput = "ok"
	}
	deviceBytes := int64(0)
	blockName := filepath.Base(device)
	if data, err := os.ReadFile(filepath.Join("/sys/class/block", blockName, "size")); err == nil {
		if sectors, perr := strconv.ParseInt(strings.TrimSpace(string(data)), 10, 64); perr == nil {
			deviceBytes = sectors * 512
		}
	}
	var stat syscall.Statfs_t
	fsBytes := int64(0)
	if err := syscall.Statfs(stateDir, &stat); err == nil {
		fsBytes = int64(stat.Blocks) * int64(stat.Bsize)
	}
	payload := map[string]any{
		"device":      device,
		"deviceBytes": deviceBytes,
		"fsBytes":     fsBytes,
		"resized":     resizeErr == "",
		"output":      resizeOutput,
	}
	if resizeErr != "" {
		payload["error"] = resizeErr
	}
	w.Header().Set("Content-Type", "application/json")
	if resizeErr != "" && deviceBytes == 0 {
		w.WriteHeader(http.StatusInternalServerError)
	} else {
		w.WriteHeader(http.StatusOK)
	}
	_ = json.NewEncoder(w).Encode(payload)
}
