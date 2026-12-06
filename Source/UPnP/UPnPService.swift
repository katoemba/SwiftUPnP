//
//  UPnPService.swift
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
//  Created by Berrie Kremers on 08/01/2023.
//

import Foundation
import XMLCoder
import os.log

public class UPnPService: Equatable, Identifiable, Hashable, @unchecked Sendable {
    public enum SubscriptionStatus: Sendable {
        case unsubscribed
        case subscribing
        case subscribed
        case unsubscribing
        case renewing
        case failed
    }
    
    public enum MessageLog: Sendable {
        case none
        case body
        case response
        case bodyAndResponse
    }
    
    /// The subscription timeout asked of a device, in seconds. Meant to be set once before
    /// discovery starts; changing it while subscriptions are being maintained races with them.
    nonisolated(unsafe) public static var defaultSubscriptionTimeout = 120
    
    public let controlUrl: URL
    public let scpdUrl: URL
    public let eventUrl: URL?
    public let serviceType: String
    public let serviceId: String
    public internal(set) unowned var device: UPnPDevice
    public var eventCallbackUrl: URL?
    
    private var serviceDefinition: UPnPServiceDefinition?
    
    /// Every event that reaches the registry, of which this service picks out its own.
    private let events: AsyncBroadcaster<UPnPEvent>?

