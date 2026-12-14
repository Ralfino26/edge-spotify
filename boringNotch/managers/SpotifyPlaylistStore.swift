//
//  SpotifyPlaylistStore.swift
//  boringNotch
//
//  Edge Spotify: the user's playlists from the Spotify Web API, cached on disk
//  so the picker opens instantly, plus mixes the user pinned by link.
//
//  Personal-tier (Development Mode) Spotify apps don't get Spotify's own playlists
//  (Daily Mix, Discover Weekly, Release Radar…) from /me/playlists, so those are
//  pinned from a copied link. Their name and cover come from Spotify's public
//  oEmbed endpoint, which needs no login.
//

import AppKit
import Defaults
import Foundation

struct SpotifyPlaylist: Codable, Identifiable, Equatable {
    let id: String
    let name: String
    let uri: String
    let owner: String
    let imageURL: URL?
    let trackCount: Int?
}

@MainActor
final class SpotifyPlaylistStore: ObservableObject {
    static let shared = SpotifyPlaylistStore()

    enum State: Equatable {
        case needsClientID
        case needsLogin
        case needsReconnect
        case loggingIn
        case loading
        case loaded
        case failed(String)
    }

    @Published private(set) var playlists: [SpotifyPlaylist] = []
    /// Mixes pinned from a Spotify link.
    @Published private(set) var pinned: [SpotifyPlaylist] = []
    /// When each playlist (by URI) was last played, from Edge Spotify itself and from
    /// Spotify's recently played and current playback.
    @Published private(set) var lastPlayed: [String: Date] = [:]
    @Published private(set) var state: State = .needsLogin
    @Published private(set) var isRefreshing = false
    /// Short-lived message when starting a playlist fails.
    @Published private(set) var playError: String?

    private let auth = SpotifyAuth.shared
    private var lastRefresh: Date = .distantPast
    private let refreshInterval: TimeInterval = 5 * 60
    private var refreshTask: Task<Void, Never>?

    private init() {
        playlists = Self.loadCache()
        pinned = Self.loadPinned()
        lastPlayed = Self.loadLastPlayed()
        updateBaseState()
    }

    // MARK: - Public

    /// Called when the picker opens: show the cache right away, refresh if stale.
    func prepare() {
        updateBaseState()
        guard state == .loaded || state == .loading else { return }
        if Date().timeIntervalSince(lastRefresh) > refreshInterval || playlists.isEmpty {
            refresh()
        } else if state == .loaded {
            // Cheap, so on every open: what was just played in Spotify moves up.
            Task { await refreshRecentlyPlayed() }
        }
    }

    func setClientID(_ id: String) {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if trimmed != auth.clientID {
            auth.logout()
            clearCache()
        }
        Defaults[.spotifyClientID] = trimmed
        updateBaseState()
    }

    func connect() {
        state = .loggingIn
        Task {
            do {
                try await auth.login()
                state = .loading
                refresh()
            } catch SpotifyAuthError.cancelled {
                updateBaseState()
            } catch {
                state = .failed(error.localizedDescription)
            }
        }
    }

    func disconnect() {
        auth.logout()
        clearCache()
        updateBaseState()
    }

    /// Forget the client ID too, so a different Spotify app can be set up.
    func resetSetup() {
        disconnect()
        Defaults[.spotifyClientID] = ""
        updateBaseState()
    }

    func refresh() {
        guard refreshTask == nil else { return }
        isRefreshing = true
        if playlists.isEmpty { state = .loading }
        refreshTask = Task {
            defer {
                isRefreshing = false
                refreshTask = nil
            }
            do {
                Task { await refreshPinnedMetadata() }
                Task { await refreshRecentlyPlayed() }
                let fetched = try await fetchAllPlaylists()
                playlists = fetched
                lastRefresh = Date()
                state = .loaded
                Self.saveCache(fetched)
            } catch SpotifyAuthError.notLoggedIn {
                clearCache()
                updateBaseState()
            } catch SpotifyAuthError.missingClientID {
                updateBaseState()
            } catch {
                // Keep showing cached playlists if we have them.
                state = playlists.isEmpty ? .failed(error.localizedDescription) : .loaded
            }
        }
    }

