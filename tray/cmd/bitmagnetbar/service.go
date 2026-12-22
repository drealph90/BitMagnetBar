package main

import (
	"bytes"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math/big"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

var errAlreadyRunning = errors.New("another instance of BitMagnetBar is already running")

type ServiceKind int

const (
	KindStopped ServiceKind = iota
	KindStarting
	KindRunning
	KindStopping
	KindError
)

type ServiceState struct {
	Kind    ServiceKind
	Phase   string
	Message string
}

func (s ServiceState) CanStart() bool {
	return s.Kind == KindStopped || s.Kind == KindError
}

func (s ServiceState) CanStop() bool {
	return s.Kind == KindRunning || s.Kind == KindStarting
}

type ServiceMetrics struct {
	WebURL          string
	DHTPort         uint16
	PostgresPort    uint16
	IndexedTorrents *int
	IndexedEstimate bool
	DHTStatus       string
	PostgresStatus  string
}

type bundledPaths struct {
	appRoot       string
	bitmagnetBin  string
	pgRoot        string
	pgBinDir      string
	pgShareDir    string
	pgPkgLibDir   string
}

type ServiceManager struct {
	dataDir string

	stateMu sync.RWMutex
	state   ServiceState
	metrics ServiceMetrics

	workCh chan func()

	bitmagnetCmd  *exec.Cmd
	bitmagnetWait <-chan error
	bitmagnetLog  *os.File
	serviceLogMu  sync.Mutex
	serviceLog    *os.File

	stopMetricsCh chan struct{}
	stopRequested atomic.Bool
	shuttingDown  atomic.Bool

	OnStateChange func(ServiceState, ServiceMetrics)
}

func NewServiceManager(dataDir string) *ServiceManager {
	if dataDir == "" {
		dataDir = defaultDataDir()
	}
	sm := &ServiceManager{
		dataDir: dataDir,
		state:   ServiceState{Kind: KindStopped},
		metrics: ServiceMetrics{DHTPort: 3334, PostgresPort: 55432},
		workCh:  make(chan func(), 64),
	}
	go sm.workLoop()
	return sm
}

func (sm *ServiceManager) workLoop() {
	for fn := range sm.workCh {
		fn()
	}
}

func (sm *ServiceManager) DataDir() string {
	return sm.dataDir
}

func (sm *ServiceManager) LogsDir() string {
	return filepath.Join(sm.dataDir, "logs")
}

func (sm *ServiceManager) pgDataDir() string {
	return filepath.Join(sm.dataDir, "pgdata")
}

func (sm *ServiceManager) xdgConfigDir() string {
	return filepath.Join(sm.dataDir, "xdg", "config")
}

func (sm *ServiceManager) xdgDataDir() string {
	return filepath.Join(sm.dataDir, "xdg", "data")
}

func (sm *ServiceManager) credentialsFile() string {
	return filepath.Join(sm.dataDir, "db-credentials")
}

func (sm *ServiceManager) serviceLogPath() string {
	return filepath.Join(sm.LogsDir(), "service.log")
}

func (sm *ServiceManager) postgresLogPath() string {
	return filepath.Join(sm.LogsDir(), "postgres.log")
}

func (sm *ServiceManager) bitmagnetLogPath() string {
	return filepath.Join(sm.LogsDir(), "bitmagnet.log")
}

func (sm *ServiceManager) CurrentState() ServiceState {
	sm.stateMu.RLock()
	defer sm.stateMu.RUnlock()
	return sm.state
}

func (sm *ServiceManager) CurrentMetrics() ServiceMetrics {
	sm.stateMu.RLock()
	defer sm.stateMu.RUnlock()
	return sm.metrics
}

func (sm *ServiceManager) setState(state ServiceState, metrics *ServiceMetrics) {
	sm.stateMu.Lock()
	sm.state = state
	if metrics != nil {
		sm.metrics = *metrics
	}
	snapState := sm.state
	snapMetrics := sm.metrics
	cb := sm.OnStateChange
	sm.stateMu.Unlock()

	if cb != nil {
		cb(snapState, snapMetrics)
	}
}

func (sm *ServiceManager) updateMetrics(mutate func(*ServiceMetrics)) {
	sm.stateMu.Lock()
	mutate(&sm.metrics)
	snapState := sm.state
	snapMetrics := sm.metrics
	cb := sm.OnStateChange
	sm.stateMu.Unlock()

	if cb != nil {
		cb(snapState, snapMetrics)
	}
}

func (sm *ServiceManager) Start() {
	sm.workCh <- func() {
		sm.performStart()
	}
}

func (sm *ServiceManager) Stop(done func()) {
	sm.stopRequested.Store(true)
	sm.workCh <- func() {
		sm.performStop()
		if done != nil {
			done()
		}
	}
}

func (sm *ServiceManager) ShutdownForAppExit() {
	sm.shuttingDown.Store(true)
	sm.stopRequested.Store(true)
	ch := make(chan struct{})
	sm.workCh <- func() {
		sm.performStop()
		close(ch)
	}
	<-ch
}

func (sm *ServiceManager) RefreshMetricsNow() {
	sm.workCh <- func() {
		sm.pollLiveMetrics()
	}
}

func (sm *ServiceManager) ensureDirectories() error {
	for _, dir := range []string{sm.dataDir, sm.LogsDir(), sm.xdgConfigDir(), sm.xdgDataDir()} {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			return err
		}
	}
	return nil
}

