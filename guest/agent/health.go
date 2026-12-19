package main

import (
	"bytes"
	"context"
	"fmt"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/containerd/containerd/v2/pkg/cio"
	specs "github.com/opencontainers/runtime-spec/specs-go"
)

type healthLogEntry struct {
	Start    time.Time
	End      time.Time
	ExitCode int
	Output   string
}

type healthState struct {
	Status        string
	FailingStreak int
	Log           []healthLogEntry
}

// applyHealthResult обновляет состояние HEALTHCHECK по результату очередной
// проверки. В начальный период (StartPeriod) неудачи не переводят контейнер в
// unhealthy; успех сразу даёт healthy; после периода retries неудач подряд —
// unhealthy.
func applyHealthResult(state *healthState, exitCode int, output string, start, end time.Time, retries int, inStartPeriod bool) {
	if state == nil {
		return
	}
	if state.Status == "" {
		state.Status = "starting"
	}
	if exitCode == 0 {
		state.Status = "healthy"
		state.FailingStreak = 0
	} else {
		state.FailingStreak++
		if retries < 1 {
			retries = 3
		}
		if !inStartPeriod && state.FailingStreak >= retries {
			state.Status = "unhealthy"
		}
	}
	entry := healthLogEntry{Start: start, End: end, ExitCode: exitCode, Output: output}
	state.Log = append(state.Log, entry)
	if len(state.Log) > 5 {
		state.Log = state.Log[len(state.Log)-5:]
	}
}

func healthcheckArgs(test []string) ([]string, error) {
	if len(test) == 0 {
		return nil, fmt.Errorf("healthcheck: пустая команда")
	}
	switch strings.ToUpper(test[0]) {
	case "CMD":
		if len(test) < 2 {
			return nil, fmt.Errorf("healthcheck CMD: нет команды")
		}
		return append([]string{}, test[1:]...), nil
	case "CMD-SHELL":
		if len(test) != 2 {
			return nil, fmt.Errorf("healthcheck CMD-SHELL: нужна одна команда")
		}
		return []string{"/bin/sh", "-c", test[1]}, nil
	default:
		return nil, fmt.Errorf("healthcheck: неизвестный режим %q", test[0])
	}
}

func (a *Agent) startHealthcheck(mc *managedContainer) {
	a.stopHealthcheck(mc)
	a.mu.Lock()
	hc := mc.Healthcheck
	if hc == nil {
		mc.Health = nil
		a.mu.Unlock()
		return
	}
	copyHC := *hc
	copyHC.Test = append([]string{}, hc.Test...)
	ctx, cancel := context.WithCancel(a.ctx)
	mc.healthCancel = cancel
	mc.Health = &healthState{Status: "starting"}
	a.mu.Unlock()
	go a.healthLoop(ctx, mc, copyHC)
}

func (a *Agent) stopHealthcheck(mc *managedContainer) {
	a.mu.Lock()
	cancel := mc.healthCancel
	mc.healthCancel = nil
	a.mu.Unlock()
	if cancel != nil {
		cancel()
	}
}

func (a *Agent) healthLoop(ctx context.Context, mc *managedContainer, hc CreateHealthcheck) {
	interval := time.Duration(hc.Interval)
	if interval <= 0 {
		interval = 30 * time.Second
	}
	timeout := time.Duration(hc.Timeout)
	if timeout <= 0 {
		timeout = 30 * time.Second
	}
	startPeriod := time.Duration(hc.StartPeriod)
	startDeadline := time.Now().Add(startPeriod)
	timer := time.NewTimer(interval)
	defer timer.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-timer.C:
		}
		started := time.Now()
		exitCode, output, err := a.runHealthcheckExec(mc, hc.Test, timeout)
		ended := time.Now()
		if ctx.Err() != nil {
			return
		}
		if err != nil {
			exitCode = 1
			if output == "" {
				output = err.Error()
			}
		}
		inStartPeriod := started.Before(startDeadline)
		a.mu.Lock()
		if mc.healthCancel == nil {
			a.mu.Unlock()
			return
		}
		if mc.Health == nil {
			mc.Health = &healthState{Status: "starting"}
		}
		applyHealthResult(mc.Health, exitCode, output, started, ended, hc.Retries, inStartPeriod)
		a.mu.Unlock()
		timer.Reset(interval)
	}
}

