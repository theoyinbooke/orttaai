// LinkUdpDiscoveryTests.swift
// OrttaaiTests

import Darwin
import XCTest
@testable import Orttaai

final class LinkUdpDiscoveryTests: XCTestCase {
    private func answers(_ ip: String) -> Bool {
        var address = in_addr()
        XCTAssertEqual(inet_pton(AF_INET, ip, &address), 1, ip)
        return LinkUdpDiscoveryResponder.isLocalNetworkSender(address)
    }

    func testAnswersDevicesOnThisMacsOwnNetworks() {
        for ip in [
            "10.0.0.5", "10.255.255.254",
            "172.16.0.1", "172.31.255.254",
            "192.168.1.20",
            "169.254.10.10",
            "100.64.0.1", "100.127.255.1",
            "127.0.0.1",
        ] {
            XCTAssertTrue(answers(ip), ip)
        }
    }

    func testIgnoresInternetAddresses() {
        for ip in [
            "8.8.8.8", "1.1.1.1", "203.0.113.9",
            "172.15.255.255", "172.32.0.1",
            "192.167.1.1", "192.169.0.1",
            "169.253.1.1",
            "100.63.255.255", "100.128.0.1",
            "0.0.0.0", "255.255.255.255",
        ] {
            XCTAssertFalse(answers(ip), ip)
        }
    }
}
