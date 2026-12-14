//
//  SpotifyAuth.swift
//  boringNotch
//
//  Edge Spotify: Spotify Web API login (Authorization Code + PKCE).
//  The browser redirects to a one-shot loopback listener on 127.0.0.1.
//  The refresh token lives in the Keychain; the access token only in memory.
//

import AppKit
import CryptoKit
import Defaults
import Foundation
import Network
import Security

enum SpotifyAuthError: LocalizedError {
    case missingClientID
    case notLoggedIn
    case cancelled
    case listenerFailed(String)
    case authorizationDenied(String)
    case stateMismatch
    case tokenRequestFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingClientID: return "No Spotify client ID set."
        case .notLoggedIn: return "Not connected to Spotify."
        case .cancelled: return "Login cancelled."
        case .listenerFailed(let reason): return "Could not start login listener: \(reason)"
        case .authorizationDenied(let reason): return "Spotify denied access: \(reason)"
        case .stateMismatch: return "Login response did not match the request."
        case .tokenRequestFailed(let reason): return "Token request failed: \(reason)"
        }
    }
}

@MainActor
final class SpotifyAuth {
    static let shared = SpotifyAuth()

    static let redirectPort: UInt16 = 43821
    static let redirectURI = "http://127.0.0.1:43821/callback"
    /// Playlists to list them, playback scopes to start one without bringing Spotify forward,
    /// recently played to put the most recent ones on top.
    static let requiredScopes = [
        "playlist-read-private",
        "playlist-read-collaborative",
        "user-read-playback-state",
        "user-modify-playback-state",
        "user-read-recently-played",
    ]
    private var scopes: String { Self.requiredScopes.joined(separator: " ") }
    private let grantedScopesKey = "spotifyGrantedScopes"

    private var accessToken: String?
    private var accessTokenExpiry: Date = .distantPast
    private var pendingLogin: LoopbackListener?

    private init() {}