type healthOutputBuffer struct {
	mu    sync.Mutex
	buf   bytes.Buffer
	limit int
}

func (b *healthOutputBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.limit == 0 {
		b.limit = 4096
	}
	if b.buf.Len() < b.limit {
		remaining := b.limit - b.buf.Len()
		if len(p) > remaining {
			p = p[:remaining]
		}
		b.buf.Write(p)
	}
	return len(p), nil
}

func (b *healthOutputBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return strings.TrimSpace(b.buf.String())
}

func (a *Agent) runHealthcheckExec(mc *managedContainer, test []string, timeout time.Duration) (int, string, error) {
	args, err := healthcheckArgs(test)
	if err != nil {
		return 1, "", err
	}
	a.mu.Lock()
	state := mc.State
	task := mc.Task
	env := append([]string{}, mc.Env...)
	cwd := mc.WorkingDir
	userSpec := strings.TrimSpace(mc.User)
	a.mu.Unlock()
	if state != "running" || task == nil {
		return 1, "", fmt.Errorf("контейнер не запущен")
	}
	container, err := a.client.LoadContainer(a.ctx, mc.ID)
	if err != nil {
		return 1, "", fmt.Errorf("containerd: %w", err)
	}
	baseSpec, _ := container.Spec(a.ctx)
	var user specs.User
	if baseSpec != nil && baseSpec.Process != nil {
		user = baseSpec.Process.User
	}
	cwd = execCwd("", cwd, baseSpec)
	if userSpec != "" {
		if parts := strings.SplitN(userSpec, ":", 2); len(parts) > 0 {
			if uid, uerr := strconv.ParseUint(parts[0], 10, 32); uerr == nil {
				user.UID = uint32(uid)
				if len(parts) > 1 {
					if gid, gerr := strconv.ParseUint(parts[1], 10, 32); gerr == nil {
						user.GID = uint32(gid)
					}
				}
				user.AdditionalGids = nil
			}
		}
	}
	procSpec := &specs.Process{
		Args:         args,
		Env:          env,
		Cwd:          cwd,
		Terminal:     false,
		User:         user,
		Capabilities: baseCapabilities(baseSpec),
	}
	output := &healthOutputBuffer{limit: 4096}
	ioCreate := cio.NewCreator(cio.WithStreams(nil, output, output), cio.WithFIFODir("/run/containerd/fifo"))
	execID := "hc-" + randomHex(8)
	process, err := task.Exec(a.ctx, execID, procSpec, ioCreate)
	if err != nil {
		return 1, output.String(), fmt.Errorf("healthcheck exec: %w", err)
	}
	statusC, err := process.Wait(a.ctx)
	if err != nil {
		_, _ = process.Delete(a.ctx)
		return 1, output.String(), fmt.Errorf("healthcheck wait: %w", err)
	}
	if err := process.Start(a.ctx); err != nil {
		_, _ = process.Delete(a.ctx)
		return 1, output.String(), fmt.Errorf("healthcheck start: %w", err)
	}
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	for {
		select {
		case status := <-statusC:
			exitCode := 0
			if code, _, serr := status.Result(); serr == nil {
				exitCode = int(code)
			}
			_, _ = process.Delete(a.ctx)
			return exitCode, output.String(), nil
		case <-timer.C:
			_ = process.Kill(a.ctx, syscall.SIGKILL)
			select {
			case <-statusC:
			case <-time.After(2 * time.Second):
			}
			_, _ = process.Delete(a.ctx)
			return 124, output.String(), fmt.Errorf("healthcheck не уложился в %s", timeout)
		case <-a.ctx.Done():
			_ = process.Kill(a.ctx, syscall.SIGKILL)
			_, _ = process.Delete(a.ctx)
			return 1, output.String(), fmt.Errorf("агент остановлен")
		}
	}
}
