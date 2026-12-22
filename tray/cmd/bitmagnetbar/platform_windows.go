//go:build windows

package main

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"golang.org/x/sys/windows"
)

func binaryExt() string {
	return ".exe"
}

func sharedLibExt() string {
	return ".dll"
}

func defaultDataDir() string {
	if env := strings.TrimSpace(os.Getenv("BITMAGNETBAR_DATA_DIR")); env != "" {
		return env
	}
	if local := strings.TrimSpace(os.Getenv("LOCALAPPDATA")); local != "" {
		return filepath.Join(local, "BitMagnetBar")
	}
	cfg, err := os.UserConfigDir()
	if err != nil || cfg == "" {
		return filepath.Join(os.TempDir(), "BitMagnetBar")
	}
	return filepath.Join(cfg, "BitMagnetBar")
}

func acquireSingleInstanceLock(dataDir string) (func(), error) {
	if err := os.MkdirAll(dataDir, 0o700); err != nil {
		return nil, err
	}
	name, err := windows.UTF16PtrFromString("Local\\BitMagnetBarSingleInstance")
	if err != nil {
		return nil, err
	}
	handle, err := windows.CreateMutex(nil, false, name)
	if handle != 0 && errors.Is(err, windows.ERROR_ALREADY_EXISTS) {
		_ = windows.CloseHandle(handle)
		return nil, errAlreadyRunning
	}
	if err != nil && handle == 0 {
		return nil, err
	}
	return func() {
		_ = windows.CloseHandle(handle)
	}, nil
}

func openBrowser(rawURL string) error {
	cmd := exec.Command("rundll32.exe", "url.dll,FileProtocolHandler", rawURL)
	configureCommand(cmd)
	if err := cmd.Start(); err != nil {
		return err
	}
	go func() { _ = cmd.Wait() }()
	return nil
}

func openFolder(dir string) error {
	cmd := exec.Command("explorer.exe", filepath.Clean(dir))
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
	sysRoot := os.Getenv("SystemRoot")
	if sysRoot == "" {
		sysRoot = `C:\Windows`
	}

	env := []string{
		fmt.Sprintf("PATH=%s;%s;%s;%s\\System32;%s", pgBin, pgLib, pgPkgLib, sysRoot, sysRoot),
		fmt.Sprintf("SystemRoot=%s", sysRoot),
		"LANG=en_US.UTF-8",
		"LC_ALL=C",
	}
	for _, k := range []string{"ComSpec", "TEMP", "TMP", "USERPROFILE", "LOCALAPPDATA", "APPDATA", "TZ"} {
		if v := os.Getenv(k); v != "" {
			env = append(env, k+"="+v)
		}
	}
	return env
}

func configureCommand(cmd *exec.Cmd) {
	cmd.SysProcAttr = &windows.SysProcAttr{
		CreationFlags: windows.CREATE_NO_WINDOW | windows.CREATE_NEW_PROCESS_GROUP,
		HideWindow:    true,
	}
}

func terminateProcessGracefully(cmd *exec.Cmd, waitDone <-chan error, logFn func(string)) {
	if cmd == nil || cmd.Process == nil {
		return
	}
	pid := cmd.Process.Pid
	logFn(fmt.Sprintf("Stopping bitmagnet (pid %d)...", pid))
	if err := windows.GenerateConsoleCtrlEvent(windows.CTRL_BREAK_EVENT, uint32(pid)); err == nil {
		select {
		case <-waitDone:
			return
		case <-time.After(5 * time.Second):
		}
	}
	_ = cmd.Process.Kill()
	<-waitDone
}

func postgresSocketArgs(dataDir string) ([]string, error) {
	return nil, nil
}

func postgresConfTuning() string {
	return `
# BitMagnetBar embedded configuration
dynamic_shared_memory_type = windows
shared_buffers = 256MB
work_mem = 16MB
maintenance_work_mem = 128MB
max_connections = 50
wal_level = minimal
max_wal_senders = 0
logging_collector = off
`
}
