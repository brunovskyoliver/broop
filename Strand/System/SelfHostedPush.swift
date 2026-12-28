import CryptoKit
import Foundation
import Security
import UIKit
import WhoopStore

// SelfHostedPush.swift — Experimental, default OFF: one-way export of the daily scores, sleep and workouts
// of the last 14 days to an HTTPS endpoint the user owns. The contract is docs/PUSH_PROTOCOL.md, its scope
// boundary docs/SCOPE.md (#1314). Android's sender is com.noop.push.
//
// What it sends is what the app shows: the rows `Repository` has already reconciled across straps and
// imports, under one stable scope, so changing a strap does not leave the receiver with two versions of a
// day. With no destination configured nothing here runs: no request, no timer, no read.
//
// Battery: a run is triggered by an analysis pass, which already means new data, and stops before any
// network use when the encoded windows are the ones the receiver last accepted.

/// The bearer token, in the Keychain only. Mirrors `AIKeyStore` (delete-then-add, this device only, readable
/// after the first unlock so a background sync can export).
enum SelfHostedPushTokenStore {
    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.noop.selfhostedpush",
            kSecAttrAccount as String: "bearer-token",
        ]
    }

    static func save(_ token: String) -> Bool {
        SecItemDelete(baseQuery as CFDictionary)
        var attrs = baseQuery
        attrs[kSecValueData as String] = Data(token.utf8)
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(attrs as CFDictionary, nil) == errSecSuccess
    }

    static func read() -> String? {
        var query = baseQuery
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func clear() { SecItemDelete(baseQuery as CFDictionary) }
}

@MainActor
final class SelfHostedPush: ObservableObject {
    static let shared = SelfHostedPush()

    enum Problem: Error, Equatable {
        case notConfigured, network, status(Int), capabilities, acknowledgement, localData
    }

    enum Activity: Equatable { case idle, testing, sending }

    private enum Key {
        static let enabled = "selfHostedPush.enabled"
        static let endpoint = "selfHostedPush.endpoint"
        static let sourceId = "selfHostedPush.sourceId"
        static let receiver = "selfHostedPush.receiverStateId"
        /// Per stream, the digest of the window the receiver last accepted.
        static let accepted = "selfHostedPush.accepted"
        /// Per stream, the digest and the ids of the batch last sent and not yet accepted.
        static let pending = "selfHostedPush.pending"
        /// The stream names the receiver last advertised.
        static let streams = "selfHostedPush.streams"
        static let lastSuccess = "selfHostedPush.lastSuccess"
    }

    /// Passes can follow each other within seconds; the receiver does not need every one.
    private static let minimumInterval: TimeInterval = 5 * 60
    /// The scope of every batch: the canonical id the reconciled history is kept under.
    private static let scope = Repository.whoopSource

    @Published private(set) var activity: Activity = .idle
    @Published private(set) var problem: Problem?
    @Published private(set) var lastSuccess: Date?
    /// What the last connection test found, nil before one.
    @Published private(set) var acceptedStreams: Int?
    @Published private(set) var hasToken: Bool
    @Published private(set) var endpointText: String
    @Published private(set) var enabled: Bool

    private let defaults = UserDefaults.standard
    private var lastAttempt: Date?
    /// A run waiting for `minimumInterval` to pass, so a pass that comes too early is late, not lost.
    private var trailing: Task<Void, Never>?
    /// Raised by every change of the destination, so a run that began before it stores nothing.
    private var generation = 0

    private init() {
        endpointText = defaults.string(forKey: Key.endpoint) ?? ""
        enabled = defaults.bool(forKey: Key.enabled)
        hasToken = SelfHostedPushTokenStore.read() != nil
        lastSuccess = defaults.object(forKey: Key.lastSuccess) as? Date
    }

    // MARK: Destination

    var isConfigured: Bool { hasToken && SelfHostedPushProtocol.endpoint(endpointText) != nil }

    /// False when the address or the token cannot be used; nothing is changed then. An empty token keeps
    /// the saved one, but only for the same address: a token must not follow to another server.
    func saveDestination(endpoint: String, token: String) -> Bool {
        guard let url = SelfHostedPushProtocol.endpoint(endpoint) else { return false }
        if token.isEmpty {
            guard hasToken, url.absoluteString == endpointText else { return false }
        } else {
            guard let clean = SelfHostedPushProtocol.token(token), SelfHostedPushTokenStore.save(clean) else { return false }
            hasToken = true
        }
        if url.absoluteString == endpointText {
            // The same receiver with a new token still has what it accepted.
            restartRuns()
        } else {
            endpointText = url.absoluteString
            defaults.set(endpointText, forKey: Key.endpoint)
            forgetProgress()
        }
        return true
    }

    func clearToken() {
        SelfHostedPushTokenStore.clear()
        hasToken = false
        setEnabled(false)
        forgetProgress()
    }