func (sm *ServiceManager) logService(msg string) {
	sm.serviceLogMu.Lock()
	defer sm.serviceLogMu.Unlock()

	line := fmt.Sprintf("[%s] %s\n", time.Now().UTC().Format(time.RFC3339), msg)
	if err := sm.ensureDirectories(); err != nil {
		return
	}
	if sm.serviceLog == nil {
		rotateLogIfNeeded(sm.serviceLogPath(), 5*1024*1024)
		f, err := os.OpenFile(sm.serviceLogPath(), os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
		if err != nil {
			return
		}
		sm.serviceLog = f
	}
	_, _ = sm.serviceLog.WriteString(line)
}

func rotateLogIfNeeded(path string, maxBytes int64) {
	info, err := os.Stat(path)
	if err != nil || info.Size() <= maxBytes {
		return
	}
	backup := path + ".1"
	_ = os.Remove(backup)
	_ = os.Rename(path, backup)
}

func resolveBundledPaths() (*bundledPaths, error) {
	exePath, err := os.Executable()
	if err != nil {
		return nil, fmt.Errorf("cannot locate executable: %w", err)
	}
	if real, err := filepath.EvalSymlinks(exePath); err == nil {
		exePath = real
	}
	exeDir := filepath.Dir(exePath)

	candidates := []string{
		exeDir,
		filepath.Dir(exeDir),
	}

	var root string
	for _, c := range candidates {
		bm := filepath.Join(c, "bin", "bitmagnet"+binaryExt())
		pg := filepath.Join(c, "postgres", "bin", "postgres"+binaryExt())
		if isExecutable(bm) && isExecutable(pg) {
			root = c
			break
		}
	}
	if root == "" {
		return nil, fmt.Errorf("missing bundled bitmagnet/postgres binaries relative to %s", exeDir)
	}

	pgRoot := filepath.Join(root, "postgres")
	pgBin := filepath.Join(pgRoot, "bin")
	for _, binName := range []string{"initdb", "pg_ctl", "postgres", "pg_isready", "psql"} {
		p := filepath.Join(pgBin, binName+binaryExt())
		if !isExecutable(p) {
			return nil, fmt.Errorf("missing bundled component: %s", p)
		}
	}

	var shareDir string
	for _, cand := range []string{
		filepath.Join(pgRoot, "share", "postgresql"),
		filepath.Join(pgRoot, "share"),
	} {
		if fileExists(filepath.Join(cand, "postgres.bki")) {
			shareDir = cand
			break
		}
	}
	if shareDir == "" {
		return nil, fmt.Errorf("missing PostgreSQL share directory (postgres.bki) under %s", pgRoot)
	}

	var pkgLibDir string
	for _, cand := range []string{
		filepath.Join(pgRoot, "lib", "postgresql"),
		filepath.Join(pgRoot, "lib"),
	} {
		if fileExists(filepath.Join(cand, "pg_trgm"+sharedLibExt())) &&
			fileExists(filepath.Join(cand, "btree_gin"+sharedLibExt())) {
			pkgLibDir = cand
			break
		}
	}
	if pkgLibDir == "" {
		return nil, fmt.Errorf("missing PostgreSQL extensions (pg_trgm / btree_gin) under %s", pgRoot)
	}

	return &bundledPaths{
		appRoot:      root,
		bitmagnetBin: filepath.Join(root, "bin", "bitmagnet"+binaryExt()),
		pgRoot:       pgRoot,
		pgBinDir:     pgBin,
		pgShareDir:   shareDir,
		pgPkgLibDir:  pkgLibDir,
	}, nil
}

func isExecutable(path string) bool {
	info, err := os.Stat(path)
	if err != nil || info.IsDir() {
		return false
	}
	if binaryExt() == ".exe" {
		return true
	}
	return info.Mode()&0o111 != 0
}

func fileExists(path string) bool {
	info, err := os.Stat(path)
	return err == nil && !info.IsDir()
}

func (sm *ServiceManager) performStart() {
	if !sm.CurrentState().CanStart() {
		return
	}

	sm.stopRequested.Store(false)
	metrics := ServiceMetrics{DHTPort: 3334, PostgresPort: 55432}

	fail := func(err error) {
		msg := err.Error()
		sm.logService("Start failed: " + msg)
		sm.cleanupProcesses(nil)
		if sm.stopRequested.Load() {
			sm.setState(ServiceState{Kind: KindStopped}, &ServiceMetrics{DHTPort: 3334, PostgresPort: 55432})
		} else {
			sm.setState(ServiceState{Kind: KindError, Message: msg}, &ServiceMetrics{DHTPort: 3334, PostgresPort: 55432})
		}
	}

	if err := sm.ensureDirectories(); err != nil {
		fail(err)
		return
	}
	paths, err := resolveBundledPaths()
	if err != nil {
		fail(err)
		return
	}

	rotateLogIfNeeded(sm.postgresLogPath(), 15*1024*1024)
	rotateLogIfNeeded(sm.bitmagnetLogPath(), 25*1024*1024)

	sm.logService("Starting BitMagnetBar service...")
	sm.setState(ServiceState{Kind: KindStarting, Phase: "Preparing PostgreSQL database…"}, &metrics)

	sm.stopOrphanedPostgresIfRunning(paths)

	dbPassword, err := sm.preparePostgresClusterIfNeeded(paths)
	if err != nil {
		fail(err)
		return
	}

	pgPort := chooseAvailableTCPPort(55432, "127.0.0.1", nil)
	metrics.PostgresPort = pgPort

	sm.setState(ServiceState{Kind: KindStarting, Phase: "Starting PostgreSQL 16…"}, &metrics)
	if err := sm.startPostgres(paths, pgPort); err != nil {
		fail(err)
		return
	}
	if err := sm.ensureBitmagnetDatabase(paths, pgPort, dbPassword); err != nil {
		fail(err)
		return
	}

	dhtPort := chooseAvailableDualPort(3334)
	httpPort := chooseAvailableTCPPort(3333, "127.0.0.1", map[uint16]bool{dhtPort: true})
	metrics.DHTPort = dhtPort
	metrics.WebURL = fmt.Sprintf("http://127.0.0.1:%d", httpPort)

	if sm.stopRequested.Load() {
		sm.performStopWithPaths(paths)
		return
	}

	sm.setState(ServiceState{Kind: KindStarting, Phase: "Starting BitMagnet DHT crawler…"}, &metrics)
	waitDone, err := sm.launchBitmagnet(paths, pgPort, dbPassword, httpPort, dhtPort)
	if err != nil {
		fail(err)
		return
	}

	if err := sm.waitForBitmagnetReady(httpPort, waitDone, 45*time.Second); err != nil {
		fail(err)
		return
	}

	if sm.stopRequested.Load() {
		sm.performStopWithPaths(paths)
		return
	}

	sm.setState(ServiceState{Kind: KindRunning}, &metrics)
	sm.logService(fmt.Sprintf("Service running (Web UI: http://127.0.0.1:%d, DHT: %d, PG: %d)", httpPort, dhtPort, pgPort))
	sm.startMetricsTimer()
	sm.pollLiveMetrics()
}

func (sm *ServiceManager) performStop() {
	paths, _ := resolveBundledPaths()
	sm.performStopWithPaths(paths)
}

func (sm *ServiceManager) performStopWithPaths(paths *bundledPaths) {
	state := sm.CurrentState()
	if state.Kind == KindStopped {
		return
	}
	if state.Kind == KindError {
		sm.cleanupProcesses(paths)
		sm.setState(ServiceState{Kind: KindStopped}, &ServiceMetrics{DHTPort: 3334, PostgresPort: 55432})
		return
	}

	sm.stopRequested.Store(true)
	sm.stopMetricsTimer()
	sm.setState(ServiceState{Kind: KindStopping, Phase: "Stopping BitMagnet crawler…"}, nil)
	sm.logService("Stopping BitMagnetBar service...")

	sm.terminateBitmagnet()

	sm.setState(ServiceState{Kind: KindStopping, Phase: "Stopping PostgreSQL…"}, nil)
	sm.stopPostgresGracefully(paths)

	sm.setState(ServiceState{Kind: KindStopped}, &ServiceMetrics{DHTPort: 3334, PostgresPort: 55432})
	sm.logService("Service stopped.")
}

func (sm *ServiceManager) cleanupProcesses(paths *bundledPaths) {
	sm.stopMetricsTimer()
	sm.terminateBitmagnet()
	if paths == nil {
		paths, _ = resolveBundledPaths()
	}
	sm.stopPostgresGracefully(paths)
}

func (sm *ServiceManager) runSync(paths *bundledPaths, exe string, args []string, extraEnv ...string) (int, string, string) {
	cmd := exec.Command(exe, args...)
	configureCommand(cmd)
	env := cleanChildEnv(paths.pgRoot)
	env = append(env, extraEnv...)
	cmd.Env = env

	var outBuf, errBuf bytes.Buffer
	cmd.Stdout = &outBuf
	cmd.Stderr = &errBuf

	if err := cmd.Run(); err != nil {
		var exitErr *exec.ExitError
		if errors.As(err, &exitErr) {
			return exitErr.ExitCode(), outBuf.String(), errBuf.String()
		}
		return -1, outBuf.String(), err.Error()
	}
	return 0, outBuf.String(), errBuf.String()
}

func (sm *ServiceManager) stopOrphanedPostgresIfRunning(paths *bundledPaths) {
	pidFile := filepath.Join(sm.pgDataDir(), "postmaster.pid")
	if !fileExists(pidFile) {
		return
	}
	pgCtl := filepath.Join(paths.pgBinDir, "pg_ctl"+binaryExt())
	code, _, _ := sm.runSync(paths, pgCtl, []string{"-D", sm.pgDataDir(), "status"})
	if code == 0 {
		sm.logService("Found running PostgreSQL instance for pgdata; stopping cleanly before restart.")
		_, _, _ = sm.runSync(paths, pgCtl, []string{"-D", sm.pgDataDir(), "-m", "fast", "-t", "15", "stop"})
	}
}

func (sm *ServiceManager) preparePostgresClusterIfNeeded(paths *bundledPaths) (string, error) {
	pgVersionFile := filepath.Join(sm.pgDataDir(), "PG_VERSION")
	if fileExists(pgVersionFile) {
		data, err := os.ReadFile(sm.credentialsFile())
		if err == nil {
			pw := strings.TrimSpace(string(data))
			if pw != "" {
				return pw, nil
			}
		}
		return "", fmt.Errorf("PostgreSQL data directory exists at %s, but db-credentials is missing", sm.pgDataDir())
	}

	_ = os.RemoveAll(sm.pgDataDir())

	password, err := generateRandomPassword(32)
	if err != nil {
		return "", err
	}
	if err := os.WriteFile(sm.credentialsFile(), []byte(password), 0o600); err != nil {
		return "", err
	}

	pwFile := filepath.Join(sm.dataDir, fmt.Sprintf(".initdb_pw_%d", time.Now().UnixNano()))
	if err := os.WriteFile(pwFile, []byte(password), 0o600); err != nil {
		return "", err
	}
	defer func() { _ = os.Remove(pwFile) }()

	sm.logService(fmt.Sprintf("Initializing fresh PostgreSQL 16 cluster at %s...", sm.pgDataDir()))
	initdb := filepath.Join(paths.pgBinDir, "initdb"+binaryExt())
	code, stdout, stderr := sm.runSync(paths, initdb, []string{
		"-D", sm.pgDataDir(),
		"-U", "bitmagnet",
		"--auth=scram-sha-256",
		"--pwfile=" + pwFile,
		"--encoding=UTF8",
		"--locale=C",
		"-L", paths.pgShareDir,
	})
	if code != 0 {
		return "", fmt.Errorf("initdb failed (%d): %s", code, tailJoined(stdout+"\n"+stderr, 8))
	}

	confPath := filepath.Join(sm.pgDataDir(), "postgresql.conf")
	existing, _ := os.ReadFile(confPath)
	if err := os.WriteFile(confPath, append(existing, []byte(postgresConfTuning())...), 0o600); err != nil {
		return "", err
	}
	return password, nil
}

func (sm *ServiceManager) startPostgres(paths *bundledPaths, port uint16) error {
	sockArgs, err := postgresSocketArgs(sm.dataDir)
	if err != nil {
		return err
	}
	optsParts := []string{fmt.Sprintf("-h 127.0.0.1 -p %d", port)}
	for i := 0; i+1 < len(sockArgs); i += 2 {
		optsParts = append(optsParts, fmt.Sprintf("%s %s", sockArgs[i], sockArgs[i+1]))
	}
	pgOptions := strings.Join(optsParts, " ")

	pgCtl := filepath.Join(paths.pgBinDir, "pg_ctl"+binaryExt())
	code, stdout, stderr := sm.runSync(paths, pgCtl, []string{
		"-D", sm.pgDataDir(),
		"-l", sm.postgresLogPath(),
		"-w",
		"-t", "30",
		"-o", pgOptions,
		"start",
	})
	if code != 0 {
		details := readTail(sm.postgresLogPath(), 20)
		if details == "" {
			details = tailJoined(stdout+"\n"+stderr, 8)
		}
		return fmt.Errorf("PostgreSQL failed to start: %s", details)
	}

	pgIsReady := filepath.Join(paths.pgBinDir, "pg_isready"+binaryExt())
	code, stdout, stderr = sm.runSync(paths, pgIsReady, []string{
		"-h", "127.0.0.1",
		"-p", strconv.Itoa(int(port)),
		"-U", "bitmagnet",
		"-t", "5",
	})
	if code != 0 {
		return fmt.Errorf("PostgreSQL is not accepting connections: %s", tailJoined(stdout+"\n"+stderr, 8))
	}
	return nil
}

func (sm *ServiceManager) ensureBitmagnetDatabase(paths *bundledPaths, port uint16, password string) error {
	psql := filepath.Join(paths.pgBinDir, "psql"+binaryExt())
	code, stdout, stderr := sm.runSync(paths, psql, []string{
		"-h", "127.0.0.1",
		"-p", strconv.Itoa(int(port)),
		"-U", "bitmagnet",
		"-d", "postgres",
		"-tAc", "SELECT 1 FROM pg_database WHERE datname = 'bitmagnet';",
	}, "PGPASSWORD="+password)
	if code != 0 {
		return fmt.Errorf("failed to query PostgreSQL databases: %s", tailJoined(stdout+"\n"+stderr, 8))
	}

	if strings.TrimSpace(stdout) != "1" {
		sm.logService("Creating 'bitmagnet' database...")
		code, stdout, stderr = sm.runSync(paths, psql, []string{
			"-h", "127.0.0.1",
			"-p", strconv.Itoa(int(port)),
			"-U", "bitmagnet",
			"-d", "postgres",
			"-v", "ON_ERROR_STOP=1",
			"-c", "CREATE DATABASE bitmagnet OWNER bitmagnet;",
		}, "PGPASSWORD="+password)
		if code != 0 {
			return fmt.Errorf("failed to create database 'bitmagnet': %s", tailJoined(stdout+"\n"+stderr, 8))
		}
	}
	return nil
}

func (sm *ServiceManager) stopPostgresGracefully(paths *bundledPaths) {
	if paths == nil {
		return
	}
	pidFile := filepath.Join(sm.pgDataDir(), "postmaster.pid")
	if !fileExists(pidFile) {
		return
	}
	pgCtl := filepath.Join(paths.pgBinDir, "pg_ctl"+binaryExt())
	code, _, _ := sm.runSync(paths, pgCtl, []string{"-D", sm.pgDataDir(), "-m", "fast", "-t", "15", "stop"})
	if code != 0 {
		statusCode, _, _ := sm.runSync(paths, pgCtl, []string{"-D", sm.pgDataDir(), "status"})
		if statusCode == 0 {
			sm.logService("pg_ctl fast stop failed; trying immediate stop...")
			_, _, _ = sm.runSync(paths, pgCtl, []string{"-D", sm.pgDataDir(), "-m", "immediate", "-t", "10", "stop"})
		}
	}
}

func (sm *ServiceManager) launchBitmagnet(paths *bundledPaths, pgPort uint16, dbPassword string, httpPort, dhtPort uint16) (<-chan error, error) {
	logFile, err := os.OpenFile(sm.bitmagnetLogPath(), os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
	if err != nil {
		return nil, err
	}

	cmd := exec.Command(paths.bitmagnetBin, "worker", "run", "--all")
	configureCommand(cmd)
	cmd.Dir = sm.dataDir
	env := cleanChildEnv(paths.pgRoot)
	env = append(env,
		fmt.Sprintf("POSTGRES_DSN=postgres://bitmagnet:%s@127.0.0.1:%d/bitmagnet?sslmode=disable", dbPassword, pgPort),
		fmt.Sprintf("HTTP_SERVER_LOCAL_ADDRESS=127.0.0.1:%d", httpPort),
		fmt.Sprintf("DHT_SERVER_PORT=%d", dhtPort),
		"XDG_CONFIG_HOME="+sm.xdgConfigDir(),
		"XDG_DATA_HOME="+sm.xdgDataDir(),
		"LOG_LEVEL=info",
	)
	cmd.Env = env
	cmd.Stdout = logFile
	cmd.Stderr = logFile

	if err := cmd.Start(); err != nil {
		_ = logFile.Close()
		return nil, err
	}

	waitDone := make(chan error, 1)
	sm.bitmagnetCmd = cmd
	sm.bitmagnetWait = waitDone
	sm.bitmagnetLog = logFile

	go func() {
		waitErr := cmd.Wait()
		waitDone <- waitErr
		close(waitDone)
		sm.workCh <- func() {
			sm.handleBitmagnetExit(cmd, waitErr)
		}
	}()

	return waitDone, nil
}

func (sm *ServiceManager) waitForBitmagnetReady(httpPort uint16, waitDone <-chan error, timeout time.Duration) error {
	deadline := time.Now().Add(timeout)
	statusURL := fmt.Sprintf("http://127.0.0.1:%d/status", httpPort)
	client := &http.Client{Timeout: 2 * time.Second}

	for time.Now().Before(deadline) {
		if sm.stopRequested.Load() {
			return nil
		}
		select {
		case err := <-waitDone:
			tail := readTail(sm.bitmagnetLogPath(), 15)
			return fmt.Errorf("BitMagnet exited prematurely (%v): %s", err, tail)
		default:
		}

		resp, err := client.Get(statusURL)
		if err == nil {
			_ = resp.Body.Close()
			if resp.StatusCode >= 200 && resp.StatusCode <= 599 {
				return nil
			}
		}
		time.Sleep(250 * time.Millisecond)
	}

	tail := readTail(sm.bitmagnetLogPath(), 15)
	return fmt.Errorf("timed out waiting for BitMagnet HTTP service: %s", tail)
}

func (sm *ServiceManager) handleBitmagnetExit(exitedCmd *exec.Cmd, waitErr error) {
	if sm.bitmagnetCmd != exitedCmd {
		return
	}
	if sm.bitmagnetLog != nil {
		_ = sm.bitmagnetLog.Close()
		sm.bitmagnetLog = nil
	}
	sm.bitmagnetCmd = nil
	sm.bitmagnetWait = nil

	if sm.stopRequested.Load() || sm.shuttingDown.Load() {
		return
	}
	if sm.CurrentState().Kind != KindRunning {
		return
	}

	sm.stopMetricsTimer()
	tail := readTail(sm.bitmagnetLogPath(), 12)
	msg := fmt.Sprintf("BitMagnet exited unexpectedly (%v).", waitErr)
	if tail != "" {
		msg = fmt.Sprintf("BitMagnet exited (%v): %s", waitErr, tail)
	}
	sm.logService(msg)
	paths, _ := resolveBundledPaths()
	sm.stopPostgresGracefully(paths)
	sm.setState(ServiceState{Kind: KindError, Message: msg}, &ServiceMetrics{DHTPort: 3334, PostgresPort: 55432})
}

func (sm *ServiceManager) terminateBitmagnet() {
	cmd := sm.bitmagnetCmd
	waitDone := sm.bitmagnetWait
	if cmd != nil && waitDone != nil {
		terminateProcessGracefully(cmd, waitDone, sm.logService)
	}
	sm.bitmagnetCmd = nil
	sm.bitmagnetWait = nil
	if sm.bitmagnetLog != nil {
		_ = sm.bitmagnetLog.Close()
		sm.bitmagnetLog = nil
	}
}

func (sm *ServiceManager) startMetricsTimer() {
	sm.stopMetricsTimer()
	stopCh := make(chan struct{})
	sm.stopMetricsCh = stopCh

	go func() {
		ticker := time.NewTicker(5 * time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-stopCh:
				return
			case <-ticker.C:
				sm.workCh <- func() {
					sm.pollLiveMetrics()
				}
			}
		}
	}()
}

func (sm *ServiceManager) stopMetricsTimer() {
	if sm.stopMetricsCh != nil {
		close(sm.stopMetricsCh)
		sm.stopMetricsCh = nil
	}
}

func (sm *ServiceManager) pollLiveMetrics() {
	if sm.CurrentState().Kind != KindRunning {
		return
	}
	webURL := sm.CurrentMetrics().WebURL
	if webURL == "" {
		return
	}

	const query = `{"query":"{ health { status checks { key status } } torrentContent { search(input: { limit: 0, totalCount: true, cached: true }) { totalCount totalCountIsEstimate } } }"}`
	client := &http.Client{Timeout: 2500 * time.Millisecond}
	resp, err := client.Post(webURL+"/graphql", "application/json", strings.NewReader(query))
	if err != nil {
		return
	}
	defer func() { _ = resp.Body.Close() }()

	body, err := io.ReadAll(io.LimitReader(resp.Body, 256*1024))
	if err != nil {
		return
	}

	var parsed struct {
		Data struct {
			Health struct {
				Checks []struct {
					Key    string `json:"key"`
					Status string `json:"status"`
				} `json:"checks"`
			} `json:"health"`
			TorrentContent struct {
				Search struct {
					TotalCount           *int `json:"totalCount"`
					TotalCountIsEstimate bool `json:"totalCountIsEstimate"`
				} `json:"search"`
			} `json:"torrentContent"`
		} `json:"data"`
	}
	if err := json.Unmarshal(body, &parsed); err != nil {
		return
	}
	if sm.CurrentState().Kind != KindRunning {
		return
	}

	sm.updateMetrics(func(m *ServiceMetrics) {
		if parsed.Data.TorrentContent.Search.TotalCount != nil {
			val := *parsed.Data.TorrentContent.Search.TotalCount
			m.IndexedTorrents = &val
			m.IndexedEstimate = parsed.Data.TorrentContent.Search.TotalCountIsEstimate
		}
		for _, chk := range parsed.Data.Health.Checks {
			switch chk.Key {
			case "dht":
				m.DHTStatus = chk.Status
			case "postgres":
				m.PostgresStatus = chk.Status
			}
		}
	})
}

func chooseAvailableTCPPort(preferred uint16, host string, avoiding map[uint16]bool) uint16 {
	if !avoiding[preferred] && isTCPPortAvailable(preferred, host) {
		return preferred
	}
	for p := preferred + 1; p <= preferred+50; p++ {
		if !avoiding[p] && isTCPPortAvailable(p, host) {
			return p
		}
	}
	ln, err := net.Listen("tcp4", net.JoinHostPort(host, "0"))
	if err == nil {
		defer func() { _ = ln.Close() }()
		if addr, ok := ln.Addr().(*net.TCPAddr); ok && addr.Port > 0 {
			return uint16(addr.Port)
		}
	}
	return preferred
}

func chooseAvailableDualPort(preferred uint16) uint16 {
	if isTCPPortAvailable(preferred, "0.0.0.0") && isUDPPortAvailable(preferred, "0.0.0.0") {
		return preferred
	}
	for p := preferred + 2; p <= preferred+100; p++ {
		if isTCPPortAvailable(p, "0.0.0.0") && isUDPPortAvailable(p, "0.0.0.0") {
			return p
		}
	}
	return preferred
}

func isTCPPortAvailable(port uint16, host string) bool {
	ln, err := net.Listen("tcp4", net.JoinHostPort(host, strconv.Itoa(int(port))))
	if err != nil {
		return false
	}
	_ = ln.Close()
	return true
}

func isUDPPortAvailable(port uint16, host string) bool {
	pc, err := net.ListenPacket("udp4", net.JoinHostPort(host, strconv.Itoa(int(port))))
	if err != nil {
		return false
	}
	_ = pc.Close()
	return true
}

func generateRandomPassword(length int) (string, error) {
	const chars = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
	max := big.NewInt(int64(len(chars)))
	var b strings.Builder
	b.Grow(length)
	for i := 0; i < length; i++ {
		n, err := rand.Int(rand.Reader, max)
		if err != nil {
			return "", err
		}
		b.WriteByte(chars[n.Int64()])
	}
	return b.String(), nil
}

func readTail(path string, maxLines int) string {
	f, err := os.Open(path)
	if err != nil {
		return ""
	}
	defer func() { _ = f.Close() }()

	info, err := f.Stat()
	if err != nil {
		return ""
	}
	size := info.Size()
	readSize := int64(16384)
	if size < readSize {
		readSize = size
	}
	if _, err := f.Seek(size-readSize, io.SeekStart); err != nil {
		return ""
	}
	buf, err := io.ReadAll(f)
	if err != nil {
		return ""
	}
	return tailJoined(string(buf), maxLines)
}

func tailJoined(text string, maxLines int) string {
	rawLines := strings.Split(text, "\n")
	lines := make([]string, 0, len(rawLines))
	for _, l := range rawLines {
		trimmed := strings.TrimSpace(l)
		if trimmed != "" {
			lines = append(lines, trimmed)
		}
	}
	if len(lines) == 0 {
		return ""
	}
	if len(lines) > maxLines {
		lines = lines[len(lines)-maxLines:]
	}
	return strings.Join(lines, " | ")
}