    // MARK: - Playback

    /// Start a playlist on this Mac's Spotify app via the Web API, so Spotify stays in
    /// the background (AppleScript `play track` always brings Spotify to the front).
    func play(_ playlist: SpotifyPlaylist) async -> Bool {
        playError = nil
        do {
            let deviceID = try await localDeviceID()
            var components = URLComponents(string: "https://api.spotify.com/v1/me/player/play")!
            components.queryItems = [URLQueryItem(name: "device_id", value: deviceID)]
            // Playlists always start shuffled: turn shuffle on first, so Spotify picks a
            // random first song. position_ms 0 stops it resuming mid-song.
            var shuffle = URLComponents(string: "https://api.spotify.com/v1/me/player/shuffle")!
            shuffle.queryItems = [
                URLQueryItem(name: "state", value: "true"),
                URLQueryItem(name: "device_id", value: deviceID),
            ]
            let _: Empty = try await send(shuffle.url!, method: "PUT")
            // Shuffle on still starts at the first song; pick a random one to start with.
            var payload: [String: Any] = ["context_uri": playlist.uri, "position_ms": 0]
            if let count = playlist.trackCount, count > 1 {
                payload["offset"] = ["position": Int.random(in: 0..<count)]
            } else if isPinned(playlist) {
                // Spotify won't tell a Personal app how long a mix is; mixes have 30+ songs.
                payload["offset"] = ["position": Int.random(in: 0..<30)]
            }
            do {
                let body = try JSONSerialization.data(withJSONObject: payload)
                let _: Empty = try await send(components.url!, method: "PUT", body: body)
            } catch where payload["offset"] != nil {
                // e.g. the random song is unavailable: start without an offset.
                payload["offset"] = nil
                let body = try JSONSerialization.data(withJSONObject: payload)
                let _: Empty = try await send(components.url!, method: "PUT", body: body)
            }
            markPlayed(playlist.uri)
            return true
        } catch SpotifyAuthError.notLoggedIn where !isPinned(playlist) {
            clearCache()
            updateBaseState()
        } catch where isPinned(playlist) {
            // The Web API may refuse Spotify's own playlists for Personal apps: let the
            // Spotify app play the mix itself.
            if await playWithAppleScript(playlist.uri) {
                markPlayed(playlist.uri)
                return true
            }
            playError = error.localizedDescription
            return false
        } catch SpotifyAuthError.notLoggedIn {
            clearCache()
            updateBaseState()
        } catch {
            playError = error.localizedDescription
        }
        return false
    }

    func clearPlayError() { playError = nil }

    /// `play track` brings Spotify to the front, so give focus back to the app the
    /// user was in.
    private func playWithAppleScript(_ uri: String) async -> Bool {
        let previous = NSWorkspace.shared.frontmostApplication
        let script = """
        tell application "Spotify"
            set shuffling to true
            play track "\(uri)"
        end tell
        """
        do {
            try await AppleScriptHelper.executeVoid(script)
        } catch {
            return false
        }
        if let previous, previous.bundleIdentifier != Self.spotifyBundleID {
            try? await Task.sleep(for: .milliseconds(300))
            previous.activate()
        }
        return true
    }

    // MARK: - Recently played

    /// Pinned mixes and playlists in one list, most recently played first. Ones that
    /// were never played keep their place below: pinned mixes, then the library order.
    var sortedPlaylists: [SpotifyPlaylist] {
        let pinnedIDs = Set(pinned.map(\.id))
        let all = pinned + playlists.filter { !pinnedIDs.contains($0.id) }
        let played = all.filter { lastPlayed[$0.uri] != nil }
            .sorted { lastPlayed[$0.uri]! > lastPlayed[$1.uri]! }
        return played + all.filter { lastPlayed[$0.uri] == nil }
    }

