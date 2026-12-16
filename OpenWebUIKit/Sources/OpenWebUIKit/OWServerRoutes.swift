import Foundation

/// Routes Open WebUI renamed between releases, and which one this server answers.
///
/// - Background generation (chat titles, follow-up questions): `/api/v1/tasks/…`
///   up to 0.13.x, `/api/v1/system_model/…` from 0.14.0, where the old path gets
///   405 from the web app's catch-all.
/// - Terminal connections: `/api/v1/terminals/` up to 0.13.4, `/api/v1/machines/`
///   from 0.13.5, with the same proxy below the id (`/{id}/{path}`, the shell
///   socket at `/{id}/api/terminals/{shell}`). There a GET of the old list is
///   answered by the web app's HTML page, status 200.
///
/// The old route goes first, since every server released before December 2026
/// has it; the one that answered is kept until the app points at another server
/// (`OpenWebUIClient.updateConfig`).
final class OWServerRoutes: @unchecked Sendable {
    static let taskPrefixes = ["/api/v1/tasks", "/api/v1/system_model"]
    static let terminalPrefixes = ["/api/v1/terminals", "/api/v1/machines"]

    private let lock = NSLock()
    private var task: String?
    private var terminal: String?

    var taskPrefix: String? { lock.withLock { task } }
    var terminalPrefix: String { lock.withLock { terminal } ?? Self.terminalPrefixes[0] }

    func learnTask(_ prefix: String) { lock.withLock { task = prefix } }
    func learnTerminal(_ prefix: String) { lock.withLock { terminal = prefix } }
    func forget() { lock.withLock { task = nil; terminal = nil } }

    /// The prefixes to try, the one this server answered first.
    static func order(_ all: [String], known: String?) -> [String] {
        guard let known, all.contains(known) else { return all }
        return [known] + all.filter { $0 != known }
    }

    /// The route itself is missing, as opposed to the route answering 404 about
    /// what was asked ("Model not found"): FastAPI's own 404 says "Not Found",
    /// and the web app's catch-all answers a POST with 405.
    static func isMissingRoute(_ error: Error) -> Bool {
        guard case OWError.http(let code, let detail) = error else { return false }
        if code == 405 { return true }
        return code == 404 && (detail == nil || detail == "Not Found")
    }
}

extension OpenWebUIClient {

    /// POSTs a background generation call (`title`, `follow_up`) to the route
    /// this server has, falling back across the 0.14.0 rename.
    func sendTask(_ operation: String, body: OWTaskBody) async throws -> Data {
        var lastError: Error?
        for prefix in OWServerRoutes.order(OWServerRoutes.taskPrefixes, known: routes.taskPrefix) {
            var req = try jsonRequest("\(prefix)/\(operation)/completions", method: "POST", body: body)
            req.timeoutInterval = Self.taskTimeout
            do {
                let data = try await send(req, long: true)
                routes.learnTask(prefix)
                return data
            } catch where OWServerRoutes.isMissingRoute(error) {
                lastError = error
            }
        }
        throw lastError ?? OWError.http(404, nil)
    }

    /// The terminal list from the route this server has (`terminals` before
    /// 0.13.5, `machines` after). A list that is not JSON — the web app's page —
    /// or a missing route sends the request to the other name.
    func fetchTerminalServers() async throws -> [OWTerminalServer] {
        let known = routes.terminalPrefix
        let order = OWServerRoutes.order(OWServerRoutes.terminalPrefixes,
                                         known: known == OWServerRoutes.terminalPrefixes[0] ? nil : known)
        var lastError: Error?
        for prefix in order {
            do {
                let list = try decodeList(OWTerminalServer.self, try await send(request("\(prefix)/")))
                routes.learnTerminal(prefix)
                return list
            } catch let error as OWError {
                if case .decoding = error { lastError = error; continue }
                if OWServerRoutes.isMissingRoute(error) { lastError = error; continue }
                throw error
            }
        }
        throw lastError ?? OWError.http(404, nil)
    }
}