    /// The bodies of the events that belong to the current subscription.
    ///
    /// The subscription id is read as each event arrives rather than when the stream is started, so
    /// a reader keeps receiving state changes across renewals and across a subscription that was
    /// established anew. Every reader gets a stream of its own.
    internal var subscribedEventStream: AsyncStream<Data> {
        guard let events else { return AsyncStream { $0.finish() } }

        let stream = events.stream
        return AsyncStream(bufferingPolicy: .unbounded) { continuation in
            let task = Task { [weak self] in
                for await event in stream {
                    // Nobody owns this service any more: nothing left to deliver its events to.
                    guard let self else { break }
                    guard event.subscriptionId == self.subscriptionId else { continue }

                    continuation.yield(event.body)
                }
                continuation.finish()
            }

            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// The state changes of this service, as parsed by the service's own event parser. Used by the
    /// generated services to offer their `stateChangeStream`.
    internal func stateStream<State: Sendable>(_ parse: @escaping @Sendable (Data) -> State?) -> AsyncStream<State> {
        let bodies = subscribedEventStream

        return AsyncStream(bufferingPolicy: .unbounded) { continuation in
            let task = Task {
                for await body in bodies {
                    // An event that can't be read is one state change that is missed, not a reason
                    // to stop reporting the ones that follow.
                    if let state = parse(body) {
                        continuation.yield(state)
                    }
                }
                continuation.finish()
            }

            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private var _subscriptionId: String?
    private var subscriptionId: String? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _subscriptionId }
        set { stateLock.lock(); _subscriptionId = newValue; stateLock.unlock() }
    }
    @MainActor
    public private(set) var subscriptionStatus = SubscriptionStatus.unsubscribed
    @MainActor
    private func setSubcriptionStatus(_ subscriptionStatus: SubscriptionStatus, subscriptionId: String?) {
        self.subscriptionStatus = subscriptionStatus
        self.subscriptionId = subscriptionId
    }

    /// The task that keeps the subscription alive. Its presence means a subscription is wanted;
    /// it is the only thing that subscribes or renews, which is what keeps those serialized.
    @MainActor
    private var maintenanceTask: Task<Void, Never>?
    @MainActor
    private func startMaintenanceIfNeeded() -> Bool {
        guard maintenanceTask == nil else { return false }

        maintenanceTask = Task { [weak self] in
            var failures = 0

            while Task.isCancelled == false {
                let secondsUntilNextAttempt: Int

                // Hold on to the service only while an attempt is in flight, so that it can be
                // released while the loop waits for the next renewal.
                if let self {
                    if let seconds = await self.performSubscriptionAttempt() {
                        failures = 0
                        secondsUntilNextAttempt = seconds
                    }
                    else {
                        failures += 1
                        secondsUntilNextAttempt = Self.retryDelays[min(failures - 1, Self.retryDelays.count - 1)]
                    }
                }
                else {
                    return
                }

                try? await Task.sleep(nanoseconds: UInt64(secondsUntilNextAttempt) * 1_000_000_000)
            }
        }
        return true
    }
    @MainActor
    private func cancelMaintenance() {
        maintenanceTask?.cancel()
        maintenanceTask = nil
        // No subscription is wanted any more, so no events are expected either.
        eventObserverTask?.cancel()
        eventObserverTask = nil
    }

    /// Seconds to wait before retrying a subscription, per consecutive failure. The last value is
    /// used for all further attempts.
    private static let retryDelays = [1, 2, 5, 10, 20, 30]

    /// Guards the state that is reached both from the maintenance loop and from the threads
    /// events arrive on.
    private let stateLock = NSLock()
    private var _lastEventReceived: Date?
    private var _subscriptionActiveSince: Date?
    /// Watches the events of this service so that ``eventSilence`` keeps working whether or not
    /// anybody is reading its state changes.
    @MainActor
    private var eventObserverTask: Task<Void, Never>?

    /// When the last state change for this service was received, or nil if nothing was received
    /// since the current subscription was established.
    public var lastEventReceived: Date? {
        stateLock.lock(); defer { stateLock.unlock() }; return _lastEventReceived
    }

    /// How long this service has been silent: the time since the last state change was received,
    /// or since the subscription was established when nothing has been received yet. Nil when
    /// there is no active subscription, in which case silence is to be expected.
    ///
    /// A device reports the full state of a service right after subscribing, so silence that lasts
    /// meaningfully longer than a subscription is young is a sign that events are not reaching us,
    /// even though subscribing and renewing keep reporting success.
    public var eventSilence: TimeInterval? {
        stateLock.lock(); defer { stateLock.unlock() }

        guard let reference = _lastEventReceived ?? _subscriptionActiveSince else { return nil }
        return Date().timeIntervalSince(reference)
    }

    /// Separate from the loop that calls it, because the lock may not be taken from an async
    /// context.
    private func noteEventReceived() {
        stateLock.lock()
        _lastEventReceived = Date()
        stateLock.unlock()
    }

    private func markSubscriptionActive() {
        stateLock.lock()
        _subscriptionActiveSince = Date()
        _lastEventReceived = nil
        stateLock.unlock()
    }

    private func markSubscriptionInactive() {
        stateLock.lock()
        _subscriptionActiveSince = nil
        _lastEventReceived = nil
        stateLock.unlock()
    }

    /// Record incoming events, so that a subscription that stopped delivering can be detected.
    @MainActor
    private func observeEventsIfNeeded() {
        guard eventObserverTask == nil, let events else { return }

        let stream = events.stream
        eventObserverTask = Task { [weak self] in
            for await event in stream {
                guard let self else { return }
                guard event.subscriptionId == self.subscriptionId else { continue }

                self.noteEventReceived()
            }
        }
    }

    internal init(device: UPnPDevice, controlUrl: URL, scpdUrl: URL, eventUrl: URL?, serviceType: String, serviceId: String, events: AsyncBroadcaster<UPnPEvent>? = nil, eventCallbackUrl: URL? = nil) {
        self.device = device
        self.controlUrl = controlUrl
        self.scpdUrl = scpdUrl
        self.eventUrl = eventUrl
        self.serviceType = serviceType
        self.serviceId = serviceId
        self.events = events
        self.eventCallbackUrl = eventCallbackUrl
    }
    
    public static func == (lhs: UPnPService, rhs: UPnPService) -> Bool {
        lhs.id == rhs.id
    }
    
    public var id: String {
        "\(device.uuid)::\(serviceId)"
    }
    
    public func hash(into hasher: inout Hasher) {
        id.hash(into: &hasher)
    }
    
    var description: String {
        "Service id: \(id)\ncontrolUrl: \(controlUrl)"
    }
    
    func loadScdp() async {
        var request = URLRequest(url: scpdUrl, timeoutInterval: 3.0)
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.httpMethod = "GET"
        
        let data: Data
        do {
            (data, _) = try await URLSession.shared.data(for: request)
        }
        catch {
            Logger.swiftUPnP.error("Couldn't load service definition from \(Logger.loggable(self.scpdUrl), privacy: .public): \(error.localizedDescription, privacy: .public)")
            return
        }
        
        do {
            let decoder = XMLDecoder()
            decoder.shouldProcessNamespaces = false
            serviceDefinition = try decoder.decode(UPnPServiceDefinition.self, from: data)
            Logger.swiftUPnP.notice("Service definition \(self.serviceId, privacy: .public) loaded from \(Logger.loggable(self.scpdUrl), privacy: .public), parsed with \(self.serviceDefinition?.actionList.action.count ?? 0, privacy: .public) actions")
        }
        catch DecodingError.dataCorrupted(let context) {
            Logger.swiftUPnP.error("Service definition \(Logger.loggable(self.scpdUrl), privacy: .public) is corrupt: \(context.debugDescription, privacy: .public)")
        } catch DecodingError.keyNotFound(let key, let context) {
            Logger.swiftUPnP.error("Service definition \(Logger.loggable(self.scpdUrl), privacy: .public): \(key.stringValue, privacy: .public) was not found, \(context.debugDescription, privacy: .public)")
        } catch DecodingError.typeMismatch(let type, let context) {
            Logger.swiftUPnP.error("Service definition \(Logger.loggable(self.scpdUrl), privacy: .public): \(String(describing: type), privacy: .public) was expected, \(context.debugDescription, privacy: .public)")
        } catch DecodingError.valueNotFound(let type, let context) {
            Logger.swiftUPnP.error("Service definition \(Logger.loggable(self.scpdUrl), privacy: .public): no value was found for \(String(describing: type), privacy: .public), \(context.debugDescription, privacy: .public)")
        } catch {
            Logger.swiftUPnP.error("Service definition \(Logger.loggable(self.scpdUrl), privacy: .public): unknown error \(error.localizedDescription, privacy: .public)")
        }

    }
    
    internal func post(action: String, envelope: Codable, log: MessageLog = .none) async throws {
        var request = URLRequest(url: controlUrl)
        request.httpMethod = "POST"
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.setValue("\"\(serviceType)#\(action)\"", forHTTPHeaderField: "SOAPACTION")
        
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.timeoutInterval = 5
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue("no-cache", forHTTPHeaderField: "Pragma")
        request.setValue("0", forHTTPHeaderField: "Expires")

        let encoder = XMLEncoder()
        let httpBody = try encoder.encode(envelope,
                                          withRootKey: "s:Envelope",
                                          rootAttributes: ["xmlns:s": "http://schemas.xmlsoap.org/soap/envelope/",
                                                           "s:encodingStyle": "http://schemas.xmlsoap.org/soap/encoding/"],
                                          header: XMLHeader(version: 1.0, encoding: "UTF-8"))
    
        request.httpBody = httpBody
        request.setValue("\(String(decoding: httpBody, as: UTF8.self).count)", forHTTPHeaderField: "Content-Length")
        if shouldLogMessages, log == .body || log == .bodyAndResponse, let httpBodyString = String(data: httpBody, encoding: .utf8) {
            Logger.swiftUPnP.info("Body(\(action, privacy: .public)): \(httpBodyString)")
        }
        
        let (data, response) = try await send(soapRequest: request, action: action)
        if shouldLogMessages, log == .response || log == .bodyAndResponse, let httpResponseBodyString = String(data: data, encoding: .utf8) {
            Logger.swiftUPnP.info("Response Body(\(action, privacy: .public)): \(httpResponseBodyString)")
        }

        // An action without output arguments still has to be checked: a device that refuses it answers
        // with a SOAP fault, which would otherwise pass for success.
        try Self.throwIfFault(action: action, data: data, response: response)
    }
    
    /// Bodies of services that carry credentials or tokens are never logged, whatever the caller asks for.
    private var shouldLogMessages: Bool {
        !(serviceType.contains("Credentials") || serviceType.contains("OAuth"))
    }

    /// Short name of the service type, e.g. "Playlist" for urn:av-openhome-org:service:Playlist:1.
    private var serviceShortName: String {
        let parts = serviceType.split(separator: ":")
        if parts.count >= 2, Int(parts[parts.count - 1]) != nil {
            return String(parts[parts.count - 2])
        }
        return parts.last.map(String.init) ?? serviceType
    }

    /// The object id, start index and count of a Browse or Search, to tell consecutive requests apart. Empty for other actions.
    private static func browseArguments(action: String, body: Data?) -> String {
        guard action == "Browse" || action == "Search", let body else { return "" }
        let xml = String(decoding: body, as: UTF8.self)
        func value(_ tag: String) -> String? {
            guard let start = xml.range(of: "<\(tag)>"),
                  let end = xml.range(of: "</\(tag)>", range: start.upperBound..<xml.endIndex) else { return nil }
            return String(xml[start.upperBound..<end.lowerBound].prefix(100))
        }
        let objectID = value(action == "Browse" ? "ObjectID" : "ContainerID") ?? "-"
        return " id=\(objectID) start=\(value("StartingIndex") ?? "-") count=\(value("RequestedCount") ?? "-")"
    }

    /// Sends a SOAP request, logging the action (notice, so it is part of the support export: this is the single place
    /// where every action sent to a device is recorded) and any transport failure. Only the action, the service and the
    /// host of the control url are logged, plus the paging arguments of Browse and Search; the rest of the body is not, as it
    /// can carry titles, uris and credentials.
    private func send(soapRequest request: URLRequest, action: String) async throws -> (Data, URLResponse) {
        let routine = UPnPRequestLogging.isRoutine
        Logger.swiftUPnP.log(level: routine ? .debug : .default, "SOAP \(action, privacy: .public) (\(self.serviceShortName, privacy: .public))\(Self.browseArguments(action: action, body: request.httpBody), privacy: .public) -> \(self.controlUrl.host ?? "-", privacy: .public)")
        let failureKey = "soap \(controlUrl.host ?? "-")"
        do {
            let result = try await URLSession.shared.data(for: request)
            FailureThrottle.shared.succeeded(failureKey)
            return result
        }
        catch {
            // Routine requests repeat all the time, report an unreachable device only now and then.
            let isCancelled = error is CancellationError || (error as? URLError)?.code == .cancelled
            let report = !isCancelled && (!routine || FailureThrottle.shared.shouldReport(failureKey))
            Logger.swiftUPnP.log(level: report ? .error : .debug, "SOAP \(action, privacy: .public) (\(self.serviceShortName, privacy: .public)) to \(self.controlUrl.host ?? "-", privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            throw error
        }
    }

    /// Reports the SOAP fault a device answers with when it refuses an action.
    ///
    /// A fault comes back with an HTTP error status and a body carrying a UPnP error code and
    /// description. Anything else is left alone, including a device that answers an error status with
    /// a body that cannot be read.
    private static func throwIfFault(action: String, data: Data, response: URLResponse) throws {
        guard let httpResponse = response as? HTTPURLResponse, !(200...299).contains(httpResponse.statusCode) else { return }

        let body = String(data: data, encoding: .utf8) ?? ""
        let code = value(ofElement: "errorCode", in: body) ?? "\(httpResponse.statusCode)"
        let description = value(ofElement: "errorDescription", in: body)
            ?? value(ofElement: "faultstring", in: body)
            ?? "no description"

        Logger.swiftUPnP.error("SOAP \(action, privacy: .public) refused, http status \(httpResponse.statusCode, privacy: .public), UPnP error \(code, privacy: .public): \(description, privacy: .public)")
        throw ServiceParseError.soapFault(action: action, code: code, description: description)
    }

    /// The text of the first element with the given name, namespace prefix or not.
    private static func value(ofElement name: String, in xml: String) -> String? {
        guard let range = xml.range(of: "<([a-zA-Z0-9]+:)?\\(name)[^>]*>", options: [.regularExpression]),
              let end = xml.range(of: "</([a-zA-Z0-9]+:)?\\(name)>", options: [.regularExpression], range: range.upperBound..<xml.endIndex) else {
            return nil
        }

        let value = String(xml[range.upperBound..<end.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    internal func postWithResult<T: Decodable>(action: String, envelope: Codable, log: MessageLog = .none) async throws -> T {
        var request = URLRequest(url: controlUrl)
        request.httpMethod = "POST"
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.setValue("\"\(serviceType)#\(action)\"", forHTTPHeaderField: "SOAPACTION")
        
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.timeoutInterval = 5
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue("no-cache", forHTTPHeaderField: "Pragma")
        request.setValue("0", forHTTPHeaderField: "Expires")
        
        let encoder = XMLEncoder()
        let httpBody = try encoder.encode(envelope,
                                          withRootKey: "s:Envelope",
                                          rootAttributes: ["xmlns:s": "http://schemas.xmlsoap.org/soap/envelope/",
                                                           "s:encodingStyle": "http://schemas.xmlsoap.org/soap/encoding/"],
                                          header: XMLHeader(version: 1.0, encoding: "UTF-8"))
    
        request.httpBody = httpBody
        request.setValue("\(String(decoding: httpBody, as: UTF8.self).count)", forHTTPHeaderField: "Content-Length")
        if shouldLogMessages, log == .body || log == .bodyAndResponse, let httpBodyString = String(data: httpBody, encoding: .utf8) {
            Logger.swiftUPnP.info("Body(\(action, privacy: .public)): \(httpBodyString)")
        }

        let (data, response) = try await send(soapRequest: request, action: action)
        if shouldLogMessages, log == .response || log == .bodyAndResponse, let httpResponseBodyString = String(data: data, encoding: .utf8) {
            Logger.swiftUPnP.info("Response Body(\(action, privacy: .public)): \(httpResponseBodyString)")
        }

        // Reported before decoding, so that a refusal says what the device objected to instead of
        // surfacing as a response that could not be parsed.
        try Self.throwIfFault(action: action, data: data, response: response)

        let decoder = XMLDecoder()
        decoder.shouldProcessNamespaces = false
        
        return try decoder.decode(T.self, from: data)
    }
    
    /// Start receiving state changes for this service, and keep receiving them.
    ///
    /// The subscription is maintained until `unsubscribeFromEvents()` is called: renewals that fail
    /// are retried, and a subscription that is rejected or lost is established anew. Calling this
    /// on a service that is already maintaining a subscription does nothing.
    public func subscribeToEvents() async {
        guard eventUrl != nil else { return }

        await observeEventsIfNeeded()
        _ = await startMaintenanceIfNeeded()
    }

    /// Establish a fresh subscription, discarding the current one.
    ///
    /// Use this when events are known to no longer arrive even though the subscription looks
    /// healthy: subscribing anew gets a new subscription id and makes the device report the full
    /// state of the service again, which also confirms that events can reach us at all.
    public func resubscribeToEvents() async {
        guard eventUrl != nil else { return }

        await cancelMaintenance()
        await discardSubscription()
        await subscribeToEvents()
    }

    /// Establish or renew the subscription once, and report how many seconds from now the next
    /// renewal is due. Nil when the attempt failed, in which case the caller decides how long to
    /// wait before trying again.
    ///
    /// Subscribing and renewing fail regularly in practice: a player reboots, a network hiccup
    /// swallows a request, a device forgets a subscription or refuses a new one. None of that may
    /// end the maintenance loop, because a subscription that is not restored means no more state
    /// changes for the rest of the session.
    private func performSubscriptionAttempt() async -> Int? {
        let currentSubscriptionId = await subscriptionIdForRenewal()
        let result = currentSubscriptionId == nil ? await sendSubscribe() : await sendRenew(subscriptionId: currentSubscriptionId!)

        // A cancelled attempt is one that was replaced by a newer one (or by unsubscribing), and
        // must not report its outcome over that of its successor.
        guard Task.isCancelled == false else { return nil }

        switch result {
        case let .subscribed(subscriptionId, timeout):
            if currentSubscriptionId != subscriptionId {
                markSubscriptionActive()
            }
            await setSubcriptionStatus(.subscribed, subscriptionId: subscriptionId)

            return Self.renewalDelay(forTimeout: timeout)
        case .failed:
            // Drop the subscription rather than renewing it again: it may no longer exist on the
            // device, in which case only a new subscription recovers.
            await discardSubscription()

            return nil
        }
    }

    @MainActor
    private func subscriptionIdForRenewal() -> String? {
        guard subscriptionStatus == .subscribed else { return nil }
        return subscriptionId
    }

    private func discardSubscription() async {
        markSubscriptionInactive()
        await setSubcriptionStatus(.failed, subscriptionId: nil)
    }

    /// Renew well before the subscription expires, so a single failed renewal can still be retried
    /// while the subscription is alive.
    private static func renewalDelay(forTimeout timeout: Int) -> Int {
        max(Int(Double(timeout) * 0.8), 5)
    }

    private enum SubscriptionResult {
        case subscribed(subscriptionId: String, timeout: Int)
        case failed
    }

    private func sendSubscribe() async -> SubscriptionResult {
        guard let eventUrl, let eventCallbackUrl else {
            Logger.swiftUPnP.error("Can't subscribe to \(self.serviceId, privacy: .public) without a callback url to receive events on")
            return .failed
        }

        await setSubcriptionStatus(.subscribing, subscriptionId: nil)

        var request = URLRequest(url: eventUrl)
        request.httpMethod = "SUBSCRIBE"
        request.setValue("text/xml", forHTTPHeaderField: "Content-Type")
        request.setValue("<\(eventCallbackUrl.absoluteString)>", forHTTPHeaderField: "CALLBACK")
        request.setValue("upnp:event", forHTTPHeaderField: "NT")
        request.setValue("Second-\(Self.defaultSubscriptionTimeout)", forHTTPHeaderField: "TIMEOUT")

        return await send(request: request, type: "subscribed")
    }

    private func sendRenew(subscriptionId: String) async -> SubscriptionResult {
        guard let eventUrl else { return .failed }

        await setSubcriptionStatus(.renewing, subscriptionId: subscriptionId)

        var request = URLRequest(url: eventUrl)
        request.httpMethod = "SUBSCRIBE"
        request.setValue("text/xml", forHTTPHeaderField: "Content-Type")
        request.setValue("\(subscriptionId)", forHTTPHeaderField: "SID")
        request.setValue("Second-\(Self.defaultSubscriptionTimeout)", forHTTPHeaderField: "TIMEOUT")

        return await send(request: request, type: "renewed")
    }

    private func send(request: URLRequest, type: String) async -> SubscriptionResult {
        await UPnPRegistry.shared.startHTTPServerIfNotRunning()

        guard let (_, response) = try? await URLSession.shared.data(for: request) else {
            Logger.swiftUPnP.error("\(type, privacy: .public) \(self.serviceId, privacy: .public) failed request \(request.url.map { Logger.loggable($0) } ?? "<no url>", privacy: .public)")
            return .failed
        }

        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard statusCode >= 200, statusCode <= 204 else {
            Logger.swiftUPnP.error("\(type, privacy: .public) \(self.serviceId, privacy: .public) failed, status = \(statusCode, privacy: .public)")
            return .failed
        }

        guard let typedHeaderFields = (response as? HTTPURLResponse)?.allHeaderFields as? [String: String] else {
            Logger.swiftUPnP.error("\(type, privacy: .public) \(self.serviceId, privacy: .public) failed, response without headers")
            return .failed
        }

        let headerFields = Dictionary(uniqueKeysWithValues: typedHeaderFields.map { key, value in (key.uppercased(), value) })
        // Without a subscription id events can't be recognized as ours, so this is a failure even
        // though the device reported success.
        guard let subscriptionId = headerFields["SID"] else {
            Logger.swiftUPnP.error("\(type, privacy: .public) \(self.serviceId, privacy: .public) failed, response without a subscription id")
            return .failed
        }

        // A device is allowed to answer with a timeout of "infinite", and some answer with a value
        // that can't be read at all. Renew on our own schedule in that case, which also keeps
        // checking that the device is still there.
        var timeout = Self.defaultSubscriptionTimeout
        if let timeoutString = headerFields["TIMEOUT"],
           let secondKeywordRange = timeoutString.range(of: "Second-"),
           let reportedTimeout = Int(timeoutString[secondKeywordRange.upperBound...]) {
            timeout = reportedTimeout
        }

        if type == "renewed" {
            Logger.swiftUPnP.debug("Successfully renewed \(self.serviceId, privacy: .public) for: \(timeout, privacy: .public) seconds sid: \(subscriptionId, privacy: .public), will renew in \(Self.renewalDelay(forTimeout: timeout), privacy: .public) seconds")
        }
        else {
            Logger.swiftUPnP.notice("Successfully subscribed to \(self.serviceId, privacy: .public) for: \(timeout, privacy: .public) seconds, will renew in \(Self.renewalDelay(forTimeout: timeout), privacy: .public) seconds")
        }
        return .subscribed(subscriptionId: subscriptionId, timeout: timeout)
    }

    public func unsubscribeFromEvents() async {
        await cancelMaintenance()

        guard let eventUrl, let subscriptionId = subscriptionId else {
            await setSubcriptionStatus(.unsubscribed, subscriptionId: nil)
            markSubscriptionInactive()
            return
        }

        await setSubcriptionStatus(.unsubscribing, subscriptionId: subscriptionId)
        markSubscriptionInactive()

        var request = URLRequest(url: eventUrl)
        request.httpMethod = "UNSUBSCRIBE"
        request.setValue("text/xml", forHTTPHeaderField: "Content-Type")
        request.setValue(subscriptionId, forHTTPHeaderField: "SID")

        // The subscription is gone as far as we are concerned either way: if the device didn't get
        // the message it drops the subscription when it expires.
        if let (_, response) = try? await URLSession.shared.data(for: request),
           (200...204).contains((response as? HTTPURLResponse)?.statusCode ?? -1) {
            Logger.swiftUPnP.notice("Successfully unsubscribed \(self.serviceId, privacy: .public) sid: \(subscriptionId, privacy: .public)")
        }
        else {
            Logger.swiftUPnP.error("Unsuccessfully unsubscribed \(self.serviceId, privacy: .public) sid: \(subscriptionId, privacy: .public)")
        }

        await setSubcriptionStatus(.unsubscribed, subscriptionId: nil)
    }

}

/// Controls how requests are logged.
public enum UPnPRequestLogging {
    /// Set this for requests that repeat by design, such as status polling or loading a complete library:
    /// they are then logged at debug level, and repeated transport failures are reported only now and then.
    /// `UPnPRequestLogging.$isRoutine.withValue(true) { ... }`
    @TaskLocal public static var isRoutine = false
}

/// Limits how often the same failure is reported, so an unreachable player doesn't fill the log.
final class FailureThrottle: @unchecked Sendable {
    static let shared = FailureThrottle()
    private let lock = NSLock()
    private var reported = [String: Date]()
    private let interval: TimeInterval = 5 * 60

    /// True when this failure wasn't reported during the last five minutes.
    func shouldReport(_ key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if let last = reported[key], Date().timeIntervalSince(last) < interval { return false }
        reported[key] = Date()
        return true
    }

    /// True while a failure for this key was reported recently and no success followed.
    func isFailing(_ key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return reported[key] != nil
    }

    func succeeded(_ key: String) {
        lock.lock()
        defer { lock.unlock() }
        reported[key] = nil
    }
}
