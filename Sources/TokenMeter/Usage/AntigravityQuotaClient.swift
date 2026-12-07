import Foundation
import Darwin

/// Only the supported, non-interactive account command is used; no credentials,
/// conversations, model prompts or private service endpoints are needed.
struct AntigravityQuotaGroup: Equatable {
    struct Window: Equatable {
        let label: String
        let fraction: Double
        let reset: Date?
    }
    let name: String
    let windows: [Window]
}

enum AntigravityQuotaClient {
    static func parse(_ data: Data) -> [AntigravityQuotaGroup] {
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
        guard let result = try? JSONDecoder().decode(Envelope.self, from: data),
              result.status == "SUCCESS", result.command.name == "usage" else { return [] }
        let iso = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return result.command.data.groups.compactMap { group in
            let windows: [AntigravityQuotaGroup.Window] = group.buckets.compactMap { bucket in
                guard let fraction = bucket.remaining_fraction, (0...1).contains(fraction),
                      let id = bucket.window, let label = ["5h": "5H", "weekly": "7D"][id] else { return nil }
                let reset = bucket.reset_time.flatMap { iso.date(from: $0) ?? fractional.date(from: $0) }
                return .init(label: label, fraction: fraction, reset: reset)
            }.sorted { $0.label < $1.label }
            guard !windows.isEmpty else { return nil }
            return .init(name: group.name, windows: windows)
        }
    }

    static func executableURL() -> URL? {
        let fm = FileManager.default
        let paths = [fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/agy").path,
                     "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]
            + (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":")
                .filter { $0.hasPrefix("/") }.map { "\($0)/agy" }
        return paths.first(where: fm.isExecutableFile(atPath:)).map { URL(fileURLWithPath: $0) }
    }

    static func read(_ executable: URL, timeout: TimeInterval = 20) -> [AntigravityQuotaGroup] {
        let p = Process(), pipe = Pipe()
        p.executableURL = executable
        p.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        p.arguments = ["usage", "--json"]
        p.standardInput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        p.standardOutput = pipe
        do { try p.run() } catch { return [] }
        defer {
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
            p.waitUntilExit()
            try? pipe.fileHandleForReading.close()
        }
        try? pipe.fileHandleForWriting.close()
        let stop = ProcessInfo.processInfo.systemUptime + timeout
        var data = Data()
        while ProcessInfo.processInfo.systemUptime < stop {
            var fd = pollfd(fd: pipe.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&fd, 1, 100)
            if ready < 0 { if errno == EINTR { continue }; return [] }
            guard ready > 0 else { continue }
            let bytes = pipe.fileHandleForReading.availableData
            if bytes.isEmpty {
                while p.isRunning && ProcessInfo.processInfo.systemUptime < stop {
                    Thread.sleep(forTimeInterval: 0.01)
                }
                guard !p.isRunning, p.terminationStatus == 0 else { return [] }
                return parse(data)
            }
            guard data.count + bytes.count <= 512 * 1024 else { return [] }
            data.append(bytes)
        }
        return []
    }
}

actor AntigravityQuotaService {
    private var policy = CodexQuotaRefreshPolicy()
    private var groups: [AntigravityQuotaGroup] = []
    private let clientRoots: [URL]
    private let executableURL: () -> URL?
    private let read: (URL) -> [AntigravityQuotaGroup]

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
         executableURL: @escaping () -> URL? = AntigravityQuotaClient.executableURL,
         read: @escaping (URL) -> [AntigravityQuotaGroup] = { AntigravityQuotaClient.read($0) }) {
        clientRoots = ["antigravity", "antigravity-cli"].map { home.appendingPathComponent(".gemini/\($0)") }
        self.executableURL = executableURL
        self.read = read
    }

    func refresh(_ trigger: CodexQuotaRefreshTrigger, now: Date = Date()) -> [AntigravityQuotaGroup] {
        let clients = clientRoots.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !clients.isEmpty, let executable = executableURL() else { groups = []; return [] }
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
        if policy.beginAttempt(trigger: trigger, isActive: recent, noSubscription: false, now: now) {
            groups = read(executable)
        }
        return groups.compactMap { group in
            let valid = group.windows.filter { ($0.reset ?? .distantFuture) > now }
            return valid.isEmpty ? nil : .init(name: group.name, windows: valid)
        }
    }
}
