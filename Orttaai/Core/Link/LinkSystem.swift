// LinkSystem.swift
// Orttaai
//
// The Mac's side of finding it on the network for Orttaai Link: its names and
// home-network addresses, the Tailscale app's name for it, and the Bonjour
// advertisement. From My Local AI Link's MacSystem.

import Foundation
import os
import SystemConfiguration

enum LinkMacNames {
    /// "Mac Studio", as set in System Settings › General › Sharing.
    static var computerName: String {
        (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? Host.current().localizedName ?? "This Mac"
    }

    /// "Mac-Studio.local".
    static var localHostName: String? {
        (SCDynamicStoreCopyLocalHostName(nil) as String?).map { "\($0).local" }
    }

    /// IPv4 addresses on the home network: Wi-Fi and Ethernet first, never
    /// loopback, link-local or Tailscale's 100.64/10.
    static var lanAddresses: [String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var found: [(name: String, address: String)] = []
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let entry = pointer.pointee
            guard let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  (entry.ifa_flags & UInt32(IFF_UP)) != 0, (entry.ifa_flags & UInt32(IFF_LOOPBACK)) == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let text = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            let parts = text.split(separator: ".").compactMap { Int($0) }
            guard parts.count == 4, parts[0] != 169, !(parts[0] == 100 && (64...127).contains(parts[1])) else { continue }
            found.append((String(cString: entry.ifa_name), text))
        }
        return found.sorted { ($0.name.hasPrefix("en") ? 0 : 1, $0.name) < ($1.name.hasPrefix("en") ? 0 : 1, $1.name) }.map(\.address)
    }
}

/// The Tailscale app on this Mac, read through its command-line tool.
enum LinkTailscaleApp {
    static let cli = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"

    /// This Mac's MagicDNS name ("mac-studio.tail1b0ba8.ts.net") while
    /// Tailscale runs.
    static func dnsName() async -> String? {
        guard FileManager.default.isExecutableFile(atPath: cli) else { return nil }
        return await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: cli)
            process.arguments = ["status", "--json"]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  object["BackendState"] as? String == "Running",
                  let me = object["Self"] as? [String: Any],
                  var name = me["DNSName"] as? String, !name.isEmpty else { return nil }
            if name.hasSuffix(".") { name.removeLast() }
            return name
        }.value
    }
}

/// Advertises Orttaai Link as `_orttaai._tcp`, so devices find the Mac with
/// no typing.
@MainActor
final class LinkBonjourAdvertiser: NSObject, NetServiceDelegate {
    private var service: NetService?
    private var published: (name: String, port: Int)?
    private let logger = Logger(subsystem: "com.orttaai.link", category: "bonjour")

    func advertise(name: String, port: Int, record: [String: String], force: Bool = false) {
        if force || published?.name != name || published?.port != port {
            service?.stop()
            let service = NetService(domain: "local.", type: "_orttaai._tcp.", name: name, port: Int32(port))
            service.delegate = self
            service.publish()
            self.service = service
            published = (name, port)
        }
        service?.setTXTRecord(NetService.data(fromTXTRecord: record.mapValues { Data($0.utf8) }))
    }

    func stop() {
        service?.stop()
        service = nil
        published = nil
    }

    nonisolated func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) {
        Task { @MainActor [weak self] in
            guard let self, self.service === sender else { return }
            self.published = nil
            self.logger.warning("Bonjour advertisement failed: \(errorDict, privacy: .public)")
        }
    }
}