    func setEnabled(_ on: Bool) {
        enabled = on && isConfigured
        defaults.set(enabled, forKey: Key.enabled)
        if !enabled { restartRuns() }
    }

    /// Ends what is running or waiting; the next pass may start at once.
    private func restartRuns() {
        generation += 1
        trailing?.cancel()
        trailing = nil
        lastAttempt = nil
        problem = nil
    }

    private func forgetProgress() {
        restartRuns()
        acceptedStreams = nil
        lastSuccess = nil
        for key in [Key.receiver, Key.accepted, Key.pending, Key.streams, Key.lastSuccess] { defaults.removeObject(forKey: key) }
    }

    // MARK: Runs

    /// Asks the receiver what it takes. Reads and sends no health data.
    func testConnection() async {
        guard activity == .idle else { return }
        guard let (endpoint, token) = destination() else { problem = .notConfigured; return }
        activity = .testing
        defer { activity = .idle }
        let mine = generation
        do {
            let found = try await capabilities(endpoint, token)
            guard mine == generation else { return }
            acceptedStreams = found.streams.count
            problem = nil
        } catch {
            guard mine == generation else { return }
            acceptedStreams = nil
            problem = error as? Problem ?? .network
        }
    }

    /// After an analysis pass. Returns at once: a slow or dead receiver must never hold up a sync or a score.
    func onAnalysisPass(repository: Repository) {
        guard enabled, trailing == nil else { return }
        let wait = lastAttempt.map { Self.minimumInterval - Date().timeIntervalSince($0) } ?? 0
        guard wait > 0 || activity != .idle else {
            Task { await self.export(repository: repository, always: false) }
            return
        }
        trailing = Task { [weak self] in
            // A clock set back would make the wait longer than the interval itself.
            try? await Task.sleep(for: .seconds(min(max(wait, 30), Self.minimumInterval)))
            guard !Task.isCancelled, let self else { return }
            self.trailing = nil
            await self.export(repository: repository, always: false)
        }
    }

    /// `always` sends every window, also one the receiver has already accepted.
    func export(repository: Repository, always: Bool) async {
        guard enabled, activity == .idle else { return }
        guard let (endpoint, token) = destination() else { problem = .notConfigured; return }
        activity = .sending
        let now = Date()
        lastAttempt = now
        let mine = generation
        var background = UIBackgroundTaskIdentifier.invalid
        background = UIApplication.shared.beginBackgroundTask(withName: "noop.selfhostedpush") {
            UIApplication.shared.endBackgroundTask(background)
            background = .invalid
        }
        defer {
            activity = .idle
            if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
        }
        do {
            let window = SelfHostedPushProtocol.Window(now: now, timeZone: .current)
            let parts = try await snapshot(repository, window)
            guard mine == generation else { return }
            // A stream the receiver does not take is no reason to ask it again on every pass.
            let known = defaults.stringArray(forKey: Key.streams)
            guard parts.contains(where: { isDue($0, always) && (always || known?.contains($0.stream.rawValue) ?? true) }) else {
                if problem == .localData { problem = nil }
                return
            }

            let found = try await capabilities(endpoint, token)
            guard mine == generation else { return }
            // Another receiver state has none of what was accepted before.
            if defaults.string(forKey: Key.receiver) != found.receiverStateId {
                defaults.removeObject(forKey: Key.accepted)
                defaults.removeObject(forKey: Key.pending)
                defaults.set(found.receiverStateId, forKey: Key.receiver)
            }
            defaults.set(found.streams.map(\.rawValue), forKey: Key.streams)
            var sent = false
            for part in parts where found.streams.contains(part.stream) && isDue(part, always) {
                let ids = batchIds(part)
                let batch = try SelfHostedPushProtocol.batch(
                    stream: part.stream, lines: part.lines, recordCount: part.count, window: window, deviceId: Self.scope,
                    sourceId: sourceId, batchId: ids.batch, replacementId: ids.replacement)
                try await send(batch, endpoint, token)
                guard mine == generation else { return }
                accepted[part.stream.rawValue] = part.digest
                pending[part.stream.rawValue] = nil
                sent = true
            }
            problem = nil
            guard sent else { return }
            lastSuccess = Date()
            defaults.set(lastSuccess, forKey: Key.lastSuccess)
        } catch {
            guard mine == generation else { return }
            problem = error as? Problem ?? .localData
        }
    }

    // MARK: Data

    private struct Part: Sendable {
        let stream: SelfHostedPushProtocol.Stream
        let count: Int
        let lines: Data
        let digest: String
    }

    private func isDue(_ part: Part, _ always: Bool) -> Bool {
        SelfHostedPushProtocol.isDue(recordCount: part.count, digest: part.digest,
                                     accepted: accepted[part.stream.rawValue], always: always)
    }

