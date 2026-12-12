import SwiftUI
import SwiftData
import OpenWebUIKit

/// Loads and mutates the user's chat list from Open WebUI.
@MainActor
final class ChatStore: ObservableObject {
    @Published var chats: [OWChatSummary] = []
    @Published var loading = false
    @Published var error: String?
    /// The account's folders, and the chats of those that have been opened. A
    /// server without folders leaves both empty and the section does not draw.
    @Published private(set) var folders: [OWFolder] = []
    @Published private(set) var folderChats: [String: [OWChatSummary]] = [:]
    @Published var expandedFolders: Set<String> = []
    /// Full-text search results (title + cached message bodies). Populated by `search`.
    @Published var searchResults: [OWChatSummary] = []
    /// The query behind `searchResults`, so a mutation can refresh them.
    /// What `searchResults` answers. Lets the list tell "no match" from "not yet".
    @Published private(set) var query = ""
    /// True when the current list is being served from the offline cache.
    @Published private(set) var offline = false
    /// Whether another page is worth asking for. The server pages this list 60 at
    /// a time with the size hardcoded, so a busy account simply lost everything
    /// past the sixtieth conversation — the list stopped and nothing said why.
    @Published private(set) var canLoadMore = false
    @Published private(set) var loadingMore = false
    /// True once a load has actually answered. "Empty" is only a fact after that;
    /// before it, an empty list means the question was never answered.
    @Published private(set) var loaded = false

    private var page = 1
    /// Bumped by every `load()`. A page still in flight when the user pulls to
    /// refresh would otherwise land on the freshly emptied list and append itself
    /// back into it.
    private var generation = 0

    private let client: OpenWebUIClient
    let cache: ServerChatCache
    /// The clock `appeared()` reads; a test moves it.
    var now: () -> Date = Date.init

    private var freshness = Freshness()

    /// The list's `.task`, which SwiftUI restarts on every return to the list —
    /// from a chat, from another tab. Inside `Freshness.maxAge` of the last
    /// answer it asks nothing; `load()` (pull to refresh, a save) always asks.
    func appeared() async {
        guard !freshness.isFresh(at: now()) else { return }
        await load()
    }

    init(client: OpenWebUIClient, cache: ServerChatCache) {
        self.client = client
        self.cache = cache
    }

    /// Hide archived; pinned first, then most-recent.
    private func sorted(_ list: [OWChatSummary]) -> [OWChatSummary] {
        list.filter { !$0.archived }.sorted { lhs, rhs in
            if lhs.pinned != rhs.pinned { return lhs.pinned && !rhs.pinned }
            return (lhs.updatedAt ?? 0) > (rhs.updatedAt ?? 0)
        }
    }

    func load() async {
        loading = true
        generation += 1
        let mine = generation
        page = 1
        defer { if mine == generation { loading = false } }
        do {
            // The main list excludes pinned chats, so fetch those separately and
            // merge. Pinned fetch is best-effort: a failure must not wipe the list.
            let regular = try await client.chats(page: page)
            let pinned: [OWChatSummary] = (try? await client.pinnedChats())?
                .map { var c = $0; c.pinned = true; return c } ?? []
            guard mine == generation else { return }
            let pinnedIDs = Set(pinned.map(\.id))
            let merged = pinned + regular.filter { !pinnedIDs.contains($0.id) }
            cache.cacheSummaries(merged)   // keep the offline list fresh
            chats = sorted(merged)
            // Judge the page by the paged list alone: `merged` carries the pinned
            // chats, which do not page, and would make a short page look full.
            canLoadMore = regular.count >= Self.pageSize
            offline = false
            error = nil
            loaded = true
            freshness.answered(at: now())
            await refreshSearch()
            await loadFolders()
        } catch is CancellationError {
        } catch {
            // Server unreachable: fall back to the chats we've cached so past
            // conversations stay readable offline.
            let cached = cache.cachedSummaries()
            if !cached.isEmpty { chats = sorted(cached); offline = true }
            self.error = OWFailure.msg(error)
        }
    }

    // MARK: Folders

