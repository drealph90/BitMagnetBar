import AppKit
import Darwin

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let serviceManager = ServiceManager()
    private var statusBarController: StatusBarController?
    private var sigTermSource: DispatchSourceSignal?
    private var sigIntSource: DispatchSourceSignal?
    private var isExiting = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        if isDuplicateInstanceRunning() {
            NSApp.terminate(nil)
            return
        }

        setupSignalHandlers()

        let controller = StatusBarController(serviceManager: serviceManager) { [weak self] in
            self?.requestCleanExit()
        }
        statusBarController = controller

        serviceManager.onStateChange = { [weak controller] state, metrics in
            controller?.refreshUI(state: state, metrics: metrics)
        }

        if UserDefaults.standard.bool(forKey: "AutoStartService") {
            serviceManager.start()
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isExiting || serviceManager.currentState == .stopped {
            return .terminateNow
        }

        isExiting = true
        serviceManager.shutdownForAppExit {
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func requestCleanExit() {
        NSApp.terminate(nil)
    }

    private func setupSignalHandlers() {
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)

        let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termSource.setEventHandler { [weak self] in
            self?.requestCleanExit()
        }
        termSource.resume()
        sigTermSource = termSource

        let intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intSource.setEventHandler { [weak self] in
            self?.requestCleanExit()
        }
        intSource.resume()
        sigIntSource = intSource
    }

    private func isDuplicateInstanceRunning() -> Bool {
        guard let bundleID = Bundle.main.bundleIdentifier else { return false }
        let myPID = ProcessInfo.processInfo.processIdentifier
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        return running.contains { $0.processIdentifier != myPID }
    }
}
