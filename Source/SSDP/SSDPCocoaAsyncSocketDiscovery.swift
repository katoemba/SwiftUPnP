//
//  SSDPCocoaAsyncSocketDiscovery.swift
//
//  Copyright (c) 2023 Katoemba Software, (https://rigelian.net/)
//
//  Permission is hereby granted, free of charge, to any person obtaining a copy
//  of this software and associated documentation files (the "Software"), to deal
//  in the Software without restriction, including without limitation the rights
//  to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//  copies of the Software, and to permit persons to whom the Software is
//  furnished to do so, subject to the following conditions:
//
//  The above copyright notice and this permission notice shall be included in all
//  copies or substantial portions of the Software.
//
//  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//  IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//  FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//  AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//  LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//  OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
//  SOFTWARE.
//
//  Created by Berrie Kremers on 03/03/2022.
//

import Foundation
import Combine
import CocoaAsyncSocket
import Network
import os.log

class SSDPCocoaAsyncSocketDiscovery: SSDPDiscovery {
    /// Multicast socket bound to port 1900 for receiving passive NOTIFY announcements (ssdp:alive / ssdp:byebye).
    private var multicastSocket: GCDAsyncUdpSocket?
    /// Dedicated IPv4 unicast socket bound to an ephemeral port (0) for sending M-SEARCH requests and reliably receiving 200 OK responses.
    private var unicastSearchSocket: GCDAsyncUdpSocket?
    /// Bumped on every start and stop, so work scheduled for an earlier session (repeated searches, reopening the
    /// socket) is dropped.
    private var generation = 0
    private var pathMonitor: NWPathMonitor?
    /// The pending reopen, so that a burst of network changes leads to one reopen.
    private var reopenWorkItem: DispatchWorkItem?
    /// The repeated searches of the last searchRequest.
    private var searchWorkItems = [DispatchWorkItem]()

    func startDiscovery(forTypes types: [String]) throws {
        guard multicastSocket == nil && unicastSearchSocket == nil else {
            throw UPnPError.alreadyConnected
        }

        self.types = types
        generation += 1
        startMonitoringNetworkChanges()
        do {
            try openSockets()
        } catch {
            // Typically there is no network yet (e.g. the app starts before Wi-Fi is up). Keep trying, rather than
            // not discovering anything for the rest of the session.
            Logger.swiftUPnP.error("Could not open the SSDP socket: \(error.localizedDescription, privacy: .public)")
            reopenSocket(after: 3)
        }
    }

    func stopDiscovery() {
        generation += 1
        reopenWorkItem?.cancel()
        reopenWorkItem = nil
        searchWorkItems.forEach { $0.cancel() }
        searchWorkItems = []
        pathMonitor?.cancel()
        pathMonitor = nil
        types = []

        if let multicastSocket {
            // Cleared before closing, so the close callback knows the socket was closed on purpose.
            self.multicastSocket = nil
            try? multicastSocket.leaveMulticastGroup(multicastGroupAddress, onInterface: "en0")
            try? multicastSocket.leaveMulticastGroup(multicastGroupAddress)
            multicastSocket.close()
        }

        if let unicastSearchSocket {
            self.unicastSearchSocket = nil
            unicastSearchSocket.close()
        }
    }

