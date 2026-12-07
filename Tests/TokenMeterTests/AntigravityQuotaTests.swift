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
        let groups = AntigravityQuotaClient.parse(Data(rows.utf8))
        XCTAssertEqual(groups.map(\.name), ["Gemini Models", "Claude and GPT models"])
        XCTAssertEqual(groups[0].windows.map(\.label), ["5H", "7D"])
        XCTAssertEqual(groups[0].windows.map(\.fraction), [0, 0.81])
        XCTAssertTrue(groups[0].windows.allSatisfy { $0.reset != nil })
        XCTAssertEqual(groups[1].windows.map(\.fraction), [1])
        XCTAssertTrue(AntigravityQuotaClient.parse(Data(rows.replacingOccurrences(of: "SUCCESS", with: "ERROR").utf8)).isEmpty)
        XCTAssertTrue(AntigravityQuotaClient.parse(Data(rows.replacingOccurrences(of: "\"usage\"", with: "\"other\"").utf8)).isEmpty)
    }

    func testLiveCLIWhenRequested() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["TOKENMETER_TEST_AGY_USAGE"] == "1")
        let exe = try XCTUnwrap(AntigravityQuotaClient.executableURL())
        let groups = AntigravityQuotaClient.read(exe)
        XCTAssertFalse(groups.isEmpty)
        for group in groups {
            XCTAssertEqual(Set(group.windows.map(\.label)), Set(["5H", "7D"]))
        }
    }
}
