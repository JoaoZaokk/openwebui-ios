import Foundation

/// A generic workspace item (knowledge base, prompt, tool, function). Decoded
/// tolerantly so the different shapes (name/title/command, meta.description)
/// all map to a common id/name/description.
public struct OWNamedItem: Decodable, Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var description: String?
    /// A prompt's text — what "Usar no chat" puts in the composer.
    public var content: String?
    /// A function's kind: "filter", "action" or "pipe".
    public var type: String?

    enum CodingKeys: String, CodingKey { case id, name, title, command, description, meta, content, type }
    struct Meta: Decodable { var description: String? }

    public init(id: String, name: String, description: String? = nil,
                content: String? = nil, type: String? = nil) {
        self.id = id; self.name = name; self.description = description
        self.content = content; self.type = type
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let command = try? c.decodeIfPresent(String.self, forKey: .command)
        if let s = try? c.decode(String.self, forKey: .id) { id = s }
        else if let i = try? c.decode(Int.self, forKey: .id) { id = String(i) }
        else { id = command ?? UUID().uuidString }
        name = (try? c.decodeIfPresent(String.self, forKey: .name)).flatMap { $0 }
            ?? (try? c.decodeIfPresent(String.self, forKey: .title)).flatMap { $0 }
            ?? command ?? id
        let meta = try? c.decodeIfPresent(Meta.self, forKey: .meta)
        description = (try? c.decodeIfPresent(String.self, forKey: .description)).flatMap { $0 }
            ?? meta?.description
        content = (try? c.decodeIfPresent(String.self, forKey: .content)).flatMap { $0 }
        type = (try? c.decodeIfPresent(String.self, forKey: .type)).flatMap { $0 }
    }
}

/// A document in a knowledge base.
public struct OWKnowledgeFile: Decodable, Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var size: Int?

    enum CodingKeys: String, CodingKey { case id, filename, meta }
    struct Meta: Decodable { var name: String?; var size: Int? }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        let meta = (try? c.decodeIfPresent(Meta.self, forKey: .meta)).flatMap { $0 }
        let filename = (try? c.decodeIfPresent(String.self, forKey: .filename)).flatMap { $0 }
        name = meta?.name ?? filename ?? id
        size = meta?.size
    }
}

extension OpenWebUIClient {
    /// GET /api/v1/knowledge/ → `{ items: [...] }`.
    public func knowledgeBases() async throws -> [OWNamedItem] {
        try decodeList(OWNamedItem.self, try await send(request("/api/v1/knowledge/")), key: "items")
    }
    /// GET /api/v1/prompts/ → `[...]`.
    public func prompts() async throws -> [OWNamedItem] {
        try decodeList(OWNamedItem.self, try await send(request("/api/v1/prompts/")))
    }
    /// GET /api/v1/tools/ → `[...]`.
    public func tools() async throws -> [OWNamedItem] {
        try decodeList(OWNamedItem.self, try await send(request("/api/v1/tools/")))
    }
    /// The documents in a knowledge base: `GET /api/v1/knowledge/{id}/files`
    /// (`{items, total}`, first page), or on servers without that route the
    /// base's own record, `GET /api/v1/knowledge/{id}` → `{files: [...]}`.
    public func knowledgeFiles(_ id: String) async throws -> [OWKnowledgeFile] {
        let enc = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        do {
            return try decodeList(OWKnowledgeFile.self,
                                  try await send(request("/api/v1/knowledge/\(enc)/files")), key: "items")
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return try decodeList(OWKnowledgeFile.self,
                                  try await send(request("/api/v1/knowledge/\(enc)")), key: "files")
        }
    }
    /// GET /api/v1/functions/ → `[...]`.
    public func functions() async throws -> [OWNamedItem] {
        try decodeList(OWNamedItem.self, try await send(request("/api/v1/functions/")))
    }
}
