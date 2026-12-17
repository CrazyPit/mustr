import Foundation
import MustrFFI

// What the mustr library reports. See ffi/src/lib.rs for the source of truth.

enum Activity: String, Codable {
    case idle, working, waiting, done

    /// What Codex says with the title of its terminal: a spinner while it works, and
    /// "Action Required" when it asks for something. Otherwise nothing is going on,
    /// which is how a turn ends, one stopped with Escape too. Its hooks miss that,
    /// and ask the user to trust them first.
    init(codexTitle title: String) {
        if title.contains("Action Required") {
            self = .waiting
        } else if let first = title.unicodeScalars.first, (0x2801...0x28FF).contains(first.value) {
            self = .working
        } else {
            self = .idle
        }
    }
}

struct Agent: Codable, Equatable {
    let id: String
    let slug: String
    let kind: String
    /// The agent's own session, once it has one.
    let sessionId: String?
    /// The live pid holding the agent, wherever it was started.
    let pid: Int32?
    let activity: Activity?
    /// Someone asked to open it here: `mustr agent open --gui`.
    let startRequested: Bool
}

struct Workspace: Codable, Equatable {
    /// Survives renames.
    let id: String
    /// Names the folder, and never changes from here.
    let slug: String
    /// What to call it on screen.
    let name: String
    let description: String?
    let path: String
    let agents: [Agent]
}

struct Project: Codable, Equatable {
    let slug: String
    /// What to call it on screen.
    let name: String
    let defaultAgent: String
    /// Takes no second workspace.
    let singleWorkspace: Bool
    let workspaces: [Workspace]

    /// The workspace that is shown as the project itself.
    var only: Workspace? { singleWorkspace && workspaces.count == 1 ? workspaces[0] : nil }
    var takesWorkspaces: Bool { !singleWorkspace || workspaces.isEmpty }

    /// What to call a workspace of this project, from the project down.
    func path(to ws: Workspace) -> [String] {
        only != nil ? [name] : [name, ws.name]
    }
}

struct Snapshot: Codable, Equatable {
    var projects: [Project] = []

    func find(_ id: String) -> (Project, Workspace)? {
        for p in projects {
            if let ws = p.workspaces.first(where: { $0.id == id }) { return (p, ws) }
        }
        return nil
    }
}

struct Source: Codable, Equatable {
    let slug: String
    let path: String
    let git: Bool
}

struct WorkspaceDetail: Codable, Equatable {
    struct Mount: Codable, Equatable {
        let slug: String
        let kind: String
        let detail: String
    }
    let sources: [Mount]
    let artifacts: [String]
}

struct Created: Codable {
    let id: String?
    let slug: String
}

struct StartRequest: Codable {
    /// False when another app took it first.
    let taken: Bool
    let prompt: String
}

struct MustrError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// The mustr library. Every call runs on one background queue, so file and git
/// I/O never blocks the UI, and results come back on the main queue.
final class Mustr {
    static let shared = Mustr()

    let root: String
    /// The CLI bundled with the app; it launches agents and serves their hooks.
    let binary = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/mustr").path

    private let queue = DispatchQueue(label: "mustr.store", qos: .userInitiated)

    private init() {
        root = ProcessInfo.processInfo.environment["MUSTR_ROOT"]
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".mustr").path
    }

    func call<T: Decodable>(
        _ op: String, _ args: [String: Any] = [:], as: T.Type,
        then: @escaping (Result<T, Error>) -> Void
    ) {
        queue.async { [root] in
            let result = Result { try Self.run(root, op, args) as T }
            DispatchQueue.main.async { then(result) }
        }
    }

    /// For requests whose answer does not matter, only whether they worked.
    func call(_ op: String, _ args: [String: Any], then: @escaping (Error?) -> Void) {
        call(op, args, as: Ignored.self) { result in
            if case .failure(let error) = result { then(error) } else { then(nil) }
        }
    }

    /// Installed, the app puts the `mustr` command on PATH and the skill where coding
    /// agents look for it. Not from a disk image or a build folder, which go away.
    func setUpCommand() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let app = Bundle.main.bundlePath
        guard app.hasPrefix("/Applications/") || app.hasPrefix(home + "/Applications/") else { return }
        queue.async { [binary] in
            let setup = Process()
            setup.executableURL = URL(fileURLWithPath: binary)
            setup.arguments = ["setup"]
            do {
                try setup.run()
                setup.waitUntilExit()
            } catch { NSLog("mustr setup: %@", error.localizedDescription) }
        }
    }

    private struct Ignored: Decodable { init(from decoder: Decoder) {} }
    private struct Reply<T: Decodable>: Decodable {
        let ok: T?
        let error: String?
    }

    private static func run<T: Decodable>(_ root: String, _ op: String, _ args: [String: Any]) throws -> T {
        var request = args
        request["op"] = op
        let body = String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self)
        guard let raw = mustr_call(root, body) else { throw MustrError(message: "no reply from mustr") }
        defer { mustr_free(raw) }
        let data = Data(bytes: raw, count: strlen(raw))
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        // `{"ok": null}` is a success without a value.
        if T.self == Ignored.self {
            let reply = try decoder.decode(Reply<Ignored>.self, from: data)
            if let message = reply.error { throw MustrError(message: message) }
            return try decoder.decode(T.self, from: Data("{}".utf8))
        }
        let reply = try decoder.decode(Reply<T>.self, from: data)
        if let message = reply.error { throw MustrError(message: message) }
        guard let value = reply.ok else { throw MustrError(message: "empty reply from mustr") }
        return value
    }
}

extension Workspace {
    /// The address every workspace request takes.
    func target(in project: String) -> [String: Any] {
        ["project": project, "workspace": slug]
    }
}
