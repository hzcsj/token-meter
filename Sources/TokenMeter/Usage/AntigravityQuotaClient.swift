import Foundation
import Darwin

/// Only the supported, non-interactive account command is used; no credentials,
/// conversations, model prompts or private service endpoints are needed.
struct AntigravityQuotaGroup: Equatable {
    struct Window: Equatable {
        let label: String
        let fraction: Double
        let reset: Date?
        /// The reset exactly as agy reported it (epoch excluded), kept so the service can tell
        /// a real, stable deadline from the moving "now + 5h" placeholder across two reads.
        let observedReset: Date?

        init(label: String, fraction: Double, reset: Date?) {
            self.label = label
            self.fraction = fraction
            self.observedReset = reset?.timeIntervalSince1970 == 0 ? nil : reset
            // For a full 5H bucket agy may return either the epoch or a moving
            // "now + 5h". Neither is an active reset, even in a cached reading.
            let unscheduled = fraction == 1 && (label == "5H" || reset?.timeIntervalSince1970 == 0)
            self.reset = unscheduled ? nil : reset
        }

        private init(label: String, fraction: Double, reset: Date?, observedReset: Date?) {
            self.label = label; self.fraction = fraction; self.reset = reset; self.observedReset = observedReset
        }

        func revealingObservedReset() -> Window {
            .init(label: label, fraction: fraction, reset: observedReset, observedReset: observedReset)
        }
    }
    let name: String
    let windows: [Window]
    var lastKnown = false
}

enum AntigravityQuotaRead: Equatable {
    case observed([AntigravityQuotaGroup]), transientFailure, unverifiedAccount
}

enum AntigravityQuotaClient {
    static func decode(_ data: Data, exitCode: Int32 = 0, diagnostic: Data = Data()) -> AntigravityQuotaRead {
        struct Envelope: Decodable {
            struct Command: Decodable {
                struct Payload: Decodable {
                    struct Group: Decodable {
                        struct Bucket: Decodable {
                            let window: String?
                            let remaining_fraction: Double?
                            let reset_time: String?
                        }
                        let name: String
                        let buckets: [Bucket]
                    }
                    let groups: [Group]
                }
                let name: String
                let data: Payload
            }
            let status: String
            let command: Command
        }
        guard exitCode == 0, let result = try? JSONDecoder().decode(Envelope.self, from: data),
              result.status == "SUCCESS", result.command.name == "usage" else {
            // Fail closed on auth errors and unknown responses. Never persist or log CLI text.
            let message = (String(decoding: data, as: UTF8.self) + " " + String(decoding: diagnostic, as: UTF8.self)).lowercased()
            if ["unauthenticated", "unauthorized", "permission denied", "not logged in", "login required",
                "sign in", "forbidden", "http 401", "http 403"].contains(where: message.contains) { return .unverifiedAccount }
            return ["deadline exceeded", "timed out", "timeout", "no such host", "network is unreachable",
                    "connection refused", "connection reset", "temporarily unavailable", "503 service unavailable",
                    "too many requests"].contains(where: message.contains) ? .transientFailure : .unverifiedAccount
        }
        let iso = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return .observed(result.command.data.groups.compactMap { group in
            let windows: [AntigravityQuotaGroup.Window] = group.buckets.compactMap { bucket in
                guard let fraction = bucket.remaining_fraction, (0...1).contains(fraction),
                      let id = bucket.window, let label = ["5h": "5H", "weekly": "7D"][id] else { return nil }
                let reset = bucket.reset_time.flatMap { iso.date(from: $0) ?? fractional.date(from: $0) }
                return .init(label: label, fraction: fraction, reset: reset)
            }.sorted { $0.label < $1.label }
            guard !windows.isEmpty else { return nil }
            return .init(name: group.name, windows: windows)
        })
    }

