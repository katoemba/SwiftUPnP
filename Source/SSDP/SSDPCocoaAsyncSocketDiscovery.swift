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
    /// Dedicated IPv4 unicast sockets bound to ephemeral ports (0) per active interface for M-SEARCH and 200 OK replies.
    private var unicastSearchSockets = [GCDAsyncUdpSocket]()
    /// Bumped on every start and stop, so work scheduled for an earlier session (repeated searches, reopening the
    /// socket) is dropped.
    private var generation = 0
    private var pathMonitor: NWPathMonitor?
    /// The pending reopen, so that a burst of network changes leads to one reopen.
    private var reopenWorkItem: DispatchWorkItem?
    /// Independent retry timer for the multicast listener when initial bind/join fails.
    private var multicastReopenWorkItem: DispatchWorkItem?
    /// The repeated searches of the last searchRequest.
    private var searchWorkItems = [DispatchWorkItem]()

    override var mx: Int { 1 }

    func startDiscovery(forTypes types: [String]) throws {
        guard multicastSocket == nil && unicastSearchSockets.isEmpty else {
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
        multicastReopenWorkItem?.cancel()
        multicastReopenWorkItem = nil
        searchWorkItems.forEach { $0.cancel() }
        searchWorkItems = []
        pathMonitor?.cancel()
        pathMonitor = nil
        types = []
        closeAllSockets()
    }

    func searchRequest() {
        sendSearchRequests()

        // A single M-SEARCH over UDP is easily lost, and fails outright while the system is still asking for access
        // to the local network. Send an initial burst followed by follow-up checks.
        searchWorkItems.forEach { $0.cancel() }
        searchWorkItems = [0.35, 0.7, 2.5, 10].map { delay in
            let workItem = DispatchWorkItem { [weak self] in
                self?.sendSearchRequests()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
            return workItem
        }
    }

    private func makeIPv4Socket() throws -> GCDAsyncUdpSocket {
        let sock = GCDAsyncUdpSocket(delegate: self, delegateQueue: DispatchQueue.main)
        sock.setIPv4Enabled(true)
        sock.setIPv6Enabled(false)
        try sock.enableBroadcast(true)
        return sock
    }

    private func closeAllSockets() {
        if let multicastSocket {
            // Cleared before closing, so the close callback knows the socket was closed on purpose.
            self.multicastSocket = nil
            multicastSocket.close()
        }
        let sockets = unicastSearchSockets
        unicastSearchSockets = []
        sockets.forEach { $0.close() }
    }

    private func schedule(after delay: TimeInterval, storingIn storage: inout DispatchWorkItem?, action: @escaping (SSDPCocoaAsyncSocketDiscovery) -> Void) {
        storage?.cancel()
        let generation = self.generation
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.generation == generation, !self.types.isEmpty else { return }
            action(self)
        }
        storage = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func openSockets() throws {
        let interfaces = activeLocalIPv4Interfaces()

        // 1. IPv4 unicast sockets on ephemeral ports (0) per active interface for M-SEARCH & 200 OK replies.
        let bindAddresses: [String?] = interfaces.isEmpty ? [nil] : interfaces.map(\.address)
        do {
            for address in bindAddresses {
                let sock = try makeIPv4Socket()
                try sock.bind(toPort: 0, interface: address)
                try sock.beginReceiving()
                unicastSearchSockets.append(sock)
            }
        } catch {
            closeAllSockets()
            throw error
        }

        // 2. Multicast listener on port 1900 for passive NOTIFY packets.
        openMulticastSocket(on: interfaces)
        Logger.swiftUPnP.notice("SSDP sockets opened")
    }

    private func openMulticastSocket(on interfaces: [(name: String, address: String)]? = nil) {
        multicastReopenWorkItem?.cancel()
        multicastReopenWorkItem = nil

        let targets = interfaces ?? activeLocalIPv4Interfaces()
        var mcastSock: GCDAsyncUdpSocket?
        do {
            let sock = try makeIPv4Socket()
            mcastSock = sock
            try sock.enableReusePort(true)
            try sock.bind(toPort: multicastUDPPort)
            if targets.isEmpty {
                try sock.joinMulticastGroup(multicastGroupAddress)
            } else {
                var joined = false
                var lastError: Error?
                for iface in targets {
                    do {
                        try sock.joinMulticastGroup(multicastGroupAddress, onInterface: iface.name)
                        joined = true
                    } catch { lastError = error }
                }
                if !joined, let lastError { throw lastError }
            }
            try sock.beginReceiving()
            self.multicastSocket = sock
        } catch {
            mcastSock?.close()
            Logger.swiftUPnP.notice("SSDP multicast listener setup failed, retrying: \(error.localizedDescription, privacy: .public)")
            schedule(after: 3, storingIn: &multicastReopenWorkItem) { discovery in
                guard discovery.multicastSocket == nil else { return }
                discovery.openMulticastSocket()
            }
        }
    }

    private func activeLocalIPv4Interfaces() -> [(name: String, address: String)] {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }

        var result = [(name: String, address: String)]()
        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            defer { ptr = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & (IFF_UP | IFF_RUNNING | IFF_MULTICAST)) == (IFF_UP | IFF_RUNNING | IFF_MULTICAST),
                  (flags & IFF_LOOPBACK) == 0,
                  let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: current.pointee.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("eth") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                result.append((name, String(cString: host)))
            }
        }
        return result
    }

    private func sendSearchRequests() {
        let targets = unicastSearchSockets.isEmpty ? [multicastSocket].compactMap { $0 } : unicastSearchSockets
        guard !targets.isEmpty else { return }
        Logger.swiftUPnP.debug("Sending SSDP search for \(self.types.count, privacy: .public) types")

        for type in types {
            if let data = searchRequestData(forType: type) {
                targets.forEach { $0.send(data, toHost: multicastGroupAddress, port: multicastUDPPort, withTimeout: 2, tag: type.hashValue) }
            }
        }
    }

    /// Open new sockets and search again, after the old ones closed without being asked to (e.g. the network went
    /// away), or after a network change (the multicast group has to be joined on the new interface).
    private func reopenSocket(after delay: TimeInterval) {
        multicastReopenWorkItem?.cancel()
        multicastReopenWorkItem = nil
        schedule(after: delay, storingIn: &reopenWorkItem) { discovery in
            discovery.closeAllSockets()
            do {
                try discovery.openSockets()
                discovery.searchRequest()
            } catch {
                Logger.swiftUPnP.error("Could not reopen the SSDP socket: \(error.localizedDescription, privacy: .public)")
                discovery.reopenSocket(after: 3)
            }
        }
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
        let isUnicast = unicastSearchSockets.contains { $0 === sock }
        guard sock === multicastSocket || isUnicast else { return }
        Logger.swiftUPnP.notice("SSDP socket closed unexpectedly (\(error?.localizedDescription ?? "no error", privacy: .public)), reopening")
        if sock === multicastSocket {
            multicastSocket = nil
            openMulticastSocket()
            return
        }
        unicastSearchSockets.removeAll { $0 === sock }
        if unicastSearchSockets.isEmpty { reopenSocket(after: 1.5) }
    }

    public func udpSocket(_ sock: GCDAsyncUdpSocket, didReceive data: Data, fromAddress address: Data, withFilterContext filterContext: Any?) {
        processData(data)
    }
}