/// Lightweight UDP LAN discovery responder on port 47822.
///
/// Windows PCs on the same Wi-Fi often miss mDNS multicast (`224.0.0.251:5353`)
/// because of Windows Defender Firewall (Public Wi-Fi), `dnscache` port-5353
/// contention, or router Ethernet-to-Wi-Fi multicast filtering. When a PC
/// broadcasts `"ORTTAAI_PING_1"` to UDP 47822, this responder sends a direct
/// unicast JSON reply back to the requester's socket (which stateful Windows
/// Firewall allows automatically).
///
/// It answers only devices on this Mac's own networks (private, link-local,
/// Tailscale and loopback IPv4 addresses), and at most
/// `maxRepliesPerSecond` times a second, so it can't be used to send its
/// reply to an address on the internet.
nonisolated final class LinkUdpDiscoveryResponder: @unchecked Sendable {
    static let port: UInt16 = 47822
    private static let probePrefix = Data("ORTTAAI_PING_1".utf8)
    /// Replies allowed in any one second, across all senders.
    static let maxRepliesPerSecond = 20
    /// Datagrams read per wake-up, so a flood can't hold the queue.
    private static let maxReadsPerEvent = 64

    private nonisolated struct ReplyPayload: Encodable {
        let id: String
        let name: String
        let fp: String
        let hosts: [String]
        let port: Int
        let linking: Bool
    }

    private let queue = DispatchQueue(label: "com.orttaai.link.udpDiscovery", qos: .utility)
    private let lock = NSLock()
    /// Guarded by `lock`.
    private var payloadData: Data?
    // Used only on `queue`.
    private var sockFD: Int32 = -1
    private var source: DispatchSourceRead?
    private var replyWindowStart: UInt64 = 0
    private var repliesInWindow = 0

    func update(id: String, name: String, fingerprint: String, hosts: [String], port: Int, linking: Bool, forceRestart: Bool = false) {
        let payload = ReplyPayload(
            id: id,
            name: name,
            fp: fingerprint.lowercased(),
            hosts: hosts,
            port: port,
            linking: linking
        )
        let encoded = try? JSONEncoder().encode(payload)
        lock.lock()
        payloadData = encoded
        lock.unlock()
        queue.async { [weak self] in
            guard let self else { return }
            self.ensureListening(forceRestart: forceRestart)
        }
    }

    func stop() {
        lock.lock()
        payloadData = nil
        lock.unlock()
        queue.async { [weak self] in
            guard let self else { return }
            // The source's cancel handler closes the socket once the source
            // has stopped reading from it.
            self.source?.cancel()
            self.source = nil
            self.sockFD = -1
        }
    }

    /// Whether `address` belongs to this Mac's own networks: private
    /// (10/8, 172.16/12, 192.168/16), link-local (169.254/16), carrier-grade
    /// NAT as Tailscale uses (100.64/10) or loopback (127/8).
    static func isLocalNetworkSender(_ address: in_addr) -> Bool {
        let ip = UInt32(bigEndian: address.s_addr)
        let first = ip >> 24
        let second = (ip >> 16) & 0xFF
        switch first {
        case 10, 127: return true
        case 172: return (16...31).contains(second)
        case 192: return second == 168
        case 169: return second == 254
        case 100: return (64...127).contains(second)
        default: return false
        }
    }

    private func ensureListening(forceRestart: Bool = false) {
        guard forceRestart || sockFD < 0 else { return }
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        // Broadcasts reach only a socket bound to every address; the sender
        // check in `drainIncoming` limits who gets an answer.
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = Self.port.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_ANY)

        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            close(fd)
            return
        }

        let previousSource = source
        sockFD = fd
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        src.setEventHandler { [weak self] in
            self?.drainIncoming(fd: fd)
        }
        src.setCancelHandler {
            close(fd)
        }
        src.resume()
        source = src
        previousSource?.cancel()
    }

    private func drainIncoming(fd: Int32) {
        guard fd == sockFD else { return }
        var buf = [UInt8](repeating: 0, count: 256)
        for _ in 0..<Self.maxReadsPerEvent {
            var sender = sockaddr_storage()
            var senderLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let n = withUnsafeMutablePointer(to: &sender) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    recvfrom(fd, &buf, buf.count, 0, sa, &senderLen)
                }
            }
            if n <= 0 { break }
            guard Data(buf[0..<n]).starts(with: Self.probePrefix),
                  sender.ss_family == sa_family_t(AF_INET) else { continue }
            let senderAddress = withUnsafePointer(to: &sender) { ptr in
                ptr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            }
            guard Self.isLocalNetworkSender(senderAddress), takeReplyToken() else { continue }
            lock.lock()
            let reply = payloadData
            lock.unlock()
            guard let reply else { continue }
            _ = reply.withUnsafeBytes { bytes in
                withUnsafePointer(to: &sender) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        sendto(fd, bytes.baseAddress, bytes.count, 0, sa, senderLen)
                    }
                }
            }
        }
    }

    /// Spends one of this second's replies, if any are left.
    private func takeReplyToken() -> Bool {
        let now = DispatchTime.now().uptimeNanoseconds
        if now - replyWindowStart >= 1_000_000_000 {
            replyWindowStart = now
            repliesInWindow = 0
        }
        guard repliesInWindow < Self.maxRepliesPerSecond else { return false }
        repliesInWindow += 1
        return true
    }
}
