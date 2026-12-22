package main

import (
	"errors"
	"fmt"
	"os"
	"os/signal"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"syscall"

	"github.com/gogpu/systray"
)

func main() {
	dataDir := defaultDataDir()
	unlock, err := acquireSingleInstanceLock(dataDir)
	if err != nil {
		if errors.Is(err, errAlreadyRunning) {
			return
		}
		fmt.Fprintf(os.Stderr, "BitMagnetBar startup warning: %v\n", err)
	}
	if unlock != nil {
		defer unlock()
	}

	svc := NewServiceManager(dataDir)
	settings := loadSettings(dataDir)

	tray, err := systray.New(&systray.Options{
		ID: "io.bitmagnet.BitMagnetBar",
	})
	if err != nil {
		fmt.Fprintf(os.Stderr, "Failed to initialize system tray: %v\n", err)
		os.Exit(1)
	}
	tray.SetAppName("BitMagnetBar")

	var (
		exitOnce sync.Once
		exiting  = make(chan struct{})
	)

	var (
		statusHeaderItem    *systray.MenuItem
		metricsDetailItem   *systray.MenuItem
		endpointsDetailItem *systray.MenuItem
		startItem           *systray.MenuItem
		stopItem            *systray.MenuItem
		openWebUIItem       *systray.MenuItem
		autoStartItem       *systray.MenuItem
		openLogsItem        *systray.MenuItem
		openDataItem        *systray.MenuItem
		exitItem            *systray.MenuItem
	)

	requestExit := func() {
		exitOnce.Do(func() {
			if exitItem != nil {
				exitItem.SetDisabled(true)
			}
			if startItem != nil {
				startItem.SetDisabled(true)
			}
			if stopItem != nil {
				stopItem.SetDisabled(true)
			}
			go func() {
				svc.ShutdownForAppExit()
				tray.Remove()
				close(exiting)
			}()
		})
	}

	menu := systray.NewMenu()
	statusHeaderItem = menu.Add("○ BitMagnet DHT Crawler: Stopped", nil)
	statusHeaderItem.SetDisabled(true)

	metricsDetailItem = menu.Add("   Status: Ready to start", nil)
	metricsDetailItem.SetDisabled(true)

	endpointsDetailItem = menu.Add("   Ports: 127.0.0.1:3333 (Web) · 3334 (DHT)", nil)
	endpointsDetailItem.SetDisabled(true)

	menu.AddSeparator()

	startItem = menu.Add("Start Service", func() {
		svc.Start()
	})
	stopItem = menu.Add("Stop Service", func() {
		svc.Stop(nil)
	})

	menu.AddSeparator()

	openWebUIItem = menu.Add("Open Web UI…", func() {
		m := svc.CurrentMetrics()
		if m.WebURL != "" {
			_ = openBrowser(m.WebURL)
		}
	})
	autoStartItem = menu.AddCheckbox("Start Service on Launch", settings.AutoStartService, func() {
		s := loadSettings(svc.DataDir())
		s.AutoStartService = autoStartItem.IsChecked()
		_ = saveSettings(svc.DataDir(), s)
	})
	openLogsItem = menu.Add("Open Logs Folder…", func() {
		_ = os.MkdirAll(svc.LogsDir(), 0o700)
		_ = openFolder(svc.LogsDir())
	})
	openDataItem = menu.Add("Open Data Folder…", func() {
		_ = os.MkdirAll(svc.DataDir(), 0o700)
		_ = openFolder(svc.DataDir())
	})

	menu.AddSeparator()

	exitItem = menu.Add("Exit BitMagnetBar", func() {
		requestExit()
	})

	var (
		uiMu            sync.Mutex
		hasDrawnUI      bool
		lastKind        ServiceKind
		lastTooltip     string
		lastHeader      string
		lastMetrics     string
		lastEndpoints   string
		lastCanStart    bool
		lastCanStop     bool
		lastOpenEnabled bool
		lastAutoStart   bool
	)

	refreshUI := func(state ServiceState, metrics ServiceMetrics) {
		uiMu.Lock()
		defer uiMu.Unlock()

		var tooltip, header, metricsText, endpointsText string
		switch state.Kind {
		case KindStopped:
			tooltip = "BitMagnetBar — Stopped"
			header = "○ BitMagnet DHT Crawler: Stopped"
			metricsText = "   Status: Ready to start"
			endpointsText = "   Ports: 127.0.0.1:3333 (Web) · 3334 (DHT)"
		case KindStarting:
			tooltip = "BitMagnetBar — " + state.Phase
			header = "◐ BitMagnet DHT Crawler: Starting…"
			metricsText = "   " + state.Phase
			endpointsText = "   Initializing local services…"
		case KindRunning:
			if metrics.IndexedTorrents != nil {
				formatted := formatCommaInt(*metrics.IndexedTorrents)
				tooltip = fmt.Sprintf("BitMagnetBar — Running (%s torrents)", formatted)
			} else {
				tooltip = "BitMagnetBar — Running"
			}
			header = "● BitMagnet DHT Crawler: Running"

			var parts []string
			if metrics.IndexedTorrents != nil {
				prefix := ""
				if metrics.IndexedEstimate {
					prefix = "~"
				}
				parts = append(parts, fmt.Sprintf("Indexed: %s%s", prefix, formatCommaInt(*metrics.IndexedTorrents)))
			} else {
				parts = append(parts, "Indexed: warming up…")
			}
			if metrics.DHTStatus != "" {
				parts = append(parts, "DHT: "+formatDHTStatus(metrics.DHTStatus))
			}
			metricsText = "   " + strings.Join(parts, "  ·  ")

			webHost := strings.TrimPrefix(metrics.WebURL, "http://")
			if webHost == "" {
				webHost = "127.0.0.1:3333"
			}
			endpointsText = fmt.Sprintf("   Web: %s  ·  DHT Port: %d", webHost, metrics.DHTPort)
		case KindStopping:
			tooltip = "BitMagnetBar — " + state.Phase
			header = "◑ BitMagnet DHT Crawler: Stopping…"
			metricsText = "   " + state.Phase
			endpointsText = "   Shutting down gracefully…"
		case KindError:
			tooltip = "BitMagnetBar — Error: " + state.Message
			header = "▲ BitMagnet DHT Crawler: Error"
			condensed := state.Message
			if len(condensed) > 72 {
				condensed = condensed[:69] + "…"
			}
			metricsText = "   " + condensed
			endpointsText = "   Open Logs Folder for details"
		}

		canStart := state.CanStart()
		canStop := state.CanStop()
		openEnabled := state.Kind == KindRunning && metrics.WebURL != ""
		autoStart := loadSettings(svc.DataDir()).AutoStartService

		if !hasDrawnUI || state.Kind != lastKind {
			if runtime.GOOS == "windows" {
				tray.SetIcon(RenderTrayIconPNG(state.Kind, false, false))
				tray.SetDarkModeIcon(RenderTrayIconPNG(state.Kind, true, false))
			} else {
				tray.SetIcon(RenderTrayIconPNG(state.Kind, true, true))
			}
			lastKind = state.Kind
		}

		if !hasDrawnUI || tooltip != lastTooltip {
			tray.SetTooltip(tooltip)
			lastTooltip = tooltip
		}
		if !hasDrawnUI || header != lastHeader {
			statusHeaderItem.SetLabel(header)
			lastHeader = header
		}
		if !hasDrawnUI || metricsText != lastMetrics {
			metricsDetailItem.SetLabel(metricsText)
			lastMetrics = metricsText
		}
		if !hasDrawnUI || endpointsText != lastEndpoints {
			endpointsDetailItem.SetLabel(endpointsText)
			lastEndpoints = endpointsText
		}
		if !hasDrawnUI || canStart != lastCanStart {
			startItem.SetDisabled(!canStart)
			lastCanStart = canStart
		}
		if !hasDrawnUI || canStop != lastCanStop {
			stopItem.SetDisabled(!canStop)
			lastCanStop = canStop
		}
		if !hasDrawnUI || openEnabled != lastOpenEnabled {
			openWebUIItem.SetDisabled(!openEnabled)
			lastOpenEnabled = openEnabled
		}
		if !hasDrawnUI || autoStart != lastAutoStart {
			autoStartItem.SetChecked(autoStart)
			lastAutoStart = autoStart
		}

		hasDrawnUI = true
		_ = openLogsItem
		_ = openDataItem
	}

	svc.OnStateChange = refreshUI
	refreshUI(svc.CurrentState(), svc.CurrentMetrics())

	tray.SetMenu(menu)
	tray.OnMenuOpen(func() {
		if svc.CurrentState().Kind == KindRunning {
			go svc.RefreshMetricsNow()
		}
	})
	if runtime.GOOS == "windows" {
		tray.OnDoubleClick(func() {
			if svc.CurrentState().Kind == KindRunning {
				m := svc.CurrentMetrics()
				if m.WebURL != "" {
					_ = openBrowser(m.WebURL)
				}
			}
		})
	}
	tray.Show()

	sigCh := make(chan os.Signal, 2)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	go func() {
		<-sigCh
		requestExit()
	}()

	if settings.AutoStartService {
		svc.Start()
	}

	if err := tray.Run(); err != nil {
		fmt.Fprintf(os.Stderr, "Tray runtime error: %v\n", err)
	}
	select {
	case <-exiting:
	default:
		svc.ShutdownForAppExit()
	}
}

func formatDHTStatus(raw string) string {
	switch strings.ToLower(raw) {
	case "up":
		return "Active"
	case "unknown":
		return "Bootstrapping…"
	case "inactive":
		return "Inactive"
	case "down":
		return "Degraded"
	default:
		return strings.ToUpper(raw)
	}
}

func formatCommaInt(n int) string {
	if n < 0 {
		return "-" + formatCommaInt(-n)
	}
	s := strconv.Itoa(n)
	if len(s) <= 3 {
		return s
	}
	var out []byte
	rem := len(s) % 3
	if rem > 0 {
		out = append(out, s[:rem]...)
	}
	for i := rem; i < len(s); i += 3 {
		if len(out) > 0 {
			out = append(out, ',')
		}
		out = append(out, s[i:i+3]...)
	}
	return string(out)
}