    /// Best-effort, like the pinned list: folders failing must not blank the chats.
    func loadFolders() async {
        guard let list = try? await client.folders() else { return }
        folders = list
        let live = Set(list.map(\.id))
        folderChats = folderChats.filter { live.contains($0.key) }
        expandedFolders = expandedFolders.filter { live.contains($0) }
        for id in expandedFolders { await loadFolderChats(id) }
    }

    func loadFolderChats(_ id: String) async {
        guard let rows = try? await client.chats(inFolder: id) else { return }
        folderChats[id] = rows.filter { !$0.archived }
            .sorted { ($0.updatedAt ?? 0) > ($1.updatedAt ?? 0) }
    }

    func toggleFolder(_ id: String) async {
        if expandedFolders.contains(id) { expandedFolders.remove(id); return }
        expandedFolders.insert(id)
        await loadFolderChats(id)
    }

    @discardableResult
    func createFolder(name: String) async -> OWFolder? {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { return nil }
        do {
            let made = try await client.createFolder(name: n)
            await loadFolders()
            return made
        } catch { report(error); return nil }
    }

    /// The instruction lives only on the by-id route, so the editor asks for it
    /// when it opens rather than the list carrying it for every folder.
    func folderDetail(_ id: String) async -> OWFolder? {
        do { return try await client.folder(id) } catch { report(error); return nil }
    }

    func updateFolder(_ id: String, name: String, systemPrompt: String) async {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { return }
        do { _ = try await client.updateFolder(id, name: n, systemPrompt: systemPrompt); await loadFolders() }
        catch { report(error) }
    }

    /// Deleting a folder never deletes its conversations: they go back to the top
    /// level. (The server's default would delete them with it.)
    func deleteFolder(_ id: String) async {
        do {
            // Asked of the server, not read from `folderChats`: that one leaves out
            // archived chats, and one left behind would go with the folder.
            for chat in try await client.chats(inFolder: id) {
                try await client.moveChat(chat.id, toFolder: nil)
            }
            try await client.deleteFolder(id)
            folderChats[id] = nil
            expandedFolders.remove(id)
            await load()
        } catch { report(error) }
    }

    /// Files a chat in a folder, or takes it out (`nil`).
    func move(_ chat: OWChatSummary, to folderID: String?) async {
        do {
            try await client.moveChat(chat.id, toFolder: folderID)
            forget(chat.id)
            if let old = chat.folderID { folderChats[old]?.removeAll { $0.id == chat.id } }
            if let folderID { await loadFolderChats(folderID) }
            await load()
        } catch { report(error) }
    }

    /// The server's page size for `GET /api/v1/chats/`, hardcoded there — there is
    /// no parameter to ask for more (backend routers/chats.py:262).
    private static let pageSize = 60

    /// Appends the next page. Reachable only from the list's own end-of-list row,
    /// and safe to call again from it: the guards make a repeat a no-op.
    ///
    /// A failure here must never take the offline path `load()` takes. That path
    /// *replaces* the list with the cache, so one failed fifth page would erase the
    /// four already on screen; here the list stays and only the error is reported.
    func loadMore() async {
        guard canLoadMore, !loading, !loadingMore else { return }
        loadingMore = true
        let mine = generation
        defer { if mine == generation { loadingMore = false } }
        let next = page + 1
        do {
            let fresh = try await client.chats(page: next)
            guard mine == generation else { return }
            page = next
            if fresh.count < Self.pageSize { canLoadMore = false }
            // Offsets drift: a chat that receives a message while you scroll moves
            // to page 1 and pushes everything down a slot, so the next page repeats
            // a row. De-duplicate by id rather than trusting the window.
            let known = Set(chats.map(\.id))
            let added = fresh.filter { !known.contains($0.id) }
            guard !added.isEmpty else { return }
            cache.cacheSummaries(added)
            chats = sorted(chats + added)
            await refreshSearch()
        } catch is CancellationError {
        } catch {
            self.error = OWFailure.msg(error)
        }
    }

    /// Full-text search: title match across the whole list, plus body matches over
    /// cached (previously-opened) conversations. Entirely on-device.
    /// The box was emptied. `query` must go with the results: the list's
    /// "no results" overlay trusts `query` to mean "these results answer this
    /// text", and a stale one made it flash over a search that did have matches.
    func clearSearch() {
        query = ""
        searchResults = []
    }