    var clientID: String {
        Defaults[.spotifyClientID].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var isLoggedIn: Bool { SpotifyKeychain.readRefreshToken() != nil }

    /// False when the saved login predates a newly required scope: the user has to reconnect.
    var hasRequiredScopes: Bool {
        let granted = Set((UserDefaults.standard.string(forKey: grantedScopesKey) ?? "").split(separator: " ").map(String.init))
        return Set(Self.requiredScopes).isSubset(of: granted)
    }

    // MARK: - Login

    func login() async throws {
        guard !clientID.isEmpty else { throw SpotifyAuthError.missingClientID }

        pendingLogin?.cancel()

        let verifier = Self.randomURLSafeString(byteCount: 64)
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let state = Self.randomURLSafeString(byteCount: 16)

        var components = URLComponents(string: "https://accounts.spotify.com/authorize")!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: Self.redirectURI),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "scope", value: scopes),
        ]

        let listener = LoopbackListener(port: Self.redirectPort)
        pendingLogin = listener
        defer { if pendingLogin === listener { pendingLogin = nil } }

        try listener.start()
        NSWorkspace.shared.open(components.url!)

        let query = try await listener.waitForCallback()

        if let error = query["error"] {
            throw SpotifyAuthError.authorizationDenied(error)
        }
        guard query["state"] == state else { throw SpotifyAuthError.stateMismatch }
        guard let code = query["code"] else { throw SpotifyAuthError.authorizationDenied("no code returned") }

        try await requestToken(params: [
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": Self.redirectURI,
            "client_id": clientID,
            "code_verifier": verifier,
        ])
    }

    func logout() {
        pendingLogin?.cancel()
        pendingLogin = nil
        accessToken = nil
        accessTokenExpiry = .distantPast
        SpotifyKeychain.deleteRefreshToken()
        UserDefaults.standard.removeObject(forKey: grantedScopesKey)
    }

    // MARK: - Tokens

    /// A valid access token, refreshed when it is about to expire.
    func validAccessToken(forceRefresh: Bool = false) async throws -> String {
        if !forceRefresh, let token = accessToken, accessTokenExpiry.timeIntervalSinceNow > 60 {
            return token
        }
        guard !clientID.isEmpty else { throw SpotifyAuthError.missingClientID }
        guard let refreshToken = SpotifyKeychain.readRefreshToken() else {
            throw SpotifyAuthError.notLoggedIn
        }
        try await requestToken(params: [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": clientID,
        ])
        guard let token = accessToken else { throw SpotifyAuthError.notLoggedIn }
        return token
    }

    private struct TokenResponse: Decodable {
        let access_token: String
        let expires_in: Double
        let refresh_token: String?
        let scope: String?
    }

    private func requestToken(params: [String: String]) async throws {
        var request = URLRequest(url: URL(string: "https://accounts.spotify.com/api/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.formEncode(params).data(using: .utf8)

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let body = String(data: data, encoding: .utf8) ?? ""
            // A rejected refresh token means the user has to log in again.
            if params["grant_type"] == "refresh_token", status == 400 || status == 401 {
                logout()
                throw SpotifyAuthError.notLoggedIn
            }
            throw SpotifyAuthError.tokenRequestFailed("HTTP \(status) \(body)")
        }

        let token = try JSONDecoder().decode(TokenResponse.self, from: data)
        accessToken = token.access_token
        accessTokenExpiry = Date().addingTimeInterval(token.expires_in)
        if let refresh = token.refresh_token {
            SpotifyKeychain.saveRefreshToken(refresh)
        }
        if let scope = token.scope {
            UserDefaults.standard.set(scope, forKey: grantedScopesKey)
        }
    }

    // MARK: - Helpers

    private static func formEncode(_ params: [String: String]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return params.map { key, value in
            "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value)"
        }.joined(separator: "&")
    }

    private static func randomURLSafeString(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return base64URL(Data(bytes))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

// MARK: - Keychain

enum SpotifyKeychain {
    private static let service = "com.byralf.edgespotify.spotify"
    private static let account = "refresh_token"

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    static func readRefreshToken() -> String? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func saveRefreshToken(_ token: String) {
        let data = Data(token.utf8)
        let update: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(baseQuery as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = baseQuery
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            SecItemAdd(add as CFDictionary, nil)
        }
    }

    static func deleteRefreshToken() {
        SecItemDelete(baseQuery as CFDictionary)
    }
}

// MARK: - Loopback listener

/// Accepts one HTTP request on 127.0.0.1 and returns its query parameters.
@MainActor
private final class LoopbackListener {
    private let port: UInt16
    private var listener: NWListener?
    private var continuation: CheckedContinuation<[String: String], Error>?
    private var result: Result<[String: String], Error>?

    init(port: UInt16) {
        self.port = port
    }

    func start() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        parameters.allowLocalEndpointReuse = true
        do {
            listener = try NWListener(using: parameters)
        } catch {
            throw SpotifyAuthError.listenerFailed(error.localizedDescription)
        }
        listener?.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in self?.handle(connection) }
        }
        listener?.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state {
                Task { @MainActor in
                    self?.finish(.failure(SpotifyAuthError.listenerFailed(error.localizedDescription)))
                }
            }
        }
        listener?.start(queue: .main)
    }

    func waitForCallback() async throws -> [String: String] {
        if let result { return try result.get() }
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
        }
    }

    func cancel() {
        finish(.failure(SpotifyAuthError.cancelled))
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: .main)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, _, _ in
            let request = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            // "GET /callback?code=...&state=... HTTP/1.1"
            let target = request.split(separator: " ").dropFirst().first.map(String.init) ?? ""
            guard target.hasPrefix("/callback") else {
                Self.respond(connection, status: "404 Not Found", body: "Not found")
                return
            }
            var query: [String: String] = [:]
            for item in URLComponents(string: target)?.queryItems ?? [] {
                query[item.name] = item.value ?? ""
            }
            let ok = query["code"] != nil
            Self.respond(
                connection,
                status: "200 OK",
                body: ok
                    ? "<h2>Edge Spotify is connected.</h2><p>You can close this tab.</p>"
                    : "<h2>Edge Spotify could not connect.</h2><p>\(query["error"] ?? "Unknown error")</p>"
            )
            Task { @MainActor in self?.finish(.success(query)) }
        }
    }

    private nonisolated static func respond(_ connection: NWConnection, status: String, body: String) {
        let html = "<!DOCTYPE html><html><body style=\"font-family:-apple-system;padding:40px\">\(body)</body></html>"
        let response = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n\(html)"
        connection.send(content: response.data(using: .utf8), completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func finish(_ result: Result<[String: String], Error>) {
        guard self.result == nil else { return }
        self.result = result
        listener?.cancel()
        listener = nil
        continuation?.resume(with: result)
        continuation = nil
    }
}
