import XCTest
@testable import TokenMeter

final class AntigravityQuotaTests: XCTestCase {
    func testOfficialGroupsPreferWindowOverNamesAndDoNotInventMissingValues() throws {
        let rows = """
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
           {"name":"Gemini Models","buckets":[
               {"window":"weekly","remaining_fraction":0.81,"reset_time":"2027-02-01T10:00:00.123Z"},
               {"window":"5h","remaining_fraction":0,"reset_time":"2027-01-28T12:00:00Z"}]},
           {"name":"Claude and GPT models","buckets":[
               {"window":"5h","remaining_fraction":1},{"window":"weekly"},
               {"window":"monthly","remaining_fraction":0.9},{"window":"weekly","remaining_fraction":1.2}]},
           {"name":"Missing","buckets":[]}]}}}
        """
        guard case .observed(let groups) = AntigravityQuotaClient.decode(Data(rows.utf8)) else { return XCTFail("Missing groups") }
        XCTAssertEqual(groups.map(\.name), ["Gemini Models", "Claude and GPT models"])
        XCTAssertEqual(groups[0].windows.map(\.label), ["5H", "7D"])
        XCTAssertEqual(groups[0].windows.map(\.fraction), [0, 0.81])
        XCTAssertTrue(groups[0].windows.allSatisfy { $0.reset != nil })
        XCTAssertEqual(groups[1].windows.map(\.fraction), [1])
        XCTAssertEqual(AntigravityQuotaClient.decode(Data(rows.replacingOccurrences(of: "SUCCESS", with: "ERROR").utf8)), .unverifiedAccount)
        XCTAssertEqual(AntigravityQuotaClient.decode(Data(rows.replacingOccurrences(of: "\"usage\"", with: "\"other\"").utf8)), .unverifiedAccount)
    }

