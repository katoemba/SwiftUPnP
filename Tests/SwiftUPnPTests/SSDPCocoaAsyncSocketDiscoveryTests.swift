//
//  SSDPCocoaAsyncSocketDiscoveryTests.swift
//

import XCTest
import CocoaAsyncSocket
@testable import SwiftUPnP

private final class SpyCocoaAsyncSocketDiscovery: SSDPCocoaAsyncSocketDiscovery {
    var receivedMessages: [(SSDPMessageType, [String: String])] = []
    var onMessage: (() -> Void)?

    override func handleSSDPMessage(_ messageType: SSDPMessageType, headers: [String: String]) {
        receivedMessages.append((messageType, headers))
        onMessage?()
    }
}

private final class MockSSDPResponder: NSObject, GCDAsyncUdpSocketDelegate {
    private let socket: GCDAsyncUdpSocket
    var receivedPackets: [(data: Data, address: Data)] = []
    var onReceive: ((Data, Data) -> Void)?

    override init() {
        self.socket = GCDAsyncUdpSocket(delegate: nil, delegateQueue: .main)
        super.init()
        self.socket.setDelegate(self)
        self.socket.setIPv4Enabled(true)
        self.socket.setIPv6Enabled(false)
    }

    func startListeningMulticast() throws {
        try socket.enableReusePort(true)
        try socket.enableBroadcast(true)
        try socket.bind(toPort: 1900)
        try socket.joinMulticastGroup("239.255.255.250")
        try socket.beginReceiving()
    }

    func sendUnicast(_ data: Data, to address: Data) {
        socket.send(data, toAddress: address, withTimeout: 1, tag: 0)
    }

    func sendMulticast(_ data: Data) {
        socket.send(data, toHost: "239.255.255.250", port: 1900, withTimeout: 1, tag: 0)
    }

    func close() {
        socket.close()
    }

    func udpSocket(_ sock: GCDAsyncUdpSocket, didReceive data: Data, fromAddress address: Data, withFilterContext filterContext: Any?) {
        receivedPackets.append((data, address))
        onReceive?(data, address)
    }
}

final class SSDPCocoaAsyncSocketDiscoveryTests: XCTestCase {
    private let rendererType = "urn:schemas-upnp-org:device:MediaRenderer:1"
    private let usn = "uuid:12345678-1234-1234-1234-123456789abc::urn:schemas-upnp-org:device:MediaRenderer:1"

    func testSearchRequestUsesMX1WhileBaseUsesMX3() throws {
        let baseDiscovery = SSDPDiscovery()
        let baseData = try XCTUnwrap(baseDiscovery.searchRequestData(forType: rendererType))
        let baseText = try XCTUnwrap(String(data: baseData, encoding: .utf8))
        XCTAssertTrue(baseText.contains("MX: 3\r\n"), "Expected base SSDPDiscovery to keep MX: 3")

        let discovery = SSDPCocoaAsyncSocketDiscovery()
        let data = try XCTUnwrap(discovery.searchRequestData(forType: rendererType))
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))

        XCTAssertTrue(text.contains("MX: 1\r\n"), "Expected MX: 1 for fast device discovery")
        XCTAssertTrue(text.contains("ST: \(rendererType)\r\n"))
    }

    func testUnicastSearchResponseIsReceivedImmediately() throws {
        let responder = MockSSDPResponder()
        do {
            try responder.startListeningMulticast()
        } catch {
            throw XCTSkip("Multicast port 1900 unavailable in this environment: \(error)")
        }
        defer { responder.close() }

        let discovery = SpyCocoaAsyncSocketDiscovery()
        defer { discovery.stopDiscovery() }

        let responseReceived = expectation(description: "Unicast 200 OK response received")

        responder.onReceive = { [weak responder] data, senderAddress in
            guard let text = String(data: data, encoding: .utf8),
                  text.hasPrefix("M-SEARCH * HTTP/1.1"),
                  text.contains(self.rendererType) else { return }

            let reply = [
                "HTTP/1.1 200 OK",
                "CACHE-CONTROL: max-age=1800",
                "LOCATION: http://127.0.0.1",
                "ST: \(self.rendererType)",
                "USN: \(self.usn)",
                "",
                ""
            ].joined(separator: "\r\n")

            if let replyData = reply.data(using: .utf8) {
                responder?.sendUnicast(replyData, to: senderAddress)
            }
        }

        discovery.onMessage = {
            if discovery.receivedMessages.contains(where: { $0.0 == .searchResponse && $0.1["usn"] == self.usn }) {
                responseReceived.fulfill()
            }
        }

        try discovery.startDiscovery(forTypes: [rendererType])
        discovery.searchRequest()

        wait(for: [responseReceived], timeout: 2.0)
    }

    func testSearchRequestSendsInitialBurstWithinOneSecond() throws {
        let responder = MockSSDPResponder()
        do {
            try responder.startListeningMulticast()
        } catch {
            throw XCTSkip("Multicast port 1900 unavailable in this environment: \(error)")
        }
        defer { responder.close() }

        let discovery = SpyCocoaAsyncSocketDiscovery()
        defer { discovery.stopDiscovery() }

        let burstReceived = expectation(description: "At least 3 M-SEARCH burst packets received within 1.2s")
        var matchingCount = 0

        responder.onReceive = { data, _ in
            guard let text = String(data: data, encoding: .utf8),
                  text.hasPrefix("M-SEARCH * HTTP/1.1"),
                  text.contains(self.rendererType) else { return }
            matchingCount += 1
            if matchingCount == 3 {
                burstReceived.fulfill()
            }
        }

        try discovery.startDiscovery(forTypes: [rendererType])
        discovery.searchRequest()

        wait(for: [burstReceived], timeout: 1.5)
    }
}