    private func markPlayed(_ uri: String, at date: Date = Date()) {
        if let existing = lastPlayed[uri], existing >= date { return }
        lastPlayed[uri] = date
        Self.saveLastPlayed(lastPlayed)
    }

    private struct RecentlyPlayed: Decodable {
        struct Item: Decodable {
            struct Context: Decodable { let uri: String? }
            let played_at: String
            let context: Context?
        }
        let items: [Item]
    }

    private struct PlaybackState: Decodable {
        struct Context: Decodable { let uri: String? }
        let is_playing: Bool?
        let context: Context?
    }

    /// Picks up what was played in Spotify itself. Spotify's history only holds the
    /// last 50 songs, so dates already known are kept. Failures are ignored: the
    /// list then just keeps the order it had.
    private func refreshRecentlyPlayed() async {
        var updates: [String: Date] = [:]
        if let recent: RecentlyPlayed = try? await get(
            URL(string: "https://api.spotify.com/v1/me/player/recently-played?limit=50")!
        ) {
            for item in recent.items {
                guard let uri = item.context?.uri, let date = Self.parseDate(item.played_at) else { continue }
                if updates[uri].map({ date > $0 }) ?? true { updates[uri] = date }
            }
        }
        // What's playing now isn't in the history until the song has played a while.
        if let now: PlaybackState = try? await get(URL(string: "https://api.spotify.com/v1/me/player")!),
           now.is_playing == true, let uri = now.context?.uri {
            updates[uri] = Date()
        }
        var changed = false
        for (uri, date) in updates where lastPlayed[uri].map({ date > $0 }) ?? true {
            lastPlayed[uri] = date
            changed = true
        }
        if changed { Self.saveLastPlayed(lastPlayed) }
    }

