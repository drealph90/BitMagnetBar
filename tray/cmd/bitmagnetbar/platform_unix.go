//go:build !windows

package main

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

func binaryExt() string {
	return ""
}

func sharedLibExt() string {
	return ".so"
}

func defaultDataDir() string {
	if env := strings.TrimSpace(os.Getenv("BITMAGNETBAR_DATA_DIR")); env != "" {
		return env
	}
	if xdg := strings.TrimSpace(os.Getenv("XDG_DATA_HOME")); xdg != "" {
		return filepath.Join(xdg, "BitMagnetBar")
	}
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		return filepath.Join(os.TempDir(), "BitMagnetBar")
	}
	return filepath.Join(home, ".local", "share", "BitMagnetBar")
}

func acquireSingleInstanceLock(dataDir string) (func(), error) {
	if err := os.MkdirAll(dataDir, 0o700); err != nil {
		return nil, err
	}
	lockPath := filepath.Join(dataDir, "bitmagnetbar.lock")
	f, err := os.OpenFile(lockPath, os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return nil, err
	}
	if err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		_ = f.Close()
		return nil, errAlreadyRunning
	}
	return func() {
		_ = syscall.Flock(int(f.Fd()), syscall.LOCK_UN)
		_ = f.Close()
	}, nil
}

func openBrowser(rawURL string) error {
	cmd := exec.Command("xdg-open", rawURL)
	if err := cmd.Start(); err != nil {
		return err
	}
	go func() { _ = cmd.Wait() }()
	return nil
}

func openFolder(dir string) error {
	cmd := exec.Command("xdg-open", dir)
	if err := cmd.Start(); err != nil {
		return err
	}
	go func() { _ = cmd.Wait() }()
	return nil
}

func cleanChildEnv(pgRoot string) []string {
	pgBin := filepath.Join(pgRoot, "bin")
	pgLib := filepath.Join(pgRoot, "lib")
	pgPkgLib := filepath.Join(pgLib, "postgresql")

	home, _ := os.UserHomeDir()
	user := os.Getenv("USER")
	if user == "" {
		user = "bitmagnet"
	}

	env := []string{
		fmt.Sprintf("PATH=%s:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin", pgBin),
		fmt.Sprintf("LD_LIBRARY_PATH=%s:%s", pgLib, pgPkgLib),
		fmt.Sprintf("HOME=%s", home),
		fmt.Sprintf("USER=%s", user),
		"LANG=en_US.UTF-8",
		"LC_ALL=C",
	}
	if tz := os.Getenv("TZ"); tz != "" {
		env = append(env, "TZ="+tz)
	}
	return env
}

func configureCommand(cmd *exec.Cmd) {
	cmd.SysProcAttr = &syscall.SysProcAttr{
		Setpgid: true,
	}
}

func terminateProcessGracefully(cmd *exec.Cmd, waitDone <-chan error, logFn func(string)) {
	if cmd == nil || cmd.Process == nil {
		return
	}
	pid := cmd.Process.Pid
	logFn(fmt.Sprintf("Sending SIGTERM to bitmagnet (pid %d)...", pid))
	_ = syscall.Kill(pid, syscall.SIGTERM)

	select {
	case <-waitDone:
		return
	case <-time.After(8 * time.Second):
		logFn("bitmagnet did not exit in time; sending SIGKILL...")
		_ = syscall.Kill(pid, syscall.SIGKILL)
		<-waitDone
	}
}

func postgresSocketArgs(dataDir string) ([]string, error) {
	sockDir := filepath.Join(os.TempDir(), fmt.Sprintf("bmb-pg-%d", os.Getuid()))
	if err := os.MkdirAll(sockDir, 0o700); err != nil {
		return nil, err
	}
	_ = os.Chmod(sockDir, 0o700)
	return []string{"-k", sockDir}, nil
}

func postgresConfTuning() string {
	return `
# BitMagnetBar embedded configuration
shared_memory_type = mmap
dynamic_shared_memory_type = posix
shared_buffers = 256MB
work_mem = 16MB
maintenance_work_mem = 128MB
max_connections = 50
wal_level = minimal
max_wal_senders = 0
logging_collector = off
`
}
