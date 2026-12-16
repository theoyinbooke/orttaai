// LinkController.swift
// Orttaai
//
// Orttaai Link on this Mac: runs the HTTPS service linked devices sync with
// (Orttaai for Windows and Linux, Orttakey for Android), advertises it on the
// home network, opens linking sessions, and keeps what Settings › Devices
// shows. It runs once a device is linked, or while the Link window is open.
// The contract is docs/orttaai-link-protocol.md.

import AppKit
import Foundation
import Network
import Observation
import OrttaaiLink
import OrttaaiSyncCore
import os

@MainActor
@Observable
final class LinkController {
    static let shared = LinkController()

    enum State: Equatable {
        case off
        case starting
        case running(port: Int)
        case failed(String)
    }

    private(set) var state: State = .off
    private(set) var devices: [LinkedDevice] = []
    /// Each linked device's own dictations, counted here.
    private(set) var totals: [String: DeviceTotals] = [:]
    private(set) var session: LinkingSession?
    private(set) var linkingURL: URL?
    /// The name devices reach this Mac by over Tailscale, when it has one.
    private(set) var tailscaleName: String?
    private(set) var addresses: [String] = []
    let computerName = LinkMacNames.computerName
    /// The Link a Device window is open: it renews the code itself, and an
    /// expired code isn't a reason to stop.
    var isLinkWindowOpen = false {
        didSet {
            if !isLinkWindowOpen, let current = session {
                scheduleSessionExpiry(for: current)
            }
        }
    }

    var isRunning: Bool { if case .running = state { true } else { false } }

    @ObservationIgnored private var server: LinkServer?
    @ObservationIgnored private var host: MacLinkHost?
    @ObservationIgnored private let bonjour = LinkBonjourAdvertiser()
    @ObservationIgnored private let udpDiscovery = LinkUdpDiscoveryResponder()
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    @ObservationIgnored private let pathMonitorQueue = DispatchQueue(label: "com.orttaai.link.pathMonitor", qos: .utility)
    @ObservationIgnored private var networkRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var sessionExpiryTask: Task<Void, Never>?
    private struct AdvertisedState: Equatable {
        let port: Int
        let host: String
        let addresses: [String]
        let linking: Bool
    }

    @ObservationIgnored private var totalsTask: Task<Void, Never>?
    @ObservationIgnored private var lastAdvertisedState: AdvertisedState?
    @ObservationIgnored private let logger = Logger(subsystem: "com.orttaai.link", category: "controller")

    static var supportDirectory: URL {
        URL.applicationSupportDirectory.appending(path: "Orttaai/Link", directoryHint: .isDirectory)
    }

    private var isTesting: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    private init() {}

    // MARK: Running

    /// At launch: serve when a device is linked.
    func startIfNeeded() async {
        guard !isTesting else { return }
        let store = LinkedDeviceStore(directory: Self.supportDirectory)
        guard await !store.devices.isEmpty else { return }
        await start()
    }

    func start() async {
        guard server == nil, state != .starting else { return }
        state = .starting
        do {
            let database = try DatabaseManager()
            let device = ArchiveSyncController.deviceInfo()
            let host = MacLinkHost(dbQueue: database.dbQueue, device: device)
            let devices = LinkedDeviceStore(directory: Self.supportDirectory)
            let server = LinkServer(
                macDeviceID: device.deviceID, name: computerName,
                appVersion: device.appVersion ?? "unknown",
                identity: try LinkIdentity.loadOrCreate(in: Self.supportDirectory),
                devices: devices, host: host
            )
            try await server.start()
            self.server = server
            self.host = host
            await devices.onChange { list in Task { @MainActor in self.devicesChanged(list) } }
            ArchiveSyncController.shared.onArchiveChanged = { [weak self] in self?.archiveChanged() }
            state = .running(port: await server.port ?? LinkProtocol.defaultPort)
            await refreshNetwork()
            startNetworkMonitor()
        } catch {
            logger.error("Orttaai Link couldn't start: \(error.localizedDescription, privacy: .public)")
            state = .failed("Orttaai couldn't open its Link port: \(error.localizedDescription)")
        }
    }

    func stop() async {
        stopNetworkMonitor()
        sessionExpiryTask?.cancel()
        sessionExpiryTask = nil
        lastAdvertisedState = nil
        await server?.stop()
        server = nil
        host = nil
        bonjour.stop()
        udpDiscovery.stop()
        session = nil
        linkingURL = nil
        state = .off
    }

    // MARK: Linking

    /// Opens a 5-minute linking session: a code to type on a PC, a QR code
    /// for a phone.
    func openLinking() async {
        sessionExpiryTask?.cancel()
        sessionExpiryTask = nil
        await start()
        guard let server else { return }
        let opened = await server.desk.open()
        session = opened
        scheduleSessionExpiry(for: opened)
        await refreshNetwork()
        linkingURL = await server.linkingURL(for: opened, hosts: linkHosts)
    }

    func closeLinking() async {
        sessionExpiryTask?.cancel()
        sessionExpiryTask = nil
        await server?.desk.close()
        session = nil
        linkingURL = nil
        await advertise()
        if devices.isEmpty { await stop() }
    }

