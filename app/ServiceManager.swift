import Darwin
import Foundation

enum ServiceState: Equatable {
    case stopped
    case starting(phase: String)
    case running
    case stopping(phase: String)
    case error(message: String)

    var isBusy: Bool {
        switch self {
        case .starting, .stopping:
            return true
        case .stopped, .running, .error:
            return false
        }
    }

    var isRunning: Bool {
        if case .running = self { return true }
        return false
    }

    var canStart: Bool {
        switch self {
        case .stopped, .error:
            return true
        case .starting, .running, .stopping:
            return false
        }
    }

    var canStop: Bool {
        switch self {
        case .running, .starting:
            return true
        case .stopped, .stopping, .error:
            return false
        }
    }
}

struct ServiceMetrics: Equatable {
    var webURL: URL?
    var dhtPort: UInt16 = 3334
    var postgresPort: UInt16 = 55432
    var indexedTorrents: Int?
    var indexedEstimate: Bool = false
    var dhtStatus: String?
    var postgresStatus: String?
}

final class ServiceManager {
    private let workQueue = DispatchQueue(label: "io.bitmagnet.BitMagnetBar.service", qos: .userInitiated)
    private let stateLock = NSLock()

    private var _state: ServiceState = .stopped
    private var _metrics = ServiceMetrics()

    private var bitmagnetProcess: Process?
    private var bitmagnetLogHandle: FileHandle?
    private var serviceLogHandle: FileHandle?
    private var pollTimer: DispatchSourceTimer?
    private var stopRequested = false
    private var isShuttingDownApp = false

    private let fileManager = FileManager.default
    private let customAppSupportURL: URL?
    private let customBundleResourcesURL: URL?

    var onStateChange: ((ServiceState, ServiceMetrics) -> Void)?

    init(appSupportURL: URL? = nil, bundleResourcesURL: URL? = nil) {
        if let appSupportURL {
            self.customAppSupportURL = appSupportURL
        } else if let envDir = ProcessInfo.processInfo.environment["BITMAGNETBAR_DATA_DIR"], !envDir.isEmpty {
            self.customAppSupportURL = URL(fileURLWithPath: envDir, isDirectory: true)
        } else {
            self.customAppSupportURL = nil
        }
        self.customBundleResourcesURL = bundleResourcesURL
    }

    var currentState: ServiceState {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _state
    }

    var currentMetrics: ServiceMetrics {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _metrics
    }

    // MARK: - Bundle & User Directories

    private var bundleResourcesURL: URL {
        customBundleResourcesURL
            ?? Bundle.main.resourceURL
            ?? Bundle.main.bundleURL.appendingPathComponent("Contents/Resources", isDirectory: true)
    }

    private var postgresRootURL: URL {
        bundleResourcesURL.appendingPathComponent("postgres", isDirectory: true)
    }

    private var postgresBinURL: URL {
        postgresRootURL.appendingPathComponent("bin", isDirectory: true)
    }

    private var postgresShareURL: URL {
        postgresRootURL.appendingPathComponent("share/postgresql", isDirectory: true)
    }

    private var postgresPkgLibURL: URL {
        postgresRootURL.appendingPathComponent("lib/postgresql", isDirectory: true)
    }

    private var bitmagnetExecutableURL: URL {
        bundleResourcesURL.appendingPathComponent("bin/bitmagnet", isDirectory: false)
    }

    var appSupportURL: URL {
        if let customAppSupportURL {
            return customAppSupportURL
        }
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("BitMagnetBar", isDirectory: true)
    }

    var logsDirectoryURL: URL {
        appSupportURL.appendingPathComponent("logs", isDirectory: true)
    }

    var bitmagnetLogURL: URL {
        logsDirectoryURL.appendingPathComponent("bitmagnet.log", isDirectory: false)
    }

    var postgresLogURL: URL {
        logsDirectoryURL.appendingPathComponent("postgres.log", isDirectory: false)
    }

    var serviceLogURL: URL {
        logsDirectoryURL.appendingPathComponent("service.log", isDirectory: false)
    }

    private var pgDataURL: URL {
        appSupportURL.appendingPathComponent("pgdata", isDirectory: true)
    }

    private var xdgConfigURL: URL {
        appSupportURL.appendingPathComponent("xdg/config", isDirectory: true)
    }

