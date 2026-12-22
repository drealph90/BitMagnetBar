import AppKit

final class StatusBarController: NSObject, NSMenuDelegate {
    private let serviceManager: ServiceManager
    private let statusItem: NSStatusItem
    private let menu = NSMenu()

    private let statusHeaderItem = NSMenuItem(title: "BitMagnet: Stopped", action: nil, keyEquivalent: "")
    private let metricsDetailItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let endpointsDetailItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")

    private let startItem = NSMenuItem(title: "Start Service", action: #selector(handleStart), keyEquivalent: "s")
    private let stopItem = NSMenuItem(title: "Stop Service", action: #selector(handleStop), keyEquivalent: "x")

    private let openWebUIItem = NSMenuItem(title: "Open Web UI…", action: #selector(handleOpenWebUI), keyEquivalent: "o")
    private let autoStartItem = NSMenuItem(title: "Start Service on Launch", action: #selector(handleToggleAutoStart), keyEquivalent: "")
    private let openLogsItem = NSMenuItem(title: "Open Logs Folder…", action: #selector(handleOpenLogs), keyEquivalent: "l")
    private let openDataItem = NSMenuItem(title: "Open Data Folder…", action: #selector(handleOpenDataFolder), keyEquivalent: "")

    private let exitItem = NSMenuItem(title: "Exit BitMagnetBar", action: #selector(handleExit), keyEquivalent: "q")

    private var onExitRequested: (() -> Void)?

    private static let autoStartDefaultsKey = "AutoStartService"

    init(serviceManager: ServiceManager, onExitRequested: @escaping () -> Void) {
        self.serviceManager = serviceManager
        self.onExitRequested = onExitRequested
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()

        setupMenu()
        configureButton()
        refreshUI(state: serviceManager.currentState, metrics: serviceManager.currentMetrics)
    }

    private func configureButton() {
        guard let button = statusItem.button else { return }
        button.imagePosition = .imageOnly
        button.toolTip = "BitMagnetBar — Stopped"
    }

    private func setupMenu() {
        menu.autoenablesItems = false
        menu.delegate = self

        statusHeaderItem.isEnabled = false
        metricsDetailItem.isEnabled = false
        endpointsDetailItem.isEnabled = false

        for item in [startItem, stopItem, openWebUIItem, autoStartItem, openLogsItem, openDataItem, exitItem] {
            item.target = self
        }

        menu.addItem(statusHeaderItem)
        menu.addItem(metricsDetailItem)
        menu.addItem(endpointsDetailItem)
        menu.addItem(.separator())
        menu.addItem(startItem)
        menu.addItem(stopItem)
        menu.addItem(.separator())
        menu.addItem(openWebUIItem)
        menu.addItem(autoStartItem)
        menu.addItem(openLogsItem)
        menu.addItem(openDataItem)
        menu.addItem(.separator())
        menu.addItem(exitItem)

        statusItem.menu = menu
    }

    func refreshUI(state: ServiceState, metrics: ServiceMetrics) {
        if let button = statusItem.button {
            button.image = makeStatusIcon(for: state)
            switch state {
            case .stopped:
                button.toolTip = "BitMagnetBar — Stopped"
            case .starting(let phase):
                button.toolTip = "BitMagnetBar — \(phase)"
            case .running:
                if let count = metrics.indexedTorrents {
                    let formatted = NumberFormatter.localizedString(from: NSNumber(value: count), number: .decimal)
                    button.toolTip = "BitMagnetBar — Running (\(formatted) torrents)"
                } else {
                    button.toolTip = "BitMagnetBar — Running"
                }
            case .stopping(let phase):
                button.toolTip = "BitMagnetBar — \(phase)"
            case .error(let msg):
                button.toolTip = "BitMagnetBar — Error: \(msg)"
            }
        }

        switch state {
        case .stopped:
            statusHeaderItem.title = "○ BitMagnet DHT Crawler: Stopped"
            metricsDetailItem.isHidden = true
            endpointsDetailItem.isHidden = true

        case .starting(let phase):
            statusHeaderItem.title = "◐ BitMagnet DHT Crawler: Starting…"
            metricsDetailItem.title = "   \(phase)"
            metricsDetailItem.isHidden = false
            endpointsDetailItem.isHidden = true

        case .running:
            statusHeaderItem.title = "● BitMagnet DHT Crawler: Running"
            var parts: [String] = []
            if let count = metrics.indexedTorrents {
                let formatted = NumberFormatter.localizedString(from: NSNumber(value: count), number: .decimal)
                parts.append("Indexed: \(metrics.indexedEstimate ? "~" : "")\(formatted)")
            } else {
                parts.append("Indexed: warming up…")
            }
            if let dhtStatus = metrics.dhtStatus {
                switch dhtStatus.lowercased() {
                case "up":
                    parts.append("DHT: Active")
                case "unknown":
                    parts.append("DHT: Bootstrapping…")
                case "inactive":
                    parts.append("DHT: Inactive")
                case "down":
                    parts.append("DHT: Degraded")
                default:
                    parts.append("DHT: \(dhtStatus.uppercased())")
                }
            }
            metricsDetailItem.title = "   " + parts.joined(separator: "  ·  ")
            metricsDetailItem.isHidden = false

            let webText = metrics.webURL?.absoluteString.replacingOccurrences(of: "http://", with: "") ?? "127.0.0.1:3333"
            endpointsDetailItem.title = "   Web: \(webText)  ·  DHT Port: \(metrics.dhtPort)"
            endpointsDetailItem.isHidden = false

        case .stopping(let phase):
            statusHeaderItem.title = "◑ BitMagnet DHT Crawler: Stopping…"
            metricsDetailItem.title = "   \(phase)"
            metricsDetailItem.isHidden = false
            endpointsDetailItem.isHidden = true

        case .error(let message):
            statusHeaderItem.title = "▲ BitMagnet DHT Crawler: Error"
            let condensed = message.count > 72 ? String(message.prefix(69)) + "…" : message
            metricsDetailItem.title = "   \(condensed)"
            metricsDetailItem.isHidden = false
            endpointsDetailItem.isHidden = true
        }

        startItem.isEnabled = state.canStart
        stopItem.isEnabled = state.canStop
        openWebUIItem.isEnabled = state.isRunning && metrics.webURL != nil
        autoStartItem.state = UserDefaults.standard.bool(forKey: Self.autoStartDefaultsKey) ? .on : .off
        exitItem.isEnabled = true
    }

    // MARK: - NSMenuDelegate

    func menuWillOpen(_ menu: NSMenu) {
        if serviceManager.currentState.isRunning {
            serviceManager.refreshMetricsNow()
        }
        refreshUI(state: serviceManager.currentState, metrics: serviceManager.currentMetrics)
    }

    // MARK: - Actions

    @objc private func handleStart() {
        serviceManager.start()
    }

    @objc private func handleStop() {
        serviceManager.stop()
    }

    @objc private func handleOpenWebUI() {
        guard let url = serviceManager.currentMetrics.webURL else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func handleToggleAutoStart() {
        let current = UserDefaults.standard.bool(forKey: Self.autoStartDefaultsKey)
        UserDefaults.standard.set(!current, forKey: Self.autoStartDefaultsKey)
        refreshUI(state: serviceManager.currentState, metrics: serviceManager.currentMetrics)
    }

    @objc private func handleOpenLogs() {
        let fm = FileManager.default
        let logsDir = serviceManager.logsDirectoryURL
        try? fm.createDirectory(at: logsDir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(logsDir)
    }

    @objc private func handleOpenDataFolder() {
        let fm = FileManager.default
        let dataDir = serviceManager.appSupportURL
        try? fm.createDirectory(at: dataDir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dataDir)
    }

    @objc private func handleExit() {
        exitItem.isEnabled = false
        startItem.isEnabled = false
        stopItem.isEnabled = false
        onExitRequested?()
    }

    // MARK: - Vector Status Bar Icon

    private func makeStatusIcon(for state: ServiceState) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            let alpha: CGFloat
            switch state {
            case .running:
                alpha = 1.0
            case .starting, .stopping, .error:
                alpha = 0.85
            case .stopped:
                alpha = 0.55
            }

            let color = NSColor.black.withAlphaComponent(alpha)
            color.setStroke()
            color.setFill()

            // Classic horseshoe magnet shape centered in 18x18
            let path = NSBezierPath()
            path.lineWidth = 2.1
            path.lineCapStyle = .butt
            path.lineJoinStyle = .round

            // Left vertical arm down to bottom arc, across bottom arc, up right arm
            path.move(to: NSPoint(x: 5.0, y: 13.5))
            path.line(to: NSPoint(x: 5.0, y: 7.5))
            path.appendArc(
                withCenter: NSPoint(x: 9.0, y: 7.5),
                radius: 4.0,
                startAngle: 180,
                endAngle: 0,
                clockwise: false
            )
            path.line(to: NSPoint(x: 13.0, y: 13.5))
            path.stroke()

            // Magnet pole tips
            let leftTip = NSRect(x: 3.9, y: 13.3, width: 2.2, height: 1.9)
            let rightTip = NSRect(x: 11.9, y: 13.3, width: 2.2, height: 1.9)
            NSBezierPath(rect: leftTip).fill()
            NSBezierPath(rect: rightTip).fill()

            switch state {
            case .running:
                // Active signal dot / wave between magnet tips
                let dot = NSBezierPath(ovalIn: NSRect(x: 7.75, y: 13.4, width: 2.5, height: 2.5))
                dot.fill()
            case .starting, .stopping:
                // Small horizontal pulse bar
                let bar = NSBezierPath(roundedRect: NSRect(x: 7.5, y: 14.0, width: 3.0, height: 1.4), xRadius: 0.7, yRadius: 0.7)
                bar.fill()
            case .error:
                // Small alert diamond in bottom-right
                let alertDot = NSBezierPath(ovalIn: NSRect(x: 13.2, y: 2.0, width: 3.4, height: 3.4))
                alertDot.fill()
            case .stopped:
                break
            }

            return true
        }
        image.isTemplate = true
        return image
    }
}