    func search(_ text: String) async {
        let q = text.trimmingCharacters(in: .whitespacesAndNewlines)
        query = q
        guard !q.isEmpty else { searchResults = []; return }
        var results = cache.search(q)
        // Include list chats whose TITLE matches but that we haven't opened/cached.
        let have = Set(results.map(\.id))
        let titleOnly = chats.filter { !have.contains($0.id) && $0.title.localizedCaseInsensitiveContains(q) }
        results += titleOnly
        searchResults = sorted(results)
    }

    func delete(_ chat: OWChatSummary) async {
        do {
            try await client.deleteChat(chat.id)
            cache.deleteCached(id: chat.id)
            forget(chat.id)
        } catch { report(error) }
    }

    /// Drops a chat from every list the screen can be showing.
    ///
    /// `chats` and `searchResults` are separate arrays and the list renders
    /// whichever is active, so removing from `chats` alone left the row on screen:
    /// deleting or archiving a chat *while a search was open* looked like it did
    /// nothing until the search was cleared.
    private func forget(_ id: String) {
        chats.removeAll { $0.id == id }
        searchResults.removeAll { $0.id == id }
    }

    /// Re-runs the active search after the underlying list changed.
    private func refreshSearch() async {
        guard !query.isEmpty else { return }
        await search(query)
    }

    func pin(_ chat: OWChatSummary) async {
        do { try await client.pinChat(chat.id); await load() } catch { report(error) }
    }

    func archive(_ chat: OWChatSummary) async {
        do { try await client.archiveChat(chat.id); forget(chat.id) }
        catch { report(error) }
    }

    func clone(_ chat: OWChatSummary) async {
        do { _ = try await client.cloneChat(chat.id); await load() } catch { report(error) }
    }

    /// Renaming patches the row in place instead of reloading. `load()` resets to
    /// the first page, so reloading after a rename threw away every page the user
    /// had scrolled to fetch.
    func rename(_ chat: OWChatSummary, to title: String) async {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        do {
            try await client.renameChat(chat.id, to: t)
            patchTitle(chat.id, t)
        } catch { report(error) }
    }

    /// Updates a row in every list the screen can be showing, the way `forget(_:)`
    /// already does for removals.
    private func patchTitle(_ id: String, _ title: String) {
        if let i = chats.firstIndex(where: { $0.id == id }) { chats[i].title = title }
        if let i = searchResults.firstIndex(where: { $0.id == id }) { searchResults[i].title = title }
    }

    /// Returns the public share URL for the iOS share sheet.
    func shareLink(_ chat: OWChatSummary) async -> URL? {
        do {
            let url = try await client.shareChat(chat.id)
            setShared(chat.id, true)
            return url
        } catch { report(error); return nil }
    }

    /// Revokes the public share link (best-effort — a not-shared chat is a no-op).
    func unshare(_ chat: OWChatSummary) async {
        do { try await client.unshareChat(chat.id); setShared(chat.id, false) } catch { report(error) }
    }

    /// Chats this app shared, per server and account. The server's chat list
    /// says nothing about sharing, and "Parar de compartilhar" sat on every
    /// chat, shared or not (UX review, 2026-12-08); it shows on these only.
    @Published private(set) var sharedIDs: Set<String> = []
    // Per server: chat ids are UUIDs, so two accounts never share one.
    private var sharedKey: String { "chats.shared.\(client.config.baseURL.absoluteString)" }

    /// Read while the list draws, so it must never publish: the set is read
    /// from UserDefaults once, into a plain cache, and only `setShared` writes
    /// the published copy. Reloading into `sharedIDs` whenever it was empty —
    /// always, on an account that shares nothing — redrew the list from inside
    /// its own body, forever (main thread at 100 %, 2026-12-08).
    func isShared(_ chat: OWChatSummary) -> Bool {
        if sharedCache == nil { sharedCache = Set(UserDefaults.standard.stringArray(forKey: sharedKey) ?? []) }
        return (sharedCache ?? []).contains(chat.id)
    }
    private var sharedCache: Set<String>?

    private func setShared(_ id: String, _ on: Bool) {
        var ids = Set(UserDefaults.standard.stringArray(forKey: sharedKey) ?? [])
        if on { ids.insert(id) } else { ids.remove(id) }
        UserDefaults.standard.set(ids.sorted(), forKey: sharedKey)
        sharedCache = ids
        sharedIDs = ids
    }

