// ForgeServiceManager.swift
// Orttaai

import Combine
import CryptoKit
import Darwin
import Foundation
import os

/// Downloads, verifies, and manages the signed Apple Silicon Forge binary so
/// users can enable Forge directly from Model -> AI Features without a terminal.
@MainActor
final class ForgeServiceManager: ObservableObject {
    static let shared = ForgeServiceManager()

    // Forge's source repo is private; signed, notarized builds are published
    // to the public theoyinbooke/forge-releases repo so anyone can download them.
    static let releaseVersion = "4.2.0"
    static let releaseURL = URL(
        string: "https://github.com/theoyinbooke/forge-releases/releases/download/v4.2.0/forge-v4.2.0-macos-arm64.tar.gz"
    )!
    static let releaseSHA256 = "08e6042086b81ef3cdf80eefd6d0d617a0ef3b179d3959faf9ad27b230882941"
    static let releaseByteCount: Int64 = 2_640_063
    static let releaseSizeLabel = "2.6 MB"

    /// How long a started Forge has to answer `/health`.
    private static let readinessTimeout: Duration = .seconds(20)
    private static let remoteEndpointMessage =
        "Orttaai can only install and start Forge on this Mac (127.0.0.1). For Forge on another Mac, start it on that Mac."

    enum State: Equatable {
        case idle
        case downloading(progress: Double?)
        case installing
        case starting
        case running
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var statusMessage: String?
    /// An install, start or stop is under way. Set before the first await, so
    /// a second click can't run a second one alongside it.
    @Published private(set) var isBusy = false

    private var managedProcess: Process?
    private var logFileHandle: FileHandle?
    /// Rises with every launch and stop, so the termination handler of a
    /// process that was replaced or stopped can't clear its successor.
    private var processGeneration = 0

    private init() {}

    /// Forge targets Metal 4.0 on Apple Silicon running macOS 26+.
    var isSupportedMac: Bool {
        #if arch(arm64)
        return ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26
        #else
        return false
        #endif
    }

    var unsupportedReason: String? {
        #if !arch(arm64)
        return "Forge requires Apple Silicon (arm64). You can still connect to a Forge server on another Mac on your local network."
        #else
        let version = ProcessInfo.processInfo.operatingSystemVersion
        if version.majorVersion < 26 {
            return "Forge requires macOS 26 or later for Metal 4.0 (this Mac is running macOS \(version.majorVersion).\(version.minorVersion)). You can still connect to a Forge server on another Mac on your local network."
        }
        return nil
        #endif
    }

    var isWorking: Bool {
        if isBusy { return true }
        switch state {
        case .downloading, .installing, .starting: return true
        case .idle, .running, .failed: return false
        }
    }

    var downloadProgress: Double? {
        if case .downloading(let progress) = state {
            return progress
        }
        return nil
    }

    var errorMessage: String? {
        if case .failed(let message) = state {
            return message
        }
        return nil
    }

    var isManagedProcessRunning: Bool {
        managedProcess?.isRunning == true
    }

    var appSupportRoot: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("Orttaai", isDirectory: true)
    }

    var managedInstallDirectory: URL {
        appSupportRoot.appendingPathComponent("Forge", isDirectory: true)
    }

    var managedBinaryURL: URL {
        managedInstallDirectory.appendingPathComponent("forge", isDirectory: false)
    }

    var managedMetallibURL: URL {
        managedInstallDirectory.appendingPathComponent("forge_kernels.metallib", isDirectory: false)
    }

    var modelsDirectory: URL {
        appSupportRoot.appendingPathComponent("forge-models", isDirectory: true)
    }

    var radixCacheDirectory: URL {
        appSupportRoot.appendingPathComponent("forge-radix-cache", isDirectory: true)
    }

    /// Holds the release version once an install has passed its checks.
    private var versionMarkerURL: URL {
        managedInstallDirectory.appendingPathComponent("VERSION", isDirectory: false)
    }

    /// The managed server's process ID, to find it after a crash.
    private var pidFileURL: URL {
        managedInstallDirectory.appendingPathComponent("forge-server.pid", isDirectory: false)
    }

    private var logURL: URL {
        managedInstallDirectory.appendingPathComponent("forge-server.log", isDirectory: false)
    }