    private var xdgDataURL: URL {
        appSupportURL.appendingPathComponent("xdg/data", isDirectory: true)
    }

    private var credentialsURL: URL {
        appSupportURL.appendingPathComponent("db-credentials", isDirectory: false)
    }

    private var socketDirectoryURL: URL {
        URL(fileURLWithPath: "/tmp/bmb-pg-\(getuid())", isDirectory: true)
    }

    private var cleanChildEnvironment: [String: String] {
        var env: [String: String] = [
            "PATH": "\(postgresBinURL.path):/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": NSHomeDirectory(),
            "USER": NSUserName(),
            "LANG": "en_US.UTF-8",
            "LC_ALL": "C"
        ]
        if let tz = ProcessInfo.processInfo.environment["TZ"] {
            env["TZ"] = tz
        }
        return env
    }

    // MARK: - Public Controls

    func start() {
        workQueue.async { [weak self] in
            self?.performStart()
        }
    }

    func stop(completion: (() -> Void)? = nil) {
        workQueue.async { [weak self] in
            self?.performStop()
            if let completion {
                DispatchQueue.main.async {
                    completion()
                }
            }
        }
    }

    func shutdownForAppExit(completion: @escaping () -> Void) {
        workQueue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async(execute: completion)
                return
            }
            self.isShuttingDownApp = true
            self.performStop()
            DispatchQueue.main.async(execute: completion)
        }
    }

    func refreshMetricsNow() {
        workQueue.async { [weak self] in
            self?.pollLiveMetrics()
        }
    }

    // MARK: - State Publishing

    private func updateState(_ state: ServiceState, metrics: ServiceMetrics? = nil) {
        stateLock.lock()
        _state = state
        if let metrics {
            _metrics = metrics
        }
        let snapshotMetrics = _metrics
        stateLock.unlock()

        DispatchQueue.main.async { [weak self] in
            self?.onStateChange?(state, snapshotMetrics)
        }
    }

    private func updateMetrics(_ mutate: (inout ServiceMetrics) -> Void) {
        stateLock.lock()
        mutate(&_metrics)
        let snapshotState = _state
        let snapshotMetrics = _metrics
        stateLock.unlock()

        DispatchQueue.main.async { [weak self] in
            self?.onStateChange?(snapshotState, snapshotMetrics)
        }
    }

    // MARK: - Logging

    private func logService(_ message: String) {
        let formatter = ISO8601DateFormatter()
        let line = "[\(formatter.string(from: Date()))] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }

        do {
            try ensureDirectoriesExist()
            if serviceLogHandle == nil {
                rotateLogIfNeeded(at: serviceLogURL, maxBytes: 5 * 1024 * 1024)
                if !fileManager.fileExists(atPath: serviceLogURL.path) {
                    fileManager.createFile(atPath: serviceLogURL.path, contents: nil)
                }
                serviceLogHandle = try FileHandle(forWritingTo: serviceLogURL)
                try serviceLogHandle?.seekToEnd()
            }
            try serviceLogHandle?.write(contentsOf: data)
        } catch {
            NSLog("BitMagnetBar log error: %@", error.localizedDescription)
        }
    }

    private func rotateLogIfNeeded(at url: URL, maxBytes: UInt64) {
        guard let attrs = try? fileManager.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? UInt64,
              size > maxBytes else {
            return
        }
        let backupURL = url.appendingPathExtension("1")
        try? fileManager.removeItem(at: backupURL)
        try? fileManager.moveItem(at: url, to: backupURL)
    }

    private func ensureDirectoriesExist() throws {
        for dir in [appSupportURL, logsDirectoryURL, xdgConfigURL, xdgDataURL] {
            try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try fileManager.createDirectory(
            at: socketDirectoryURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
        try? fileManager.setAttributes([.posixPermissions: NSNumber(value: Int16(0o700))], ofItemAtPath: socketDirectoryURL.path)
    }

    // MARK: - Start / Stop Core

    private func performStart() {
        let state = currentState
        guard state.canStart else {
            return
        }

        stopRequested = false
        var metrics = ServiceMetrics()

        do {
            try ensureDirectoriesExist()
            try verifyBundledBinaries()

            rotateLogIfNeeded(at: postgresLogURL, maxBytes: 15 * 1024 * 1024)
            rotateLogIfNeeded(at: bitmagnetLogURL, maxBytes: 25 * 1024 * 1024)

            logService("Starting BitMagnetBar service...")
            updateState(.starting(phase: "Preparing PostgreSQL database…"), metrics: metrics)

            stopOrphanedPostgresIfRunning()

            let dbPassword = try preparePostgresClusterIfNeeded()
            let pgPort = chooseAvailableTCPPort(preferred: 55432, host: "127.0.0.1")
            metrics.postgresPort = pgPort

            updateState(.starting(phase: "Starting PostgreSQL 16…"), metrics: metrics)
            try startPostgres(port: pgPort)
            try ensureBitmagnetDatabase(port: pgPort, password: dbPassword)

            let dhtPort = chooseAvailableDualPort(preferred: 3334)
            let httpPort = chooseAvailableTCPPort(preferred: 3333, host: "127.0.0.1", avoiding: [dhtPort])
            metrics.dhtPort = dhtPort
            metrics.webURL = URL(string: "http://127.0.0.1:\(httpPort)")

            if stopRequested {
                performStop()
                return
            }

            updateState(.starting(phase: "Starting BitMagnet DHT crawler…"), metrics: metrics)
            try launchBitmagnet(pgPort: pgPort, dbPassword: dbPassword, httpPort: httpPort, dhtPort: dhtPort)

            try waitForBitmagnetReady(httpPort: httpPort, timeout: 45.0)

            if stopRequested {
                performStop()
                return
            }

            updateState(.running, metrics: metrics)
            logService("Service running (Web UI: http://127.0.0.1:\(httpPort), DHT: \(dhtPort), PG: \(pgPort))")
            startMetricsTimer()
            pollLiveMetrics()
        } catch {
            let message = error.localizedDescription
            logService("Start failed: \(message)")
            cleanupProcessesOnFailure()
            if stopRequested {
                updateState(.stopped, metrics: ServiceMetrics())
            } else {
                updateState(.error(message: message), metrics: ServiceMetrics())
            }
        }
    }

    private func performStop() {
        let state = currentState
        if case .stopped = state {
            return
        }
        if case .error = state {
            cleanupProcessesOnFailure()
            updateState(.stopped, metrics: ServiceMetrics())
            return
        }

        stopRequested = true
        stopMetricsTimer()
        updateState(.stopping(phase: "Stopping BitMagnet crawler…"))
        logService("Stopping BitMagnetBar service...")

        terminateBitmagnetGracefully()

        updateState(.stopping(phase: "Stopping PostgreSQL…"))
        stopPostgresGracefully()

        updateState(.stopped, metrics: ServiceMetrics())
        logService("Service stopped.")
    }

    private func cleanupProcessesOnFailure() {
        stopMetricsTimer()
        terminateBitmagnetGracefully()
        stopPostgresGracefully()
    }

    private func verifyBundledBinaries() throws {
        let required = [
            postgresBinURL.appendingPathComponent("initdb"),
            postgresBinURL.appendingPathComponent("pg_ctl"),
            postgresBinURL.appendingPathComponent("postgres"),
            postgresBinURL.appendingPathComponent("pg_isready"),
            postgresBinURL.appendingPathComponent("psql"),
            bitmagnetExecutableURL
        ]
        for fileURL in required {
            guard fileManager.isExecutableFile(atPath: fileURL.path) else {
                throw ServiceError.missingBinary(fileURL.path)
            }
        }
        guard fileManager.fileExists(atPath: postgresShareURL.appendingPathComponent("postgres.bki").path) else {
            throw ServiceError.missingBinary(postgresShareURL.appendingPathComponent("postgres.bki").path)
        }
        guard fileManager.fileExists(atPath: postgresPkgLibURL.appendingPathComponent("pg_trgm.dylib").path),
              fileManager.fileExists(atPath: postgresPkgLibURL.appendingPathComponent("btree_gin.dylib").path) else {
            throw ServiceError.missingBinary("PostgreSQL extensions (pg_trgm / btree_gin)")
        }
    }

    // MARK: - PostgreSQL Management

    private func stopOrphanedPostgresIfRunning() {
        let pidFile = pgDataURL.appendingPathComponent("postmaster.pid")
        guard fileManager.fileExists(atPath: pidFile.path) else { return }

        let pgCtl = postgresBinURL.appendingPathComponent("pg_ctl")
        let statusResult = runCommandSynchronously(
            executable: pgCtl,
            arguments: ["-D", pgDataURL.path, "status"]
        )
        if statusResult.exitCode == 0 {
            logService("Found running PostgreSQL instance for pgdata; stopping cleanly before restart.")
            _ = runCommandSynchronously(
                executable: pgCtl,
                arguments: ["-D", pgDataURL.path, "-m", "fast", "-t", "15", "stop"]
            )
        }
    }

    private func preparePostgresClusterIfNeeded() throws -> String {
        let pgVersionFile = pgDataURL.appendingPathComponent("PG_VERSION")
        if fileManager.fileExists(atPath: pgVersionFile.path) {
            if let existing = try? String(contentsOf: credentialsURL, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !existing.isEmpty {
                return existing
            }
            throw ServiceError.configuration("PostgreSQL data directory exists at \(pgDataURL.path), but db-credentials is missing.")
        }

        if fileManager.fileExists(atPath: pgDataURL.path) {
            try fileManager.removeItem(at: pgDataURL)
        }

        let password = generateRandomPassword(length: 32)
        try password.write(to: credentialsURL, atomically: true, encoding: .utf8)
        try fileManager.setAttributes([.posixPermissions: NSNumber(value: Int16(0o600))], ofItemAtPath: credentialsURL.path)

        let pwFile = appSupportURL.appendingPathComponent(".initdb_pw_\(UUID().uuidString)")
        try password.write(to: pwFile, atomically: true, encoding: .utf8)
        try fileManager.setAttributes([.posixPermissions: NSNumber(value: Int16(0o600))], ofItemAtPath: pwFile.path)
        defer { try? fileManager.removeItem(at: pwFile) }

        logService("Initializing fresh PostgreSQL 16 cluster at \(pgDataURL.path)...")
        let initdb = postgresBinURL.appendingPathComponent("initdb")
        let res = runCommandSynchronously(
            executable: initdb,
            arguments: [
                "-D", pgDataURL.path,
                "-U", "bitmagnet",
                "--auth=scram-sha-256",
                "--pwfile=\(pwFile.path)",
                "--encoding=UTF8",
                "--locale=C",
                "-L", postgresShareURL.path
            ]
        )

        guard res.exitCode == 0 else {
            throw ServiceError.processFailed("initdb failed (\(res.exitCode)): \(res.combinedOutputTail)")
        }

        let confURL = pgDataURL.appendingPathComponent("postgresql.conf")
        let tuning = """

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
        """
        let existingConf = (try? String(contentsOf: confURL, encoding: .utf8)) ?? ""
        try (existingConf + tuning).write(to: confURL, atomically: true, encoding: .utf8)

        return password
    }

    private func startPostgres(port: UInt16) throws {
        let pgCtl = postgresBinURL.appendingPathComponent("pg_ctl")
        let options = "-h 127.0.0.1 -p \(port) -k \(socketDirectoryURL.path)"

        let res = runCommandSynchronously(
            executable: pgCtl,
            arguments: [
                "-D", pgDataURL.path,
                "-l", postgresLogURL.path,
                "-w",
                "-t", "30",
                "-o", options,
                "start"
            ]
        )

        guard res.exitCode == 0 else {
            let pgTail = readTail(of: postgresLogURL, maxLines: 20)
            let details = pgTail.isEmpty ? res.combinedOutputTail : pgTail
            throw ServiceError.processFailed("PostgreSQL failed to start: \(details)")
        }

        let pgIsReady = postgresBinURL.appendingPathComponent("pg_isready")
        let readyRes = runCommandSynchronously(
            executable: pgIsReady,
            arguments: ["-h", "127.0.0.1", "-p", "\(port)", "-U", "bitmagnet", "-t", "5"]
        )
        guard readyRes.exitCode == 0 else {
            throw ServiceError.processFailed("PostgreSQL is not accepting connections: \(readyRes.combinedOutputTail)")
        }
    }

    private func ensureBitmagnetDatabase(port: UInt16, password: String) throws {
        let psql = postgresBinURL.appendingPathComponent("psql")
        var env = cleanChildEnvironment
        env["PGPASSWORD"] = password

        let checkRes = runCommandSynchronously(
            executable: psql,
            arguments: [
                "-h", "127.0.0.1",
                "-p", "\(port)",
                "-U", "bitmagnet",
                "-d", "postgres",
                "-tAc", "SELECT 1 FROM pg_database WHERE datname = 'bitmagnet';"
            ],
            environment: env
        )

        guard checkRes.exitCode == 0 else {
            throw ServiceError.processFailed("Failed to query PostgreSQL databases: \(checkRes.combinedOutputTail)")
        }

        if checkRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines) != "1" {
            logService("Creating 'bitmagnet' database...")
            let createRes = runCommandSynchronously(
                executable: psql,
                arguments: [
                    "-h", "127.0.0.1",
                    "-p", "\(port)",
                    "-U", "bitmagnet",
                    "-d", "postgres",
                    "-v", "ON_ERROR_STOP=1",
                    "-c", "CREATE DATABASE bitmagnet OWNER bitmagnet;"
                ],
                environment: env
            )
            guard createRes.exitCode == 0 else {
                throw ServiceError.processFailed("Failed to create database 'bitmagnet': \(createRes.combinedOutputTail)")
            }
        }
    }

    private func stopPostgresGracefully() {
        let pidFile = pgDataURL.appendingPathComponent("postmaster.pid")
        guard fileManager.fileExists(atPath: pidFile.path) else { return }

        let pgCtl = postgresBinURL.appendingPathComponent("pg_ctl")
        let fastRes = runCommandSynchronously(
            executable: pgCtl,
            arguments: ["-D", pgDataURL.path, "-m", "fast", "-t", "15", "stop"]
        )
        if fastRes.exitCode != 0 {
            let statusRes = runCommandSynchronously(
                executable: pgCtl,
                arguments: ["-D", pgDataURL.path, "status"]
            )
            if statusRes.exitCode == 0 {
                logService("pg_ctl fast stop failed; trying immediate stop...")
                _ = runCommandSynchronously(
                    executable: pgCtl,
                    arguments: ["-D", pgDataURL.path, "-m", "immediate", "-t", "10", "stop"]
                )
            }
        }
    }

    // MARK: - BitMagnet Management

    private func launchBitmagnet(pgPort: UInt16, dbPassword: String, httpPort: UInt16, dhtPort: UInt16) throws {
        if !fileManager.fileExists(atPath: bitmagnetLogURL.path) {
            fileManager.createFile(atPath: bitmagnetLogURL.path, contents: nil)
        }
        let logHandle = try FileHandle(forWritingTo: bitmagnetLogURL)
        try logHandle.seekToEnd()
        bitmagnetLogHandle = logHandle

        let process = Process()
        process.executableURL = bitmagnetExecutableURL
        process.arguments = ["worker", "run", "--all"]
        process.currentDirectoryURL = appSupportURL

        var env = cleanChildEnvironment
        env["POSTGRES_DSN"] = "postgres://bitmagnet:\(dbPassword)@127.0.0.1:\(pgPort)/bitmagnet?sslmode=disable"
        env["HTTP_SERVER_LOCAL_ADDRESS"] = "127.0.0.1:\(httpPort)"
        env["DHT_SERVER_PORT"] = "\(dhtPort)"
        env["XDG_CONFIG_HOME"] = xdgConfigURL.path
        env["XDG_DATA_HOME"] = xdgDataURL.path
        env["LOG_LEVEL"] = "info"
        process.environment = env

        process.standardOutput = logHandle
        process.standardError = logHandle

        process.terminationHandler = { [weak self] proc in
            self?.workQueue.async {
                self?.handleBitmagnetUnexpectedExit(exitCode: proc.terminationStatus)
            }
        }

        try process.run()
        bitmagnetProcess = process
    }

    private func waitForBitmagnetReady(httpPort: UInt16, timeout: TimeInterval) throws {
        let deadline = Date().addingTimeInterval(timeout)
        let statusURL = URL(string: "http://127.0.0.1:\(httpPort)/status")!

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 2.0
        config.timeoutIntervalForResource = 2.0
        let session = URLSession(configuration: config)

        while Date() < deadline {
            if stopRequested {
                return
            }

            if let proc = bitmagnetProcess, !proc.isRunning {
                let tail = readTail(of: bitmagnetLogURL, maxLines: 15)
                throw ServiceError.processFailed("BitMagnet exited prematurely (\(proc.terminationStatus)): \(tail)")
            }

            let sema = DispatchSemaphore(value: 0)
            var gotHTTPResponse = false

            let task = session.dataTask(with: statusURL) { _, response, _ in
                if let http = response as? HTTPURLResponse, (200...599).contains(http.statusCode) {
                    gotHTTPResponse = true
                }
                sema.signal()
            }
            task.resume()
            _ = sema.wait(timeout: .now() + 2.5)

            if gotHTTPResponse {
                return
            }

            Thread.sleep(forTimeInterval: 0.25)
        }

        let tail = readTail(of: bitmagnetLogURL, maxLines: 15)
        throw ServiceError.processFailed("Timed out waiting for BitMagnet HTTP service. \(tail)")
    }

    private func handleBitmagnetUnexpectedExit(exitCode: Int32) {
        try? bitmagnetLogHandle?.close()
        bitmagnetLogHandle = nil
        bitmagnetProcess = nil

        if stopRequested || isShuttingDownApp {
            return
        }

        let state = currentState
        guard case .running = state else {
            return
        }

        stopMetricsTimer()
        let tail = readTail(of: bitmagnetLogURL, maxLines: 12)
        let message = tail.isEmpty
            ? "BitMagnet exited unexpectedly (code \(exitCode))."
            : "BitMagnet exited (code \(exitCode)): \(tail)"
        logService(message)
        stopPostgresGracefully()
        updateState(.error(message: message), metrics: ServiceMetrics())
    }

    private func terminateBitmagnetGracefully() {
        guard let proc = bitmagnetProcess else { return }

        if proc.isRunning {
            let pid = proc.processIdentifier
            logService("Sending SIGTERM to bitmagnet (pid \(pid))...")
            kill(pid, SIGTERM)

            let deadline = Date().addingTimeInterval(8.0)
            while proc.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.1)
            }

            if proc.isRunning {
                logService("bitmagnet did not exit in time; sending SIGKILL...")
                kill(pid, SIGKILL)
                proc.waitUntilExit()
            }
        }

        bitmagnetProcess = nil
        try? bitmagnetLogHandle?.close()
        bitmagnetLogHandle = nil
    }

    // MARK: - Live Metrics Polling

    private func startMetricsTimer() {
        stopMetricsTimer()
        let timer = DispatchSource.makeTimerSource(queue: workQueue)
        timer.schedule(deadline: .now() + 5.0, repeating: 5.0)
        timer.setEventHandler { [weak self] in
            self?.pollLiveMetrics()
        }
        timer.resume()
        pollTimer = timer
    }

    private func stopMetricsTimer() {
        pollTimer?.cancel()
        pollTimer = nil
    }

    private func pollLiveMetrics() {
        guard currentState.isRunning, let webURL = currentMetrics.webURL else { return }

        let graphqlURL = webURL.appendingPathComponent("graphql")
        var req = URLRequest(url: graphqlURL)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 2.5

        let query = """
        {"query":"{ health { status checks { key status } } torrentContent { search(input: { limit: 0, totalCount: true, cached: true }) { totalCount totalCountIsEstimate } } }"}
        """
        req.httpBody = query.data(using: .utf8)

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 2.5
        let session = URLSession(configuration: config)

        let sema = DispatchSemaphore(value: 0)
        var parsedCount: Int?
        var parsedEstimate = false
        var parsedDHTStatus: String?
        var parsedPGStatus: String?

        session.dataTask(with: req) { data, _, _ in
            defer { sema.signal() }
            guard let data,
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let payload = root["data"] as? [String: Any] else {
                return
            }

            if let tc = payload["torrentContent"] as? [String: Any],
               let search = tc["search"] as? [String: Any] {
                parsedCount = search["totalCount"] as? Int
                parsedEstimate = (search["totalCountIsEstimate"] as? Bool) ?? false
            }

            if let health = payload["health"] as? [String: Any],
               let checks = health["checks"] as? [[String: Any]] {
                for check in checks {
                    guard let key = check["key"] as? String,
                          let status = check["status"] as? String else { continue }
                    if key == "dht" { parsedDHTStatus = status }
                    if key == "postgres" { parsedPGStatus = status }
                }
            }
        }.resume()

        _ = sema.wait(timeout: .now() + 3.0)

        guard currentState.isRunning else { return }

        updateMetrics { m in
            if let parsedCount {
                m.indexedTorrents = parsedCount
                m.indexedEstimate = parsedEstimate
            }
            if let parsedDHTStatus {
                m.dhtStatus = parsedDHTStatus
            }
            if let parsedPGStatus {
                m.postgresStatus = parsedPGStatus
            }
        }
    }

    // MARK: - Process & Network Helpers

    private struct CommandOutput {
        let exitCode: Int32
        let stdout: String
        let stderr: String

        var combinedOutputTail: String {
            let combined = [stdout, stderr]
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if combined.isEmpty { return "no output" }
            let lines = combined.components(separatedBy: .newlines)
            return lines.suffix(8).joined(separator: " | ")
        }
    }

    private func runCommandSynchronously(
        executable: URL,
        arguments: [String],
        environment: [String: String]? = nil
    ) -> CommandOutput {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment ?? cleanChildEnvironment

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        do {
            try process.run()
        } catch {
            return CommandOutput(exitCode: -1, stdout: "", stderr: error.localizedDescription)
        }

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        return CommandOutput(
            exitCode: process.terminationStatus,
            stdout: String(data: outData, encoding: .utf8) ?? "",
            stderr: String(data: errData, encoding: .utf8) ?? ""
        )
    }

    private func chooseAvailableTCPPort(preferred: UInt16, host: String, avoiding: Set<UInt16> = []) -> UInt16 {
        if !avoiding.contains(preferred) && isPortAvailable(port: preferred, type: SOCK_STREAM, host: host) {
            return preferred
        }
        for candidate in (preferred + 1)...(preferred + 50) {
            if !avoiding.contains(candidate) && isPortAvailable(port: candidate, type: SOCK_STREAM, host: host) {
                return candidate
            }
        }
        return findEphemeralTCPPort(host: host) ?? preferred
    }

    private func chooseAvailableDualPort(preferred: UInt16) -> UInt16 {
        if isPortAvailable(port: preferred, type: SOCK_STREAM, host: "0.0.0.0")
            && isPortAvailable(port: preferred, type: SOCK_DGRAM, host: "0.0.0.0") {
            return preferred
        }
        for candidate in (preferred + 2)...(preferred + 100) {
            if isPortAvailable(port: candidate, type: SOCK_STREAM, host: "0.0.0.0")
                && isPortAvailable(port: candidate, type: SOCK_DGRAM, host: "0.0.0.0") {
                return candidate
            }
        }
        return preferred
    }

    private func isPortAvailable(port: UInt16, type: Int32, host: String) -> Bool {
        let fd = socket(AF_INET, type, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        if type == SOCK_STREAM {
            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        inet_pton(AF_INET, host, &addr.sin_addr)

        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return bindResult == 0
    }

    private func findEphemeralTCPPort(host: String) -> UInt16? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        inet_pton(AF_INET, host, &addr.sin_addr)

        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else { return nil }

        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        guard nameRes == 0 else { return nil }
        return UInt16(bigEndian: bound.sin_port)
    }

    private func generateRandomPassword(length: Int) -> String {
        let chars = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        var result = ""
        result.reserveCapacity(length)
        for _ in 0..<length {
            var byte: UInt8 = 0
            _ = SecRandomCopyBytes(kSecRandomDefault, 1, &byte)
            result.append(chars[Int(byte) % chars.count])
        }
        return result
    }

    private func readTail(of url: URL, maxLines: Int) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        let fileSize = (try? handle.seekToEnd()) ?? 0
        let readSize: UInt64 = min(fileSize, 16384)
        try? handle.seek(toOffset: fileSize - readSize)
        let data = handle.readDataToEndOfFile()
        guard let text = String(data: data, encoding: .utf8) else { return "" }
        let lines = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return lines.suffix(maxLines).joined(separator: " | ")
    }
}

private enum ServiceError: LocalizedError {
    case missingBinary(String)
    case configuration(String)
    case processFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingBinary(let path):
            return "Missing bundled component: \(path)"
        case .configuration(let msg):
            return msg
        case .processFailed(let msg):
            return msg
        }
    }
}