    func remove(_ device: LinkedDevice) async {
        await server?.devices.remove(device.id)
    }

    func rename(_ device: LinkedDevice, to name: String) async {
        await server?.devices.rename(device.id, to: name)
    }

    // MARK: Changes

    private func devicesChanged(_ list: [LinkedDevice]) {
        let newest = list.map(\.linkedAt).max()
        let newlyLinked = newest.map { newest in !devices.contains { $0.linkedAt >= newest } } ?? false
        devices = list.sorted { $0.linkedAt < $1.linkedAt }
        // A device just linked with the code: the session is used up.
        if newlyLinked, session != nil {
            sessionExpiryTask?.cancel()
            sessionExpiryTask = nil
            session = nil
            linkingURL = nil
            Task { await advertise() }
        }
        refreshTotals()
    }

    private func archiveChanged() {
        Task { await server?.notifyChanged() }
        refreshTotals()
    }

    private func refreshTotals() {
        totalsTask?.cancel()
        totalsTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self, let host = self.host else { return }
            let ids = self.devices.map(\.id)
            let totals = await Task.detached { (try? host.deviceTotals(ids)) ?? [:] }.value
            self.totals = totals
        }
    }

    #if DEBUG
    /// Sample state for rendering the Devices page in tests.
    func showPreview(devices: [LinkedDevice], totals: [String: DeviceTotals], tailscaleName: String?, session: LinkingSession? = nil, url: URL? = nil) {
        self.session = session
        self.linkingURL = url
        self.devices = devices
        self.totals = totals
        self.tailscaleName = tailscaleName
        state = .running(port: LinkProtocol.defaultPort)
    }
    #endif

    // MARK: Network

    /// Addresses a device tries at home: LAN addresses, then the .local name.
    private var linkHosts: [String] {
        addresses + [LinkMacNames.localHostName].compactMap { $0 }
    }

    /// Event-driven network change monitoring (Wi-Fi, Ethernet, Tailscale utun)
    /// replacing the idle 15-second polling loop.
    private func startNetworkMonitor() {
        stopNetworkMonitor()
        let monitor = NWPathMonitor()
        let isInitialPath = OSAllocatedUnfairLock(initialState: true)
        monitor.pathUpdateHandler = { [weak self] _ in
            let skip = isInitialPath.withLock { initial -> Bool in
                if initial {
                    initial = false
                    return true
                }
                return false
            }
            guard !skip else { return }
            Task { @MainActor [weak self] in
                self?.scheduleNetworkRefresh()
            }
        }
        monitor.start(queue: pathMonitorQueue)
        pathMonitor = monitor
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleNetworkRefresh(force: true)
            }
        }
    }

    private func stopNetworkMonitor() {
        pathMonitor?.cancel()
        pathMonitor = nil
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        networkRefreshTask?.cancel()
        networkRefreshTask = nil
    }

    private func scheduleNetworkRefresh(force: Bool = false) {
        networkRefreshTask?.cancel()
        networkRefreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self, self.isRunning else { return }
            await self.refreshNetwork(force: force)
        }
    }

    /// One-shot timer that closes an unattended linking session when it
    /// expires, re-checking wall-clock time across Mac sleep or NTP adjustments.
    private func scheduleSessionExpiry(for opened: LinkingSession) {
        sessionExpiryTask?.cancel()
        let targetCode = opened.code
        sessionExpiryTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, let current = self.session, current.code == targetCode else { return }
                let remaining = current.expires.timeIntervalSinceNow
                if remaining > 0 {
                    try? await Task.sleep(for: .seconds(remaining + 0.25))
                    continue
                }
                if !self.isLinkWindowOpen {
                    await self.closeLinking()
                }
                return
            }
        }
    }

    private func refreshNetwork(force: Bool = false) async {
        addresses = LinkMacNames.lanAddresses
        let name = await LinkTailscaleApp.dnsName()
        if name != tailscaleName {
            tailscaleName = name
            await server?.setTailscaleName(name)
        }
        await advertise(force: force)
    }

    private func advertise(force: Bool = false) async {
        guard let server, let port = await server.port else {
            lastAdvertisedState = nil
            bonjour.stop()
            udpDiscovery.stop()
            return
        }
        let host = LinkMacNames.localHostName ?? ""
        let linking = session != nil
        let nextState = AdvertisedState(port: port, host: host, addresses: addresses, linking: linking)
        if !force && lastAdvertisedState == nextState {
            return
        }
        let record = await server.bonjourRecord(host: host, addresses: addresses, linking: linking)
        bonjour.advertise(name: computerName, port: port, record: record, force: force)
        let udpHosts = addresses + (host.isEmpty ? [] : [host])
        udpDiscovery.update(
            id: server.macDeviceID,
            name: computerName,
            fingerprint: server.identity.fingerprint,
            hosts: udpHosts,
            port: port,
            linking: linking,
            forceRestart: force
        )
        lastAdvertisedState = nextState
    }
}