    private static func parseDate(_ string: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: string) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: string)
    }

    // MARK: - Pinned mixes

    enum PinResult: Equatable {
        case pinned(String)
        case alreadyPinned(String)
        case noLink
    }

    func isPinned(_ playlist: SpotifyPlaylist) -> Bool {
        pinned.contains { $0.id == playlist.id }
    }

    /// Pin the playlist whose Spotify link (or URI) is on the clipboard.
    func pinFromClipboard() async -> PinResult {
        let text = NSPasteboard.general.string(forType: .string) ?? ""
        guard let id = Self.playlistID(from: text) else { return .noLink }
        if let existing = pinned.first(where: { $0.id == id }) {
            return .alreadyPinned(existing.name)
        }
        let meta = await Self.fetchOEmbed(id: id)
        // Pin it even if the preview fails; the name is filled in on a later refresh.
        let mix = SpotifyPlaylist(
            id: id,
            name: meta?.title ?? "Spotify mix",
            uri: "spotify:playlist:\(id)",
            owner: "Spotify",
            imageURL: meta?.thumbnail_url.flatMap(URL.init(string:)),
            trackCount: nil
        )
        guard !pinned.contains(where: { $0.id == id }) else { return .alreadyPinned(mix.name) }
        pinned.append(mix)
        Self.savePinned(pinned)
        return .pinned(mix.name)
    }

    func unpin(_ playlist: SpotifyPlaylist) {
        pinned.removeAll { $0.id == playlist.id }
        Self.savePinned(pinned)
    }

    /// Matches open.spotify.com/playlist/<id> (also /intl-xx/ links) and spotify:playlist:<id>.
    static func playlistID(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let regex = try? NSRegularExpression(pattern: "playlist[/:]([A-Za-z0-9]{22})"),
              let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
              let range = Range(match.range(at: 1), in: trimmed)
        else { return nil }
        return String(trimmed[range])
    }

    private struct OEmbed: Decodable {
        let title: String?
        let thumbnail_url: String?
    }

    private static func fetchOEmbed(id: String) async -> OEmbed? {
        var components = URLComponents(string: "https://open.spotify.com/oembed")!
        components.queryItems = [URLQueryItem(name: "url", value: "https://open.spotify.com/playlist/\(id)")]
        guard let url = components.url,
              let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200
        else { return nil }
        return try? JSONDecoder().decode(OEmbed.self, from: data)
    }

    /// Covers of mixes change over time; pick up the current name and cover.
    private func refreshPinnedMetadata() async {
        var changed = false
        for mix in pinned {
            guard let meta = await Self.fetchOEmbed(id: mix.id),
                  let index = pinned.firstIndex(where: { $0.id == mix.id })
            else { continue }
            let updated = SpotifyPlaylist(
                id: mix.id,
                name: meta.title ?? mix.name,
                uri: mix.uri,
                owner: mix.owner,
                imageURL: meta.thumbnail_url.flatMap(URL.init(string:)) ?? mix.imageURL,
                trackCount: nil
            )
            if updated != pinned[index] {
                pinned[index] = updated
                changed = true
            }
        }
        if changed { Self.savePinned(pinned) }
    }

    private struct Devices: Decodable {
        struct Device: Decodable {
            let id: String?
            let name: String
            let type: String
            let is_active: Bool
            let is_restricted: Bool?
        }
        let devices: [Device]
    }

    private static let spotifyBundleID = "com.spotify.client"

    /// The Spotify Connect device id of the desktop app on this Mac. Launches Spotify
    /// hidden (never in front) when it isn't running, then waits for it to register.
    private func localDeviceID() async throws -> String {
        if NSRunningApplication.runningApplications(withBundleIdentifier: Self.spotifyBundleID).isEmpty {
            try await launchSpotifyHidden()
        }
        let hostName = Host.current().localizedName ?? ""
        for attempt in 0..<20 {
            let result: Devices = try await send(URL(string: "https://api.spotify.com/v1/me/player/devices")!)
            let computers = result.devices.filter {
                $0.type.caseInsensitiveCompare("Computer") == .orderedSame && $0.id != nil && $0.is_restricted != true
            }
            let match = computers.first { !hostName.isEmpty && $0.name == hostName }
                ?? computers.first { $0.is_active }
                ?? computers.first
            if let id = match?.id { return id }
            if attempt < 19 { try await Task.sleep(for: .milliseconds(500)) }
        }
        throw NSError(
            domain: "SpotifyWebAPI", code: 404,
            userInfo: [NSLocalizedDescriptionKey: "Spotify on this Mac isn't reachable yet. Try again in a moment."]
        )
    }

    private func launchSpotifyHidden() async throws {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.spotifyBundleID) else {
            throw NSError(domain: "SpotifyWebAPI", code: 0,
                          userInfo: [NSLocalizedDescriptionKey: "Spotify isn't installed."])
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.hides = true
        config.addsToRecentItems = false
        _ = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
    }

    // MARK: - Web API

    private struct Page: Decodable {
        let items: [Item?]
        let next: String?
    }

    private struct Item: Decodable {
        struct Image: Decodable { let url: String; let width: Int? }
        struct Owner: Decodable { let display_name: String?; let id: String? }
        struct Count: Decodable { let total: Int? }
        let id: String
        let name: String
        let uri: String
        let images: [Image]?
        let owner: Owner?
        // Spotify renamed `tracks` to `items` for Development Mode apps in 2026; accept both.
        let tracks: Count?
        let items: Count?
    }

    private func fetchAllPlaylists() async throws -> [SpotifyPlaylist] {
        var result: [SpotifyPlaylist] = []
        var nextURL: URL? = URL(string: "https://api.spotify.com/v1/me/playlists?limit=50")
        var pages = 0

        while let url = nextURL, pages < 40 {
            pages += 1
            let page: Page = try await get(url)
            for case let item? in page.items {
                // Smallest image that is still sharp at ~40pt on a Retina screen.
                let images = (item.images ?? []).sorted { ($0.width ?? 0) < ($1.width ?? 0) }
                let image = images.first(where: { ($0.width ?? 0) >= 100 }) ?? images.last
                result.append(SpotifyPlaylist(
                    id: item.id,
                    name: item.name,
                    uri: item.uri,
                    owner: item.owner?.display_name ?? item.owner?.id ?? "",
                    imageURL: image.flatMap { URL(string: $0.url) },
                    trackCount: item.tracks?.total ?? item.items?.total
                ))
            }
            nextURL = page.next.flatMap(URL.init(string:))
        }
        return result
    }

    private struct Empty: Decodable {}

    private func get<T: Decodable>(_ url: URL) async throws -> T {
        try await send(url)
    }

    private func send<T: Decodable>(
        _ url: URL, method: String = "GET", body: Data? = nil, retried: Bool = false
    ) async throws -> T {
        let token = try await auth.validAccessToken(forceRefresh: retried)
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0

        if status == 401 && !retried {
            return try await send(url, method: method, body: body, retried: true)
        }
        if status == 429, !retried,
           let wait = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init),
           wait <= 10 {
            try await Task.sleep(for: .seconds(wait))
            return try await send(url, method: method, body: body, retried: true)
        }
        guard (200..<300).contains(status) else {
            let message = (try? JSONDecoder().decode(APIError.self, from: data))?.error.message
            throw NSError(
                domain: "SpotifyWebAPI", code: status,
                userInfo: [NSLocalizedDescriptionKey: "Spotify: \(message ?? "HTTP \(status)")"]
            )
        }
        if T.self == Empty.self || data.isEmpty {
            if let empty = Empty() as? T { return empty }
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private struct APIError: Decodable {
        struct Body: Decodable { let message: String? }
        let error: Body
    }

    // MARK: - State & cache

    private func updateBaseState() {
        if auth.clientID.isEmpty {
            state = .needsClientID
        } else if !auth.isLoggedIn {
            state = .needsLogin
        } else if !auth.hasRequiredScopes {
            state = .needsReconnect
        } else if case .failed = state {
            // keep error visible until a retry
        } else if state != .loading {
            state = .loaded
        }
    }

    private func clearCache() {
        playlists = []
        lastRefresh = .distantPast
        try? FileManager.default.removeItem(at: Self.cacheURL)
    }

    private static var supportDirectory: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("EdgeSpotify", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static var cacheURL: URL { supportDirectory.appendingPathComponent("playlists.json") }

    /// Kept apart from the playlist cache, so disconnecting doesn't drop pinned mixes.
    private static var pinnedURL: URL { supportDirectory.appendingPathComponent("pinned.json") }

    private static var lastPlayedURL: URL { supportDirectory.appendingPathComponent("recent.json") }

    private static func loadLastPlayed() -> [String: Date] {
        guard let data = try? Data(contentsOf: lastPlayedURL) else { return [:] }
        return (try? JSONDecoder().decode([String: Date].self, from: data)) ?? [:]
    }

    private static func saveLastPlayed(_ lastPlayed: [String: Date]) {
        guard let data = try? JSONEncoder().encode(lastPlayed) else { return }
        try? data.write(to: lastPlayedURL, options: .atomic)
    }

    private static func loadPinned() -> [SpotifyPlaylist] {
        guard let data = try? Data(contentsOf: pinnedURL) else { return [] }
        return (try? JSONDecoder().decode([SpotifyPlaylist].self, from: data)) ?? []
    }

    private static func savePinned(_ pinned: [SpotifyPlaylist]) {
        guard let data = try? JSONEncoder().encode(pinned) else { return }
        try? data.write(to: pinnedURL, options: .atomic)
    }

    private static func loadCache() -> [SpotifyPlaylist] {
        guard let data = try? Data(contentsOf: cacheURL) else { return [] }
        return (try? JSONDecoder().decode([SpotifyPlaylist].self, from: data)) ?? []
    }

    private static func saveCache(_ playlists: [SpotifyPlaylist]) {
        guard let data = try? JSONEncoder().encode(playlists) else { return }
        try? data.write(to: cacheURL, options: .atomic)
    }
}