    /// Orttaai's own verified copy of this release is in place. Only that copy
    /// is ever run: another program named `forge` (Atlassian's Forge CLI, for
    /// one) may be on the PATH. An older managed copy counts as not installed,
    /// so Install fetches the current release.
    var isInstalled: Bool {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: managedBinaryURL.path),
              fm.fileExists(atPath: managedMetallibURL.path),
              let marker = try? String(contentsOf: versionMarkerURL, encoding: .utf8) else {
            return false
        }
        return marker.trimmingCharacters(in: .whitespacesAndNewlines) == Self.releaseVersion
    }

    /// An earlier Orttaai-managed Forge binary is installed and can be upgraded in place.
    var hasOlderManagedInstall: Bool {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: managedBinaryURL.path),
              let marker = try? String(contentsOf: versionMarkerURL, encoding: .utf8) else {
            return false
        }
        return marker.trimmingCharacters(in: .whitespacesAndNewlines) != Self.releaseVersion
    }

    func dismissError() {
        if case .failed = state {
            state = isManagedProcessRunning ? .running : .idle
            statusMessage = nil
        }
    }

    // MARK: - Launch

    /// At launch: stops a Forge left running by a crash or force quit of an
    /// earlier Orttaai. Then, when Forge is the AI provider and Orttaai's copy
    /// is installed, starts it if nothing answers yet, so polish, chat and
    /// memory work without opening Settings first.
    func prepareAtLaunch(forgeIsProvider: Bool, endpoint rawEndpoint: String) async {
        await stopOrphanedServer()
        let endpoint = ForgeClient.normalizedEndpoint(rawEndpoint)
        guard forgeIsProvider, unsupportedReason == nil,
              Self.loopbackHostAndPort(from: endpoint) != nil else {
            return
        }
        if isInstalled {
            await start(endpoint: endpoint)
        } else if hasOlderManagedInstall {
            await installAndStart(endpoint: endpoint)
        }
    }

    // MARK: - Install, start, stop

    /// Downloads the signed macOS ARM64 tarball, verifies SHA-256, extracts it,
    /// runs `forge info` preflight, and starts `forge serve` in zero-model idle mode.
    @discardableResult
    func installAndStart(endpoint rawEndpoint: String) async -> Bool {
        guard !isWorking else { return false }
        isBusy = true
        defer { isBusy = false }
        return await performInstallAndStart(endpoint: ForgeClient.normalizedEndpoint(rawEndpoint))
    }

    /// Starts Forge in zero-model idle mode on the configured loopback endpoint.
    @discardableResult
    func start(endpoint rawEndpoint: String) async -> Bool {
        guard !isWorking else { return false }
        isBusy = true
        defer { isBusy = false }
        return await performStart(endpoint: ForgeClient.normalizedEndpoint(rawEndpoint))
    }

    /// Stops the Forge that Orttaai started, without waiting for it to exit
    /// (used at quit). Its PID file stays until it has exited, so a Forge that
    /// outlives Orttaai is found and stopped at the next launch.
    func stop() {
        processGeneration += 1
        if let process = managedProcess, process.isRunning {
            process.terminate()
        } else {
            try? FileManager.default.removeItem(at: pidFileURL)
        }
        managedProcess = nil
        closeLog()
        if state == .running || state == .starting {
            state = .idle
        }
        statusMessage = nil
    }

    /// Stops the Forge that Orttaai started and waits briefly for it to exit,
    /// so a check right afterwards doesn't still find it answering.
    func stopAndWait() async {
        guard !isBusy else { return }
        let process = managedProcess
        stop()
        guard let process, process.isRunning else { return }
        isBusy = true
        statusMessage = "Stopping Forge…"
        defer {
            isBusy = false
            statusMessage = nil
        }
        await Self.waitForExit(process, timeout: .seconds(3))
    }

    private func performInstallAndStart(endpoint: String) async -> Bool {
        if let reason = unsupportedReason {
            fail(reason)
            return false
        }
        guard Self.loopbackHostAndPort(from: endpoint) != nil else {
            fail(Self.remoteEndpointMessage)
            return false
        }

        switch await LocalLLM.forgeClient.probe(baseURLString: endpoint, timeoutMs: 1_000) {
        case .forge:
            markReachable()
            return true
        case .otherServer:
            fail(ForgeClient.otherServerMessage(endpoint: endpoint))
            return false
        case .unreachable:
            break
        }

        if !isInstalled {
            do {
                try await downloadAndInstall()
            } catch {
                Logger.ai.error("Forge install failed: \(error.localizedDescription, privacy: .public)")
                fail(error.localizedDescription)
                return false
            }
        }
        return await performStart(endpoint: endpoint)
    }

    private func downloadAndInstall() async throws {
        let fm = FileManager.default
        let installDir = managedInstallDirectory
        let tempArchive = installDir.appendingPathComponent(".forge-v\(Self.releaseVersion).tar.gz.part")
        let stagingDir = installDir.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? fm.removeItem(at: tempArchive)
            try? fm.removeItem(at: stagingDir)
        }

        try fm.createDirectory(at: installDir, withIntermediateDirectories: true)
        try? fm.removeItem(at: tempArchive)

        state = .downloading(progress: 0)
        statusMessage = "Downloading Forge v\(Self.releaseVersion) (\(Self.releaseSizeLabel))…"

        var request = URLRequest(url: Self.releaseURL)
        request.timeoutInterval = 120

        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw Self.installError(code: code, "Forge download failed (HTTP \(code)).")
        }

        let expectedTotal = http.expectedContentLength > 0 ? http.expectedContentLength : Self.releaseByteCount
        fm.createFile(atPath: tempArchive.path, contents: nil)
        let handle = try FileHandle(forWritingTo: tempArchive)
        defer { try? handle.close() }

        var hasher = SHA256()
        var received: Int64 = 0
        var chunk = Data()
        chunk.reserveCapacity(65_536)

        for try await byte in bytes {
            chunk.append(byte)
            if chunk.count >= 65_536 {
                try handle.write(contentsOf: chunk)
                hasher.update(data: chunk)
                received += Int64(chunk.count)
                chunk.removeAll(keepingCapacity: true)
                let fraction = min(1.0, Double(received) / Double(max(expectedTotal, 1)))
                state = .downloading(progress: fraction)
            }
        }
        if !chunk.isEmpty {
            try handle.write(contentsOf: chunk)
            hasher.update(data: chunk)
            received += Int64(chunk.count)
            chunk.removeAll()
        }
        try handle.synchronize()
        try handle.close()

        state = .installing
        statusMessage = "Verifying Forge download…"

        let digestHex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard digestHex == Self.releaseSHA256 else {
            throw Self.installError(code: -2, "Checksum mismatch while verifying Forge download.")
        }

        statusMessage = "Extracting Forge…"
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        let tarResult = try await Self.runProcess(
            executable: URL(fileURLWithPath: "/usr/bin/tar"),
            arguments: ["-xzf", tempArchive.path, "-C", stagingDir.path],
            timeoutSeconds: 60
        )
        guard tarResult.exitCode == 0, !tarResult.timedOut else {
            let detail = tarResult.timedOut ? "it took too long." : tarResult.output
            throw Self.installError(code: Int(tarResult.exitCode), "Couldn't extract Forge archive: \(detail)")
        }

        let stagedBinary = stagingDir.appendingPathComponent("forge")
        let stagedMetallib = stagingDir.appendingPathComponent("forge_kernels.metallib")
        guard fm.fileExists(atPath: stagedBinary.path),
              fm.fileExists(atPath: stagedMetallib.path) else {
            throw Self.installError(code: -3, "Forge archive was missing expected runtime files.")
        }

        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stagedBinary.path)

        // Replace managed files cleanly. Until the checks below pass, the
        // install doesn't count as this release.
        try? fm.removeItem(at: versionMarkerURL)
        try? fm.removeItem(at: managedBinaryURL)
        try? fm.removeItem(at: managedMetallibURL)
        try fm.moveItem(at: stagedBinary, to: managedBinaryURL)
        try fm.moveItem(at: stagedMetallib, to: managedMetallibURL)
        let stagedInstallScript = stagingDir.appendingPathComponent("install_service.sh")
        if fm.fileExists(atPath: stagedInstallScript.path) {
            let targetScript = installDir.appendingPathComponent("install_service.sh")
            try? fm.removeItem(at: targetScript)
            try? fm.moveItem(at: stagedInstallScript, to: targetScript)
        }

        statusMessage = "Checking Apple Silicon Metal 4 GPU…"
        let preflight = try await Self.runProcess(
            executable: managedBinaryURL,
            arguments: ["info"],
            timeoutSeconds: 30
        )
        guard !preflight.timedOut else {
            throw Self.installError(code: -4, "Forge's GPU check didn't finish in time.")
        }
        guard preflight.exitCode == 0 else {
            throw Self.installError(
                code: Int(preflight.exitCode),
                "Forge GPU check failed: \(preflight.output.isEmpty ? "Metal 4 GPU not available." : preflight.output)"
            )
        }

        try Self.releaseVersion.write(to: versionMarkerURL, atomically: true, encoding: .utf8)
        Logger.ai.info("Installed Forge v\(Self.releaseVersion, privacy: .public) to \(self.managedBinaryURL.path, privacy: .public)")
    }

    private func performStart(endpoint: String) async -> Bool {
        if let reason = unsupportedReason {
            fail(reason)
            return false
        }
        guard let (host, port) = Self.loopbackHostAndPort(from: endpoint) else {
            fail(Self.remoteEndpointMessage)
            return false
        }

        switch await LocalLLM.forgeClient.probe(baseURLString: endpoint, timeoutMs: 1_000) {
        case .forge:
            markReachable()
            return true
        case .otherServer:
            fail(ForgeClient.otherServerMessage(endpoint: endpoint))
            return false
        case .unreachable:
            break
        }

        guard isInstalled else {
            fail("Forge isn't installed yet.")
            return false
        }

        // A managed Forge that stopped answering is replaced: let it release
        // the port first.
        let previous = managedProcess
        stop()
        if let previous {
            await Self.waitForExit(previous, timeout: .seconds(3))
        }

        let fm = FileManager.default
        do {
            try fm.createDirectory(at: managedInstallDirectory, withIntermediateDirectories: true)
            try fm.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
            try fm.createDirectory(at: radixCacheDirectory, withIntermediateDirectories: true)

            fm.createFile(atPath: logURL.path, contents: nil)
            let logHandle = try FileHandle(forWritingTo: logURL)
            try logHandle.truncate(atOffset: 0)
            logFileHandle = logHandle

            let process = Process()
            process.executableURL = managedBinaryURL
            process.arguments = [
                "serve",
                "--models-dir", modelsDirectory.path,
                "--cache-dir", radixCacheDirectory.path,
                "--host", host,
                "--port", "\(port)",
                "--no-tailscale",
                "--no-config",
            ]
            process.standardOutput = logHandle
            process.standardError = logHandle
            processGeneration += 1
            let generation = processGeneration
            process.terminationHandler = { [weak self] exited in
                let pid = exited.processIdentifier
                Task { @MainActor [weak self] in
                    self?.managedProcessExited(generation: generation, pid: pid)
                }
            }

            state = .starting
            statusMessage = "Starting Forge on \(host):\(port)…"
            try process.run()
            managedProcess = process
            try? "\(process.processIdentifier)".write(to: pidFileURL, atomically: true, encoding: .utf8)

            let deadline = ContinuousClock.now + Self.readinessTimeout
            while ContinuousClock.now < deadline {
                if !process.isRunning {
                    let tail = Self.readLogTail(at: logURL)
                    let reason = tail.isEmpty ? "Forge exited immediately (status \(process.terminationStatus))." : tail
                    stop()
                    fail(reason)
                    return false
                }
                if case .forge = await LocalLLM.forgeClient.probe(baseURLString: endpoint, timeoutMs: 800) {
                    state = .running
                    statusMessage = nil
                    Logger.ai.info("Started managed Forge server on \(host, privacy: .public):\(port)")
                    return true
                }
                try? await Task.sleep(for: .milliseconds(250))
            }

            stop()
            await Self.waitForExit(process, timeout: .seconds(3))
            fail("Forge did not become ready in time on \(host):\(port).")
            return false
        } catch {
            stop()
            Logger.ai.error("Failed to start Forge: \(error.localizedDescription, privacy: .public)")
            fail("Couldn't start Forge: \(error.localizedDescription)")
            return false
        }
    }

    private func managedProcessExited(generation: Int, pid: pid_t) {
        removePIDFile(ifItNames: pid)
        guard generation == processGeneration else { return }
        managedProcess = nil
        closeLog()
        if state == .running || state == .starting {
            state = .idle
        }
    }

    private func removePIDFile(ifItNames pid: pid_t) {
        guard let text = try? String(contentsOf: pidFileURL, encoding: .utf8),
              pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) == pid else {
            return
        }
        try? FileManager.default.removeItem(at: pidFileURL)
    }

    /// A Forge that Orttaai started keeps running if Orttaai crashed or was
    /// force quit. Stop it, so this launch owns the server it manages. Only a
    /// process running Orttaai's own Forge binary is ever stopped.
    private func stopOrphanedServer() async {
        guard managedProcess == nil,
              let text = try? String(contentsOf: pidFileURL, encoding: .utf8) else {
            return
        }
        try? FileManager.default.removeItem(at: pidFileURL)
        guard let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1,
              let path = Self.executablePath(of: pid),
              URL(fileURLWithPath: path).resolvingSymlinksInPath().path
                == managedBinaryURL.resolvingSymlinksInPath().path else {
            return
        }
        Logger.ai.info("Stopping a Forge server left running by an earlier Orttaai (pid \(pid))")
        kill(pid, SIGTERM)
        let deadline = ContinuousClock.now + .seconds(3)
        while kill(pid, 0) == 0, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        if kill(pid, 0) == 0 {
            kill(pid, SIGKILL)
        }
    }

    private func markReachable() {
        state = isManagedProcessRunning ? .running : .idle
        statusMessage = nil
    }

    private func fail(_ message: String) {
        state = .failed(message)
        statusMessage = nil
    }

    private func closeLog() {
        try? logFileHandle?.close()
        logFileHandle = nil
    }

    // MARK: - Helpers

    nonisolated static func loopbackHostAndPort(from endpoint: String) -> (host: String, port: Int)? {
        let trimmed = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = trimmed.isEmpty ? ForgeClient.defaultEndpoint : trimmed
        guard let url = URL(string: raw),
              let host = url.host?.lowercased() else {
            return nil
        }
        let bindHost: String
        switch host {
        case "127.0.0.1", "localhost":
            bindHost = "127.0.0.1"
        case "::1", "[::1]":
            bindHost = "::1"
        default:
            return nil
        }
        let port = url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 8080)
        guard (1...65_535).contains(port) else { return nil }
        return (bindHost, port)
    }

    nonisolated private static func installError(code: Int, _ message: String) -> NSError {
        NSError(domain: "ForgeServiceManager", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private static func waitForExit(_ process: Process, timeout: Duration) async {
        let deadline = ContinuousClock.now + timeout
        while process.isRunning, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }
    }

    /// Runs a short helper process (tar, `forge info`), stopping it if it
    /// takes longer than `timeoutSeconds`.
    nonisolated private static func runProcess(
        executable: URL,
        arguments: [String],
        timeoutSeconds: TimeInterval
    ) async throws -> (exitCode: Int32, output: String, timedOut: Bool) {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = executable
                process.arguments = arguments
                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = pipe
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                let timeout = ForgeTimeoutFlag()
                let watchdog = DispatchWorkItem {
                    guard process.isRunning else { return }
                    timeout.fire()
                    process.terminate()
                    DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                        if process.isRunning {
                            kill(process.processIdentifier, SIGKILL)
                        }
                    }
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSeconds, execute: watchdog)
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                watchdog.cancel()
                let text = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                continuation.resume(returning: (process.terminationStatus, text, timeout.didFire))
            }
        }
    }

    nonisolated private static func executablePath(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }

    nonisolated private static func readLogTail(at url: URL) -> String {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        let lines = text
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return lines.suffix(3).joined(separator: " · ")
    }
}

/// Set once by `runProcess`'s watchdog when it had to stop a helper process.
nonisolated private final class ForgeTimeoutFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    func fire() {
        lock.lock()
        fired = true
        lock.unlock()
    }

    var didFire: Bool {
        lock.lock()
        defer { lock.unlock() }
        return fired
    }
}
