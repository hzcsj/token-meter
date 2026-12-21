import Foundation

struct LocalUsageSnapshot: Codable, Equatable {
    let claude: UsageSummary?
    let codex: UsageSummary?
    let openCode: UsageSummary?
    let antigravity: UsageSummary?
    let qoder: UsageSummary?
    let codexQuota: CodexQuota?

    init(
        claude: UsageSummary?,
        codex: UsageSummary?,
        openCode: UsageSummary?,
        antigravity: UsageSummary? = nil,
        qoder: UsageSummary? = nil,
        codexQuota: CodexQuota?
    ) {
        self.claude = claude
        self.codex = codex
        self.openCode = openCode
        self.antigravity = antigravity
        self.qoder = qoder
        self.codexQuota = codexQuota
    }
}

struct UsageSnapshotStore {
    private let fileURL: URL

    init(directory: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("token-meter", isDirectory: true),
         pricingKey: String = PricingEngine.shared.cacheKey) {
        fileURL = directory.appendingPathComponent("usage_snapshot_v1_\(pricingKey).json")
    }

    func load() -> LocalUsageSnapshot? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode(LocalUsageSnapshot.self, from: data)
    }

    func save(_ snapshot: LocalUsageSnapshot) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }
}

// Initialize and scan the potentially large file caches off the UI actor.
// Each mutable incremental cache belongs to this actor and scans never overlap.
private actor LocalUsageScanner {
    private let previous: LocalUsageSnapshot?
    private lazy var claude = LegacyUsageArchive.load(.claude, previous: previous?.claude) {
        try ClaudeUsageScanner().scan()
    }
    private lazy var openCode = LegacyUsageArchive.load(.openCode, previous: previous?.openCode) {
        try OpenCodeUsageScanner().scan()
    }
    private lazy var codex = CodexUsageScanner()
    private lazy var antigravity = AntigravityUsageScanner()
    private lazy var qoder = QoderUsageScanner()

    init(previous: LocalUsageSnapshot?) {
        self.previous = previous
    }

    func scan() -> LocalUsageSnapshot {
        // Worker actors do not have the main run loop's frequent autorelease drain.
        // Chunk/file pools bound cold-scan memory; this pool also drains aggregation.
        autoreleasepool {
            let now = Date()
            let (codexUsage, quota) = codex.scan()
            return LocalUsageSnapshot(
                claude: claude.summary(now: now),
                codex: codexUsage,
                openCode: openCode.summary(now: now),
                antigravity: antigravity.scan(),
                qoder: qoder.scan(),
                codexQuota: quota
            )
        }
    }
}

@MainActor
final class LocalUsageService {
    private let store: UsageSnapshotStore
    private let scan: () async -> LocalUsageSnapshot
    private var lastRefreshAt: Date = .distantPast
    private(set) var snapshot: LocalUsageSnapshot?
    private(set) var isRefreshing = false

    var isLoading: Bool { snapshot == nil }

    init(store: UsageSnapshotStore = UsageSnapshotStore(),
         scan: (() async -> LocalUsageSnapshot)? = nil) {
        self.store = store
        let previous = store.load()
        let scanner = LocalUsageScanner(previous: previous)
        self.scan = scan ?? { await scanner.scan() }
        snapshot = previous
    }

    @discardableResult
    func refresh(force: Bool = false) async -> Bool {
        guard !isRefreshing,
              force || Date().timeIntervalSince(lastRefreshAt) >= 5 else { return false }
        isRefreshing = true
        let updated = await scan()
        // Keep the previous complete snapshot visible until all sources finish.
        // A failed Codex source scan must not erase its last complete summary.
        let retained = LocalUsageSnapshot(
            claude: updated.claude,
            codex: updated.codex ?? snapshot?.codex,
            openCode: updated.openCode,
            antigravity: updated.antigravity,
            qoder: updated.qoder,
            codexQuota: updated.codexQuota ?? snapshot?.codexQuota
        )
        snapshot = retained
        store.save(retained)
        lastRefreshAt = Date()
        isRefreshing = false
        return true
    }
}