    func testLiveCLIWhenRequested() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["TOKENMETER_TEST_AGY_USAGE"] == "1")
        let exe = try XCTUnwrap(AntigravityQuotaClient.executableURL())
        guard case .observed(let groups) = AntigravityQuotaClient.read(exe) else { return XCTFail("Failed official quota read") }
        XCTAssertFalse(groups.isEmpty)
        for group in groups {
            XCTAssertFalse(group.windows.isEmpty)
            XCTAssertTrue(Set(group.windows.map(\.label)).isSubset(of: ["5H", "7D"]))
        }
    }

    func testFullEpochWindowRendersWithoutInventingReset() {
        let data = Data(#"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Claude and GPT models","buckets":[{"window":"5h","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"},{"window":"weekly","remaining_fraction":0.4,"reset_time":"2000-01-01T00:00:00Z"}]}]}}}"#.utf8)
        guard case .observed(let groups) = AntigravityQuotaClient.decode(data) else { return XCTFail() }
        let rows = MenuQuotaSection.sections(codex: nil, google: groups, now: Date()).flatMap(\.rows)
        XCTAssertEqual(rows.map(\.remaining), ["100%"])
        XCTAssertEqual(rows.map(\.countdown), ["—"])
    }

    func testMovingFullFiveHourDeadlineAndActiveWindows() throws {
        let iso = ISO8601DateFormatter()
        let start = Date(timeIntervalSince1970: 1_796_620_800)
        let activeReset = start.addingTimeInterval(3600)
        for offset in [0.0, 13.0] {
            let now = start.addingTimeInterval(offset)
            let placeholder = iso.string(from: now.addingTimeInterval(5 * 3600))
            let fixed = iso.string(from: activeReset)
            let data = Data("""
            {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
                {"name":"Gemini Models","buckets":[
                    {"window":"5h","remaining_fraction":1,"reset_time":"\(placeholder)"},
                    {"window":"weekly","remaining_fraction":1,"reset_time":"\(fixed)"}]},
                {"name":"Other","buckets":[
                    {"window":"5h","remaining_fraction":0.9999,"reset_time":"\(fixed)"}]}]}}}
            """.utf8)
            guard case .observed(let groups) = AntigravityQuotaClient.decode(data) else { return XCTFail() }
            XCTAssertNil(groups[0].windows[0].reset)
            XCTAssertEqual(groups[0].windows[1].reset, activeReset)
            XCTAssertEqual(groups[1].windows[0].reset, activeReset)
            let codex = CodexQuota(planType: "pro", model: "Codex", windows: [
                .init(sourceSlot: "primary", usedPercent: 0, windowMinutes: 300, resetsAt: activeReset)])
            let rows = MenuQuotaSection.sections(codex: codex, google: groups, now: now).flatMap(\.rows)
            XCTAssertEqual(rows.map(\.remaining), ["100%", "100%", "100%", "<100%"])
            XCTAssertEqual(rows.map { $0.countdown == "—" }, [false, true, false, false])
            XCTAssertEqual(rows.map { $0.timeShare.isEmpty }, [false, true, false, false])
        }
    }

    func testNonzeroDiagnosticsDistinguishNetworkFromAuthAndUnknown() {
        for (text, expected): (String, AntigravityQuotaRead) in [
            ("dial: no such host", .transientFailure), ("context deadline exceeded", .transientFailure),
            ("unauthenticated: timeout", .unverifiedAccount), ("unknown failure", .unverifiedAccount)] {
            XCTAssertEqual(AntigravityQuotaClient.decode(Data(), exitCode: 1, diagnostic: Data(text.utf8)), expected)
        }
    }

    func testSubprocessTimeoutAndSeparateStderr() throws {
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: temp) }
        let stub = temp.appendingPathComponent("agy")
        func run(_ script: String, timeout: TimeInterval = 5) throws -> AntigravityQuotaRead {
            try Data(("#!/bin/sh\n" + script).utf8).write(to: stub)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stub.path)
            return AntigravityQuotaClient.read(stub, timeout: timeout)
        }
        XCTAssertEqual(try run("exec /bin/sleep 2", timeout: 0.2), .transientFailure)
        XCTAssertEqual(try run("echo 'context deadline exceeded' >&2; exit 1"), .transientFailure)
        XCTAssertEqual(try run("echo 'not logged in' >&2; exit 1"), .unverifiedAccount)
        let empty = #"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[]}}}"#
        XCTAssertEqual(try run("echo 'unrelated diagnostic' >&2; echo '\(empty)'"), .observed([]))
    }

    func testTemporaryFailureRetryAndAccountChange() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".gemini/antigravity-cli"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let base = Date()
        let group = AntigravityQuotaGroup(name: "Gemini Models", windows: [
            .init(label: "5H", fraction: 0.7, reset: base.addingTimeInterval(100)),
            .init(label: "7D", fraction: 0.5, reset: nil)])
        var replies: [AntigravityQuotaRead] = [.observed([group]), .transientFailure, .transientFailure, .observed([group]), .unverifiedAccount, .transientFailure, .observed([])]
        let service = AntigravityQuotaService(home: home, executableURL: { URL(fileURLWithPath: "/test/agy") },
            read: { _ in replies.removeFirst() })
        func get(_ offset: Double, _ trigger: CodexQuotaRefreshTrigger) async -> [AntigravityQuotaGroup] {
            await service.refresh(trigger, now: base.addingTimeInterval(offset))
        }
        let fresh = await get(0, .startup)
        XCTAssertEqual(fresh, [group])
        let stale = await get(60, .menu)
        XCTAssertEqual(stale.first?.lastKnown, true)
        let debounced = await get(61, .menu)
        XCTAssertEqual(debounced, stale)
        let retry = await get(120, .periodic)
        XCTAssertEqual(retry.first?.windows.map(\.label), ["7D"])
        let recovered = await get(240, .periodic)
        XCTAssertEqual(recovered.first?.lastKnown, false)
        let logout = await get(300, .menu)
        let offline = await get(360, .menu)
        let noQuota = await get(420, .periodic)
        XCTAssertTrue(logout.isEmpty && offline.isEmpty && noQuota.isEmpty)
        XCTAssertTrue(replies.isEmpty)
    }

    func testStaleQuotaExpiresEvenWithoutResetDate() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".gemini/antigravity"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        var first = true
        let service = AntigravityQuotaService(home: home, executableURL: { URL(fileURLWithPath: "/test/agy") }, read: { _ in
            defer { first = false }
            return first ? .observed([.init(name: "Gemini", windows: [.init(label: "5H", fraction: 1, reset: nil)])]) : .transientFailure
        })
        let now = Date()
        _ = await service.refresh(.startup, now: now)
        let cached = await service.refresh(.periodic, now: now.addingTimeInterval(1800))
        XCTAssertEqual(cached.first?.lastKnown, true)
        let expired = await service.refresh(.periodic, now: now.addingTimeInterval(2700))
        XCTAssertTrue(expired.isEmpty)
    }

    func testStableFullFiveHourDeadlineIsRevealedButMovingOneIsNot() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".gemini/antigravity-cli"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let base = Date()
        let real = base.addingTimeInterval(4 * 3600)
        var moving = false
        var clock = base
        let service = AntigravityQuotaService(home: home, executableURL: { URL(fileURLWithPath: "/test/agy") }, read: { _ in
            let reset = moving ? clock.addingTimeInterval(5 * 3600) : real
            return .observed([.init(name: "Claude", windows: [.init(label: "5H", fraction: 1, reset: reset)])])
        })
        func reset(_ offset: Double) async -> Date? {
            clock = base.addingTimeInterval(offset)
            return await service.refresh(.menu, now: clock).first?.windows.first?.reset
        }
        let first = await reset(0)
        XCTAssertNil(first)
        let second = await reset(60)
        XCTAssertEqual(second, real)
        let third = await reset(360)
        XCTAssertEqual(third, real)
        moving = true
        let moved = await reset(420)
        XCTAssertNil(moved)
        let movedAgain = await reset(480)
        XCTAssertNil(movedAgain)
    }
}
