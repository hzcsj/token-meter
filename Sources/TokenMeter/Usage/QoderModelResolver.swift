import CryptoKit
import Foundation

/// A Stop event identifies a selection. Only an independently metered request can add usage.
final class QoderModelResolver {
    struct Reference: Codable, Equatable {
        let session: String
        let selection: String
        let turn: String?
        let parentSelection: String?
    }

    enum Evidence: Codable, Equatable {
        case named(String), unknown(String), route, conflict
    }

    private let root: URL
    private let key: SymmetricKey
    private let publicName: (String) -> String?
    private var scanned: [URL: FileSignature] = [:]

    init(projects: URL, salt: UUID,
         publicName: @escaping (String) -> String? = PricingEngine.shared.publicModelName) {
        self.publicName = publicName
        root = projects.deletingLastPathComponent().appendingPathComponent("logs/sessions")
        // Bind local correlation to this installation and volume. Neither the volume ID
        // nor the derived key is written to history.
        let volume = try? FileManager.default.homeDirectoryForCurrentUser.resourceValues(forKeys: [.volumeUUIDStringKey])
        key = SymmetricKey(data: SHA256.hash(data: Data((salt.uuidString + (volume?.volumeUUIDString ?? "")).utf8)))
    }

    static func isRoute(_ value: String) -> Bool {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let tier = name.prefix { $0 != "(" && $0 != "（" }.trimmingCharacters(in: .whitespaces)
        return ["auto", "ultimate", "fast", "efficient", "ultra", "pro", "standard", "confidential",
                "自动", "旗舰", "高级", "基础", "机密"].contains(tier)
    }

    private func digest(_ value: String) -> String {
        Data(HMAC<SHA256>.authenticationCode(for: Data(value.utf8), using: key)).base64EncodedString()
    }

    func reference(session: String, selection: String, turn: String?, parentSession: String? = nil) -> Reference {
        let scoped = digest(session + ":" + selection)
        return Reference(session: session, selection: scoped,
                         turn: turn.flatMap { $0.isEmpty ? nil : digest(scoped + ":" + $0) },
                         parentSelection: parentSession.map { digest($0 + ":" + selection) })
    }

    enum Scope { case session, parent }

    /// Only paths from the project tree can select a diagnostic directory.
    func collect(for file: URL, allowParent: Bool, into bindings: inout [String: Evidence]) -> Scope {
        let session = file.deletingPathExtension().lastPathComponent
        let directory = file.deletingLastPathComponent()
        let child = directory.lastPathComponent == "subagents"
        let parent = directory.deletingLastPathComponent()
        let project = child ? parent.deletingLastPathComponent() : directory
        guard (try? isDirectory(root.deletingLastPathComponent())) == true,
              (try? isDirectory(root)) == true, !session.isEmpty, session != ".", session != ".." else { return .session }
        let found = collect(project: project, session: session, into: &bindings)
        guard child, allowParent, !found else { return .session }
        _ = collect(project: project, session: parent.lastPathComponent, into: &bindings)
        return .parent
    }

    private func isDirectory(_ url: URL) throws -> Bool {
        let info = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        return info.isDirectory == true && info.isSymbolicLink == false
    }

    /// An empty, inaccessible or symlinked child directory must not authorize a parent lookup.
    private func collect(project: URL, session: String, into bindings: inout [String: Evidence]) -> Bool {
        var found = false
        for group in Set([project.lastPathComponent, "-"]) {
            let workspace = root.appendingPathComponent(group)
            let folder = workspace.appendingPathComponent(session)
            let segments = folder.appendingPathComponent("segments")
            do {
                guard try isDirectory(workspace), try isDirectory(folder), try isDirectory(segments) else {
                    found = true
                    continue
                }
                found = true
                let files = try FileManager.default.contentsOfDirectory(at: segments,
                    includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])
                for url in files where url.pathExtension == "jsonl" {
                    guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                          info.isRegularFile == true, info.isSymbolicLink == false,
                          let signature = FileSignature(url: url), scanned[url] != signature,
                          let events = try? read(url, session: session) else { continue }
                    for (ref, model) in events { record(model, for: ref, into: &bindings) }
                    scanned[url] = signature
                }
            } catch CocoaError.fileReadNoSuchFile { continue }
            catch { found = true }
        }
        return found
    }

    private func record(_ model: String, for ref: Reference, into bindings: inout [String: Evidence]) {
        let proof = digest("model:" + model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        let evidence: Evidence
        if Self.isRoute(model) { evidence = .route }
        else if let name = publicName(model) { evidence = .named(name) }
        else { evidence = .unknown(proof) }

        // Promote an unknown only when the same name is recognized. A disagreement
        // remains a conflict even after either diagnostic segment rotates out.
        for id in [ref.selection, ref.turn].compactMap({ $0 }) {
            if let old = bindings[id], old != evidence, old != .unknown(proof) {
                bindings[id] = .conflict
            } else {
                bindings[id] = evidence
            }
        }
    }

    private func read(_ url: URL, session: String) throws -> [(Reference, String)] {
        let decoder = JSONDecoder()
        let sessionHash = QoderUsageIndex.fingerprint(session)
        var events = [(Reference, String)]()
        try JSONLStreamReader().read(url) { line in
            guard let event = try? decoder.decode(Event.self, from: line),
                  let hook = event.data.hook_input, hook.hook_event_name == "Stop",
                  hook.session_id == session, !hook.model.isEmpty,
                  let selection = hook.parent_business_info.model_key, !selection.isEmpty else { return }
            let ref = reference(session: sessionHash, selection: selection, turn: hook.parent_request_set_id)
            events.append((ref, hook.model))
        }
        return events
    }

    private struct Event: Decodable {
        let data: Payload
        struct Payload: Decodable { let hook_input: Hook? }
        struct Hook: Decodable {
            let hook_event_name, session_id, model: String
            let parent_request_set_id: String?
            let parent_business_info: Identity
        }
        struct Identity: Decodable {
            let model_key: String?
            private struct Key: Decodable { let model_key: String? }

            init(from decoder: Decoder) throws {
                let value = try decoder.singleValueContainer()
                if let json = try? value.decode(String.self) {
                    model_key = try JSONDecoder().decode(Key.self, from: Data(json.utf8)).model_key
                } else {
                    model_key = try value.decode(Key.self).model_key
                }
            }
        }
    }
}
