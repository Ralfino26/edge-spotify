//
//  SpotifyPlaylistStore.swift
//  boringNotch
//
//  Edge Spotify: the user's playlists from the Spotify Web API, cached on disk
//  so the picker opens instantly. Playback itself goes through AppleScript.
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
        updateBaseState()
    }

    // MARK: - Public

    /// Called when the picker opens: show the cache right away, refresh if stale.
    func prepare() {
        updateBaseState()
        guard state == .loaded || state == .loading else { return }
        if Date().timeIntervalSince(lastRefresh) > refreshInterval || playlists.isEmpty {
            refresh()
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
            return true
        } catch SpotifyAuthError.notLoggedIn {
            clearCache()
            updateBaseState()
        } catch {
            playError = error.localizedDescription
        }
        return false
    }

    func clearPlayError() { playError = nil }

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

    private static var cacheURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("EdgeSpotify", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("playlists.json")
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