    func searchRequest() {
        sendSearchRequests()

        // A single M-SEARCH over UDP is easily lost, and fails outright while the system is still asking for access
        // to the local network. Send an initial burst followed by a follow-up check.
        searchWorkItems.forEach { $0.cancel() }
        searchWorkItems = [0.35, 0.7, 2.5].map { delay in
            let workItem = DispatchWorkItem { [weak self] in
                self?.sendSearchRequests()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
            return workItem
        }
    }

    private func openSockets() throws {
        // 1. Open a fast IPv4 unicast socket on an ephemeral port for M-SEARCH requests and 200 OK replies.
        let searchSock = GCDAsyncUdpSocket(delegate: self, delegateQueue: DispatchQueue.main)
        searchSock.setIPv4Enabled(true)
        searchSock.setIPv6Enabled(false)
        try searchSock.enableBroadcast(true)
        try searchSock.bind(toPort: 0)
        try searchSock.beginReceiving()
        self.unicastSearchSocket = searchSock

        // 2. Open a multicast socket on port 1900 to passively listen for NOTIFY packets (ssdp:alive / ssdp:byebye).
        let mcastSock = GCDAsyncUdpSocket(delegate: self, delegateQueue: DispatchQueue.main)
        mcastSock.setIPv4Enabled(true)
        mcastSock.setIPv6Enabled(false)

        do {
            try mcastSock.enableReusePort(true)
            try mcastSock.enableBroadcast(true)
            try mcastSock.bind(toPort: multicastUDPPort)
            // Prefer the primary Wi-Fi interface (en0) so multicast works even when VPN or cellular is active.
            do {
                try mcastSock.joinMulticastGroup(multicastGroupAddress, onInterface: "en0")
            } catch {
                try mcastSock.joinMulticastGroup(multicastGroupAddress)
            }
            try mcastSock.beginReceiving()
            self.multicastSocket = mcastSock
        } catch {
            // Fall back gracefully if port 1900 is unavailable; active discovery still works via unicastSearchSocket.
            mcastSock.close()
            Logger.swiftUPnP.notice("Multicast port 1900 unavailable, continuing with unicast M-SEARCH socket: \(error.localizedDescription, privacy: .public)")
        }

        Logger.swiftUPnP.notice("SSDP sockets opened")
    }

    private func sendSearchRequests() {
        let activeSocket = unicastSearchSocket ?? multicastSocket
        guard let activeSocket else { return }
        Logger.swiftUPnP.debug("Sending SSDP search for \(self.types.count, privacy: .public) types")

        for type in types {
            if let data = searchRequestData(forType: type) {
                activeSocket.send(data, toHost: multicastGroupAddress, port: multicastUDPPort, withTimeout: 2, tag: type.hashValue)
            }
        }
    }

    /// Overrides the default MX: 3 with MX: 1 so renderers respond within 0–1s instead of waiting 3–5s.
    override func searchRequestData(forType type: String) -> Data? {
        let payload = [
            "M-SEARCH * HTTP/1.1",
            "HOST: \(multicastGroupAddress):\(multicastUDPPort)",
            "MAN: \"ssdp:discover\"",
            "MX: 1",
            "ST: \(type)",
            "USER-AGENT: \(UserAgentGenerator().UAString)\r\n\r\n"
        ].joined(separator: "\r\n")
        return payload.data(using: .utf8)
    }

    /// Open new sockets and search again, after the old ones closed without being asked to (e.g. the network went
    /// away), or after a network change (the multicast group has to be joined on the new interface).
    private func reopenSocket(after delay: TimeInterval) {
        reopenWorkItem?.cancel()
        let generation = self.generation
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.generation == generation, !self.types.isEmpty else { return }
            if let multicastSocket = self.multicastSocket {
                self.multicastSocket = nil
                multicastSocket.close()
            }
            if let unicastSearchSocket = self.unicastSearchSocket {
                self.unicastSearchSocket = nil
                unicastSearchSocket.close()
            }
            do {
                try self.openSockets()
                self.searchRequest()
            } catch {
                Logger.swiftUPnP.error("Could not reopen the SSDP socket: \(error.localizedDescription, privacy: .public)")
                self.reopenSocket(after: 3)
            }
        }
        reopenWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func startMonitoringNetworkChanges() {
        pathMonitor?.cancel()
        let monitor = NWPathMonitor()
        var isFirstUpdate = true
        monitor.pathUpdateHandler = { [weak self] path in
            // The first update only reports the current situation.
            guard !isFirstUpdate else {
                isFirstUpdate = false
                return
            }
            guard path.status == .satisfied else { return }
            self?.reopenSocket(after: 0.5)
        }
        monitor.start(queue: DispatchQueue.main)
        pathMonitor = monitor
    }
}

extension SSDPCocoaAsyncSocketDiscovery: GCDAsyncUdpSocketDelegate {
    public func udpSocket(_ sock: GCDAsyncUdpSocket, didNotSendDataWithTag tag: Int, dueToError error: Error?) {
        // Not a reason to give up: searches are repeated, and the socket still receives announcements.
        Logger.swiftUPnP.error("Could not send SSDP search: \(error?.localizedDescription ?? "unknown error", privacy: .public)")
    }

    public func udpSocketDidClose(_ sock: GCDAsyncUdpSocket, withError error: Error?) {
        // Closed by stopDiscovery or reopenSocket: nothing to do.
        guard sock === multicastSocket || sock === unicastSearchSocket else { return }
        Logger.swiftUPnP.notice("SSDP socket closed unexpectedly (\(error?.localizedDescription ?? "no error", privacy: .public)), reopening")
        if sock === multicastSocket { multicastSocket = nil }
        if sock === unicastSearchSocket { unicastSearchSocket = nil }
        reopenSocket(after: 1.5)
    }
    
    public func udpSocket(_ sock: GCDAsyncUdpSocket, didReceive data: Data, fromAddress address: Data, withFilterContext filterContext: Any?) {
        processData(data)
    }
}