    static func executableURL() -> URL? {
        let fm = FileManager.default
        let paths = [fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/agy").path,
                     "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]
            + (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":")
                .filter { $0.hasPrefix("/") }.map { "\($0)/agy" }
        return paths.first(where: fm.isExecutableFile(atPath:)).map { URL(fileURLWithPath: $0) }
    }

    static func read(_ executable: URL, timeout: TimeInterval = 20) -> AntigravityQuotaRead {
        let p = Process(), pipe = Pipe(), errors = Pipe()
        p.executableURL = executable
        p.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        p.arguments = ["usage", "--json"]
        p.standardInput = FileHandle.nullDevice
        p.standardError = errors
        p.standardOutput = pipe
        do { try p.run() } catch { return .unverifiedAccount }
        defer {
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
            p.waitUntilExit()
            try? pipe.fileHandleForReading.close()
            try? errors.fileHandleForReading.close()
        }
        try? pipe.fileHandleForWriting.close()
        try? errors.fileHandleForWriting.close()
        let stop = ProcessInfo.processInfo.systemUptime + timeout
        var outputs = [Data(), Data()]
        var fds = [pipe, errors].map { pollfd(fd: $0.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0) }
        var buffer = [UInt8](repeating: 0, count: 8192)
        while ProcessInfo.processInfo.systemUptime < stop {
            if fds.allSatisfy({ $0.fd < 0 }) && !p.isRunning {
                return decode(outputs[0], exitCode: p.terminationStatus, diagnostic: outputs[1])
            }
            let ready = poll(&fds, 2, 100)
            if ready < 0 { if errno == EINTR { continue }; return .transientFailure }
            for i in fds.indices where fds[i].fd >= 0 && fds[i].revents != 0 {
                let n = Darwin.read(fds[i].fd, &buffer, buffer.count)
                if n < 0 { if errno == EINTR { continue }; return .transientFailure }
                if n == 0 { fds[i].fd = -1; continue }
                guard outputs[i].count + n <= 512 * 1024 else { return .unverifiedAccount }
                outputs[i].append(contentsOf: buffer.prefix(n))
            }
        }
        return .transientFailure
    }
}

actor AntigravityQuotaService {
    private var policy = CodexQuotaRefreshPolicy()
    private var groups: [AntigravityQuotaGroup] = []
    private var lastSuccess: Date?
    private var retryAt: Date?
    private var retryDelay = 60.0
    /// Last full-5H reset seen per group, used to confirm that a deadline is not moving.
    private var fullFiveHour: [String: (at: Date, reset: Date)] = [:]
    private let clientRoots: [URL]
    private let executableURL: () -> URL?
    private let read: (URL) -> AntigravityQuotaRead

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
         executableURL: @escaping () -> URL? = AntigravityQuotaClient.executableURL,
         read: @escaping (URL) -> AntigravityQuotaRead = { AntigravityQuotaClient.read($0) }) {
        clientRoots = ["antigravity", "antigravity-cli"].map { home.appendingPathComponent(".gemini/\($0)") }
        self.executableURL = executableURL
        self.read = read
    }

    func refresh(_ trigger: CodexQuotaRefreshTrigger, now: Date = Date()) -> [AntigravityQuotaGroup] {
        let clients = clientRoots.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !clients.isEmpty, let executable = executableURL() else {
            groups = []; lastSuccess = nil; retryAt = nil; retryDelay = 60; policy = .init()
            return []
        }
        // A signed-in account may have quota before its first local conversation.
        let sources = clients.map { $0.appendingPathComponent("conversations") }
        // Local activity only. Idle installations use the 30-minute interval.
        let recent = sources.contains { sessions in
            (try? FileManager.default.contentsOfDirectory(at: sessions,
                includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]))?.contains {
                guard $0.pathExtension == "db" || $0.lastPathComponent.hasSuffix(".db-wal"),
                      let mtime = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                else { return false }
                return (0...300).contains(now.timeIntervalSince(mtime))
            } ?? false
        }
        let retryDue = retryAt.map { now >= $0 } ?? false
        if policy.beginAttempt(trigger: retryDue ? .menu : trigger, isActive: recent, noSubscription: false, now: now) {
            switch read(executable) {
            case .observed(let fresh):
                groups = confirmActiveFiveHour(fresh, now: now); lastSuccess = now; retryAt = nil; retryDelay = 60
            case .unverifiedAccount:
                groups = []; lastSuccess = nil; retryAt = nil; retryDelay = 60
            case .transientFailure:
                retryAt = now.addingTimeInterval(retryDelay)
                retryDelay = min(retryDelay * 2, recent ? 300 : 1800)
            }
        }
        if retryAt != nil, let lastSuccess, !(0..<2700).contains(now.timeIntervalSince(lastSuccess)) { groups = [] }
        return groups.compactMap { group in
            let valid = group.windows.filter { ($0.reset ?? .distantFuture) > now }
            return valid.isEmpty ? nil : .init(name: group.name, windows: valid, lastKnown: retryAt != nil)
        }
    }

    /// agy can report remaining_fraction == 1 for a window that has already started (small use
    /// is below its granularity) with a genuine reset, while an idle account returns a
    /// "now + 5h" placeholder. A real deadline stays put between reads; the placeholder moves
    /// with the clock. Reveal the countdown only once two reads at least 30s apart agree.
    private func confirmActiveFiveHour(_ fresh: [AntigravityQuotaGroup], now: Date) -> [AntigravityQuotaGroup] {
        var seen: [String: (at: Date, reset: Date)] = [:]
        let result = fresh.map { group in
            AntigravityQuotaGroup(name: group.name, windows: group.windows.map { window in
                guard window.label == "5H", window.fraction == 1, window.reset == nil,
                      let observed = window.observedReset, observed > now else { return window }
                if let previous = fullFiveHour[group.name], abs(observed.timeIntervalSince(previous.reset)) <= 5 {
                    seen[group.name] = previous
                    return now.timeIntervalSince(previous.at) >= 30 ? window.revealingObservedReset() : window
                }
                seen[group.name] = (now, observed)
                return window
            }, lastKnown: group.lastKnown)
        }
        fullFiveHour = seen
        return result
    }
}