    /// Exports the chat JSON to a temp file and returns its URL (for "download").
    func export(_ chat: OWChatSummary) async -> URL? {
        do {
            let data = try await client.exportChat(chat.id)
            let safe = chat.title.replacingOccurrences(of: "/", with: "-").prefix(40)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(safe).json")
            try data.write(to: url)
            return url
        } catch { report(error); return nil }
    }

    private func report(_ error: Error) {
        self.error = OWFailure.msg(error)
    }
}

// MARK: - Offline cache (read-only)
//
// Kept in this file (rather than its own) so it joins the existing target
// membership without a project regeneration.

/// On-device mirror of a server chat, so past conversations stay readable with no
/// connectivity. Refreshed whenever the server is reachable; history is stored the
/// first time a chat is opened. Messages are kept as an encoded `[OWMessage]` blob
/// (they're already `Codable`) so the schema stays a single table.
@Model
final class CachedServerChat {
    // Not `.unique`: identity is (owner, id). One account reaching one server by
    // two addresses is two owners, and a unique `id` made the second owner's
    // insert *upsert* the first owner's row — history and all.
    var id: String
    var title: String
    var createdAt: Double
    var updatedAt: Double
    var pinned: Bool
    var archived: Bool
    private var modelsData: Data
    private var messagesData: Data
    /// The account and server this row belongs to (`OpenWebUIClient.cacheOwner`).
    /// Optional only because rows written before the column existed have none;
    /// `ServerChatCache.adopt(owner:)` stamps those with the first owner it meets.
    var owner: String?

    var models: [String] {
        get { (try? JSONDecoder().decode([String].self, from: modelsData)) ?? [] }
        set { modelsData = (try? JSONEncoder().encode(newValue)) ?? Data() }
    }
    var messages: [OWMessage] {
        get { (try? JSONDecoder().decode([OWMessage].self, from: messagesData)) ?? [] }
        set { messagesData = (try? JSONEncoder().encode(newValue)) ?? Data() }
    }
    var hasHistory: Bool { !messagesData.isEmpty && !messages.isEmpty }

    init(id: String, title: String, createdAt: Double, updatedAt: Double,
         pinned: Bool, archived: Bool, models: [String], messages: [OWMessage], owner: String?) {
        self.id = id; self.title = title; self.createdAt = createdAt; self.updatedAt = updatedAt
        self.pinned = pinned; self.archived = archived; self.owner = owner
        self.modelsData = (try? JSONEncoder().encode(models)) ?? Data()
        self.messagesData = (try? JSONEncoder().encode(messages)) ?? Data()
    }
}

/// Thin CRUD wrapper around the on-device SwiftData cache. A manual store (not
/// `@Query`) so it slots into the existing `ChatStore` load/merge logic.
@MainActor
final class ServerChatCache {
    private let container: ModelContainer
    fileprivate var ctx: ModelContext { container.mainContext }

    /// What every read and write is scoped to.
    ///
    /// Without a scope the store was one table for everyone: signing in as
    /// another account and typing a letter listed the previous account's titles
    /// and message excerpts, and a conversation held back for a failed save was
    /// pushed on the next launch to whichever server the app was pointed at.
    enum Scope: Equatable {
        /// Between sessions: nothing is readable, nothing is written.
        case none
        /// An install from before the column existed, launched offline with no
        /// owner recorded anywhere: the rows with no owner are its own, and
        /// stay readable until a launch that can name the account claims them.
        case legacy
        case owner(String)
    }
    private(set) var scope: Scope = .none