    private func snapshot(_ repository: Repository, _ window: SelfHostedPushProtocol.Window) async throws -> [Part] {
        // Before the first load the caches are empty, and an unreadable database reads as "no rows". Either
        // would replace the receiver's window with nothing, so prove the store answers before believing it.
        guard repository.loaded, let store = await repository.storeHandle() else { throw Problem.localData }
        _ = try await store.workouts(deviceId: Self.scope, from: window.fromTs, to: window.endTs, limit: 1)
        let workouts = await repository.workoutRows(from: window.fromTs, to: window.endTs)
        let days = repository.days
        let sleeps = repository.sleeps
        return try await Task.detached(priority: .utility) {
            try SelfHostedPushProtocol.Stream.allCases.map { stream in
                let records: [SelfHostedPushProtocol.Record]
                switch stream {
                case .dailyMetric: records = SelfHostedPushProtocol.records(daily: days, in: window)
                case .sleepSession: records = SelfHostedPushProtocol.records(sleep: sleeps, in: window)
                case .workout: records = SelfHostedPushProtocol.records(workouts: workouts, in: window)
                }
                let lines = try SelfHostedPushProtocol.encode(records)
                // The window belongs to the digest: at midnight it moves, and the day that left it has to go too.
                let digest = SHA256.hash(data: Data("\(window.fromTs)-\(window.endTs)\n".utf8) + lines)
                return Part(stream: stream, count: records.count, lines: lines,
                            digest: digest.map { String(format: "%02x", $0) }.joined())
            }
        }.value
    }

    private var accepted: [String: String] {
        get { defaults.dictionary(forKey: Key.accepted) as? [String: String] ?? [:] }
        set { defaults.set(newValue, forKey: Key.accepted) }
    }

    private var pending: [String: [String]] {
        get { defaults.dictionary(forKey: Key.pending) as? [String: [String]] ?? [:] }
        set { defaults.set(newValue, forKey: Key.pending) }
    }

    /// A retry of the same bytes repeats the ids of the attempt before it, so the receiver can recognise it.
    /// Anything else gets new ones, also content that was sent once before: under its old id the receiver
    /// would answer from its record and not apply it again.
    private func batchIds(_ part: Part) -> (batch: String, replacement: String) {
        if let p = pending[part.stream.rawValue], p.count == 3, p[0] == part.digest { return (p[1], p[2]) }
        let ids = (batch: UUID().uuidString.lowercased(), replacement: UUID().uuidString.lowercased())
        pending[part.stream.rawValue] = [part.digest, ids.batch, ids.replacement]
        return ids
    }

    /// Random, made on this phone, and meaningless anywhere else.
    private var sourceId: String {
        if let known = defaults.string(forKey: Key.sourceId) { return known }
        let new = UUID().uuidString.lowercased()
        defaults.set(new, forKey: Key.sourceId)
        return new
    }

    // MARK: Transport

    /// A redirect would carry health data to an address the user did not enter.
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 15
        c.timeoutIntervalForResource = 25
        c.httpShouldSetCookies = false
        c.urlCache = nil
        return URLSession(configuration: c, delegate: NoRedirects(), delegateQueue: nil)
    }()

    private func destination() -> (URL, String)? {
        guard let endpoint = SelfHostedPushProtocol.endpoint(endpointText), let token = SelfHostedPushTokenStore.read()
        else { return nil }
        return (endpoint, token)
    }

    private func perform(_ request: URLRequest, _ token: String) async throws -> Data {
        var request = request
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        do {
            let (bytes, response) = try await Self.session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw Problem.network }
            guard (200..<300).contains(http.statusCode) else {
                bytes.task.cancel()
                throw Problem.status(http.statusCode)
            }
            // One byte over the limit is enough for the parser to refuse it; the rest is not worth loading.
            var body = Data()
            for try await byte in bytes {
                body.append(byte)
                if body.count > SelfHostedPushProtocol.maxResponseBytes { bytes.task.cancel(); break }
            }
            return body
        } catch let problem as Problem {
            throw problem
        } catch {
            throw Problem.network
        }
    }

    private func capabilities(_ endpoint: URL, _ token: String) async throws -> SelfHostedPushProtocol.Capabilities {
        var request = URLRequest(url: endpoint)
        request.setValue(SelfHostedPushProtocol.version, forHTTPHeaderField: "NOOP-Push-Accept-Version")
        let body = try await perform(request, token)
        do { return try SelfHostedPushProtocol.parseCapabilities(body) } catch { throw Problem.capabilities }
    }

    private func send(_ batch: SelfHostedPushProtocol.Batch, _ endpoint: URL, _ token: String) async throws {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-ndjson; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = batch.body
        let body = try await perform(request, token)
        do { try SelfHostedPushProtocol.verifyAcknowledgement(body, of: batch) } catch { throw Problem.acknowledgement }
    }
}
