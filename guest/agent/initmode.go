package main

import (
	"errors"
	"os"
	"os/signal"
	"syscall"
)

// initMode сообщает, что этот же бинарник запущен как PID 1 контейнера
// (docker run --init): агент при этом не поднимает сервер, а работает
// инициализатором — пересылает сигналы дочернему процессу и собирает зомби.
func initMode() bool {
	return os.Getenv("STEAD_INIT") == "1"
}

// runAsInit запускает команду контейнера дочерним процессом от PID 1, ждёт её,
// пересылает SIGTERM/SIGINT/SIGQUIT и переподхватывает зомби через wait4(-1).
func runAsInit() int {
	args := os.Args[1:]
	if len(args) > 0 && args[0] == "--" {
		args = args[1:]
	}
	if len(args) == 0 {
		args = []string{"/bin/sh"}
	}
	childEnv := make([]string, 0, len(os.Environ()))
	for _, item := range os.Environ() {
		if len(item) >= len("STEAD_INIT=") && item[:len("STEAD_INIT=")] == "STEAD_INIT=" {
			continue
		}
		childEnv = append(childEnv, item)
	}
	attr := &syscall.ProcAttr{
		Env:   childEnv,
		Files: []uintptr{0, 1, 2},
	}
	pid, err := syscall.ForkExec(args[0], args, attr)
	if err != nil {
		// Пробуем найти программу в PATH, как это делает execvp.
		if resolved, lookErr := lookPath(args[0]); lookErr == nil {
			pid, err = syscall.ForkExec(resolved, args, attr)
		}
	}
	if err != nil {
		_, _ = os.Stderr.WriteString("stead-init: " + err.Error() + "\n")
		return 127
	}

	type exitResult struct {
		status syscall.WaitStatus
		ok     bool
	}
	exited := make(chan exitResult, 1)
	reapedAll := make(chan struct{})
	go func() {
		// PID 1 должен забирать всех потомков: сироты переподвешиваются к нему.
		for {
			var ws syscall.WaitStatus
			wpid, werr := syscall.Wait4(-1, &ws, 0, nil)
			if errors.Is(werr, syscall.EINTR) {
				continue
			}
			if werr != nil {
				close(reapedAll)
				return
			}
			if wpid == pid {
				select {
				case exited <- exitResult{status: ws, ok: true}:
				default:
				}
			}
		}
	}()

	signals := make(chan os.Signal, 16)
	signal.Notify(signals, syscall.SIGHUP, syscall.SIGINT, syscall.SIGQUIT, syscall.SIGTERM,
		syscall.SIGUSR1, syscall.SIGUSR2, syscall.SIGWINCH)
	defer signal.Stop(signals)
	for {
		select {
		case sig := <-signals:
			if unixSig, ok := sig.(syscall.Signal); ok {
				_ = syscall.Kill(pid, unixSig)
			}
		case result := <-exited:
			if !result.ok {
				return 1
			}
			if result.status.Exited() {
				return result.status.ExitStatus()
			}
			if result.status.Signaled() {
				return 128 + int(result.status.Signal())
			}
			return 0
		case <-reapedAll:
			return 1
		}
	}
}

func lookPath(name string) (string, error) {
	if len(name) > 0 && name[0] == '/' {
		return name, nil
	}
	for _, dir := range []string{"/usr/local/sbin", "/usr/local/bin", "/usr/sbin", "/usr/bin", "/sbin", "/bin"} {
		candidate := dir + "/" + name
		if info, err := os.Stat(candidate); err == nil && !info.IsDir() && info.Mode()&0o111 != 0 {
			return candidate, nil
		}
	}
	return "", syscall.ENOENT
}