    /// - Parameter claimingLegacy: whether rows with no owner may be stamped as
    ///   this account's. True only from the launch that still holds the token
    ///   persisted before the upgrade — that token is the account that wrote
    ///   them. A sign-in is a new identity and claims nothing: the leftover
    ///   rows are deleted, because a cache is a mirror the server refills and a
    ///   draft delivered to the wrong account is worse than a draft lost.
    func adopt(owner key: String, claimingLegacy: Bool) {
        scope = .owner(key)
        let d = FetchDescriptor<CachedServerChat>(predicate: #Predicate { $0.owner == nil })
        let legacy = (try? ctx.fetch(d)) ?? []
        guard !legacy.isEmpty else { return }
        for e in legacy {
            if claimingLegacy { e.owner = key } else { ctx.delete(e) }
        }
        try? ctx.save()
    }

    func enterLegacyScope() { scope = .legacy }
    func forgetOwner() { scope = .none }

    /// The owner a new row is written with, or nil when nothing may be written.
    private var writeOwner: String?? {
        switch scope {
        case .none: return nil
        case .legacy: return .some(nil)
        case .owner(let key): return .some(key)
        }
    }

    init() {
        // Fall back to an in-memory store if the on-disk one can't open, so a
        // storage failure degrades to "chats don't cache" rather than a crash.
        if let c = try? ModelContainer(for: CachedServerChat.self) {
            container = c
        } else {
            let cfg = ModelConfiguration(isStoredInMemoryOnly: true)
            container = try! ModelContainer(for: CachedServerChat.self, configurations: cfg)
        }
    }

    private func cached(id: String) -> CachedServerChat? {
        let d: FetchDescriptor<CachedServerChat>
        switch scope {
        case .none: return nil
        case .legacy: d = FetchDescriptor(predicate: #Predicate { $0.id == id && $0.owner == nil })
        case .owner(let key): d = FetchDescriptor(predicate: #Predicate { $0.id == id && $0.owner == key })
        }
        return try? ctx.fetch(d).first ?? nil
    }

    /// This scope's rows, in the given order; nobody's when there is no scope.
    private func mine(sortBy: [SortDescriptor<CachedServerChat>]) -> [CachedServerChat] {
        let d: FetchDescriptor<CachedServerChat>
        switch scope {
        case .none: return []
        case .legacy: d = FetchDescriptor(predicate: #Predicate { $0.owner == nil }, sortBy: sortBy)
        case .owner(let key): d = FetchDescriptor(predicate: #Predicate { $0.owner == key }, sortBy: sortBy)
        }
        return (try? ctx.fetch(d)) ?? []
    }

    /// Refresh cached list metadata from a server fetch (keeps any cached history).
    func cacheSummaries(_ list: [OWChatSummary]) {
        guard let key = writeOwner else { return }
        for s in list {
            if let e = cached(id: s.id) {
                e.title = s.title
                if let u = s.updatedAt { e.updatedAt = u }
                if let c = s.createdAt { e.createdAt = c }
                e.pinned = s.pinned; e.archived = s.archived
            } else {
                ctx.insert(CachedServerChat(id: s.id, title: s.title,
                    createdAt: s.createdAt ?? 0, updatedAt: s.updatedAt ?? 0,
                    pinned: s.pinned, archived: s.archived, models: [], messages: [], owner: key))
            }
        }
        try? ctx.save()
    }

    /// Cached chats that actually have history (i.e. were opened) — the set that's
    /// genuinely readable offline, newest first.
    func cachedSummaries() -> [OWChatSummary] {
        return mine(sortBy: [SortDescriptor(\.updatedAt, order: .reverse)])
            .filter { $0.hasHistory && !PendingChat.isPending($0.id) }
            .map {
            OWChatSummary(id: $0.id, title: $0.title, updatedAt: $0.updatedAt,
                          createdAt: $0.createdAt, pinned: $0.pinned, archived: $0.archived)
        }
    }

    /// Store a chat's messages for offline reading.
    /// Returns whether anything was written: with no scope nothing is, and the
    /// caller must not claim otherwise.
    @discardableResult
    func cacheChat(_ chat: OWChat) -> Bool {
        guard let key = writeOwner, !chat.id.isEmpty, !chat.messages.isEmpty else { return false }
        if let e = cached(id: chat.id) {
            if !chat.title.isEmpty { e.title = chat.title }
            e.models = chat.models
            e.messages = chat.messages
        } else {
            let now = Date().timeIntervalSince1970
            ctx.insert(CachedServerChat(id: chat.id, title: chat.title,
                createdAt: now, updatedAt: now, pinned: false, archived: false,
                models: chat.models, messages: chat.messages, owner: key))
        }
        do { try ctx.save(); return true } catch { return false }
    }

    /// Reconstruct a cached chat for offline reading (nil if none cached).
    func cachedChat(id: String) -> OWChat? {
        guard let e = cached(id: id), e.hasHistory else { return nil }
        return OWChat(id: e.id, title: e.title, models: e.models, messages: e.messages)
    }

    func deleteCached(id: String) {
        guard let e = cached(id: id) else { return }
        ctx.delete(e); try? ctx.save()
    }

    /// Full-text search over cached conversations. Matches title or any message
    /// body; returns summaries carrying a matching `snippet`, newest first.
    func search(_ text: String) -> [OWChatSummary] {
        let q = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return [] }
        var out: [OWChatSummary] = []
        for c in mine(sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]) {
            guard !PendingChat.isPending(c.id) else { continue }
            guard c.hasHistory || c.title.lowercased().contains(q) else { continue }
            if let snip = Self.match(title: c.title, bodies: c.messages.map(\.content), query: q) {
                out.append(OWChatSummary(id: c.id, title: c.title, updatedAt: c.updatedAt,
                    createdAt: c.createdAt, pinned: c.pinned, archived: c.archived, snippet: snip))
            }
        }
        return out
    }

    /// A short excerpt around the first body match (or the title itself if only the
    /// title matched), or nil when nothing matches.
    private static func match(title: String, bodies: [String], query: String) -> String? {
        for body in bodies {
            let lower = body.lowercased()
            if let r = lower.range(of: query) {
                let start = body.index(r.lowerBound, offsetBy: -40, limitedBy: body.startIndex) ?? body.startIndex
                let end = body.index(r.upperBound, offsetBy: 60, limitedBy: body.endIndex) ?? body.endIndex
                let excerpt = body[start..<end].replacingOccurrences(of: "\n", with: " ")
                return (start > body.startIndex ? "…" : "") + excerpt + (end < body.endIndex ? "…" : "")
            }
        }
        return title.lowercased().contains(query) ? title : nil
    }
}


/// A conversation the app holds because the server did not take it.
///
/// The turn had already streamed and the user had already read it, but the save
/// that follows can fail on its own — a dropped connection, a server restart —
/// and the app used to answer that by putting the reason in a banner and keeping
/// the words nowhere. Leave the screen and the conversation was gone, having
/// visibly happened.
///
/// So a failed save is written to the same on-device store the offline cache
/// uses, and retried on the next launch. The id says which write to retry with,
/// because the two are not interchangeable: a chat the server has never seen must
/// be created, and one it already knows must go through the merge-safe sync that
/// protects everything the app did not write.
enum PendingChat {
    private static let newPrefix = "local:new:"
    private static let syncPrefix = "local:sync:"

    static func isPending(_ id: String) -> Bool {
        id.hasPrefix(newPrefix) || id.hasPrefix(syncPrefix)
    }

    /// The local id for a chat the server has never seen. Stable per view model,
    /// so retrying a save overwrites the draft instead of stacking copies.
    static func idForNew(_ localID: String) -> String { newPrefix + localID }
    /// The local id for a chat that exists on the server but is missing this turn.
    static func idForSync(_ serverID: String) -> String { syncPrefix + serverID }

    /// The server id to sync into, or nil when the chat has to be created.
    static func serverID(of localID: String) -> String? {
        localID.hasPrefix(syncPrefix) ? String(localID.dropFirst(syncPrefix.count)) : nil
    }
}

extension ServerChatCache {
    /// Keeps a conversation the server refused. Overwrites any earlier attempt for
    /// the same chat — this is a draft, not a log. False when it could not be
    /// kept, so the banner does not promise what did not happen.
    func keepPending(id: String, title: String, models: [String], messages: [OWMessage]) -> Bool {
        guard !messages.isEmpty else { return false }
        return cacheChat(OWChat(id: id, title: title, models: models, messages: messages))
    }

    /// Every conversation still waiting to reach the server, oldest first so they
    /// are retried in the order they happened.
    func pendingChats() -> [OWChat] {
        return mine(sortBy: [SortDescriptor(\.updatedAt, order: .forward)])
            .filter { PendingChat.isPending($0.id) && $0.hasHistory }
            .map { OWChat(id: $0.id, title: $0.title, models: $0.models, messages: $0.messages) }
    }
}
