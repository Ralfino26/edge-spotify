//
//  PlaylistPickerView.swift
//  boringNotch
//
//  Edge Spotify: scrollable list of the user's Spotify playlists, shown next to
//  the album cover. Tapping a playlist starts it immediately. Mixes pinned from a
//  copied Spotify link sit at the top; right-click one to unpin it.
//

import AppKit
import SwiftUI

struct PlaylistPickerView: View {
    @ObservedObject var store = SpotifyPlaylistStore.shared
    let onPicked: () -> Void

    @State private var pressedID: String?
    @State private var clipboardHint: String?
    @State private var pinMessage: PinMessage?
    @State private var isPinning = false

    private struct PinMessage: Equatable {
        let text: String
        let isError: Bool
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            store.clearPlayError()
            store.prepare()
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 6) {
            Text("Playlists")
                .font(.headline)
                .foregroundStyle(.white)
            if store.isRefreshing && !store.playlists.isEmpty {
                ProgressView().controlSize(.mini)
            }
            Spacer()
            if store.state == .loaded || store.state == .loading {
                iconButton("pin", action: pinFromClipboard)
                    .help("Pin a mix: copy its link in Spotify (Share → Copy link), then click here")
                    .disabled(isPinning)
            }
            iconButton("xmark", action: onPicked)
        }
    }

    // MARK: - States

    @ViewBuilder
    private var content: some View {
        switch store.state {
        case .needsClientID:
            setupClientID
        case .needsLogin:
            message(
                icon: "person.crop.circle.badge.checkmark",
                text: "Connect your Spotify account to see your playlists.",
                button: "Connect Spotify"
            ) { store.connect() }
        case .needsReconnect:
            message(
                icon: "arrow.triangle.2.circlepath",
                text: "Reconnect once so your most recently played playlists show on top.",
                button: "Reconnect Spotify"
            ) { store.connect() }
        case .loggingIn:
            message(
                icon: "safari",
                text: "Finish the login in your browser…",
                button: "Cancel"
            ) { store.disconnect() }
        case .loading where store.playlists.isEmpty:
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let error):
            message(icon: "exclamationmark.triangle", text: error, button: "Try again") {
                store.refresh()
            }
        default:
            if store.playlists.isEmpty && store.pinned.isEmpty {
                message(icon: "music.note.list", text: "No playlists found.", button: "Refresh") {
                    store.refresh()
                }
            } else {
                playlistList
            }
        }
    }

    private var setupClientID: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Copy the Client ID of your Spotify developer app, then paste it here.")
                .font(.caption)
                .foregroundStyle(.gray)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                pillButton("Paste Client ID") { pasteClientID() }
                pillButton("Open Dashboard") {
                    NSWorkspace.shared.open(URL(string: "https://developer.spotify.com/dashboard")!)
                }
            }
            if let clipboardHint {
                Text(clipboardHint)
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private func pasteClientID() {
        let text = NSPasteboard.general.string(forType: .string)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // Spotify client IDs are 32 hex characters.
        guard text.count == 32, text.allSatisfy(\.isHexDigit) else {
            clipboardHint = "Clipboard doesn't contain a Spotify Client ID."
            return
        }
        clipboardHint = nil
        store.setClientID(text)
    }

    private func message(icon: String, text: String, button: String, action: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: icon).foregroundStyle(.gray)
                Text(text)
                    .font(.caption)
                    .foregroundStyle(.gray)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            pillButton(button, action: action)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    // MARK: - List

    private var playlistList: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let pinMessage {
                HStack(spacing: 4) {
                    Image(systemName: pinMessage.isError ? "info.circle.fill" : "pin.fill")
                    Text(pinMessage.text).lineLimit(2)
                }
                .font(.caption2)
                .foregroundStyle(pinMessage.isError ? .orange : .green)
                .transition(.opacity)
            }
            if let error = store.playError {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                    Text(error).lineLimit(2)
                }
                .font(.caption2)
                .foregroundStyle(.orange)
                .transition(.opacity)
            }
            playlistScroll
        }
    }

    private var playlistScroll: some View {
        ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(spacing: 2) {
                ForEach(store.sortedPlaylists) { playlist in
                    let pinned = store.isPinned(playlist)
                    PlaylistRow(playlist: playlist, isPressed: pressedID == playlist.id, isPinned: pinned)
                        .contentShape(Rectangle())
                        .onTapGesture { play(playlist) }
                        .contextMenu {
                            if pinned {
                                Button("Unpin \(playlist.name)") { store.unpin(playlist) }
                            }
                        }
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.viewAligned)
        .mask(
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .black, location: 0.06),
                    .init(color: .black, location: 0.9),
                    .init(color: .clear, location: 1),
                ],
                startPoint: .top, endPoint: .bottom
            )
        )
    }

    private func pinFromClipboard() {
        isPinning = true
        Task {
            let result = await store.pinFromClipboard()
            isPinning = false
            let message: PinMessage
            switch result {
            case .pinned(let name):
                message = PinMessage(text: "Pinned \(name)", isError: false)
            case .alreadyPinned(let name):
                message = PinMessage(text: "\(name) is already pinned", isError: true)
            case .noLink:
                message = PinMessage(text: "Copy a playlist or mix link in Spotify first (Share → Copy link)", isError: true)
            }
            withAnimation(.easeOut(duration: 0.15)) { pinMessage = message }
            try? await Task.sleep(for: .seconds(4))
            if pinMessage == message {
                withAnimation(.easeOut(duration: 0.15)) { pinMessage = nil }
            }
        }
    }

    private func play(_ playlist: SpotifyPlaylist) {
        guard pressedID == nil else { return }
        withAnimation(.easeOut(duration: 0.12)) { pressedID = playlist.id }
        Task {
            let started = await store.play(playlist)
            withAnimation(.easeOut(duration: 0.12)) { pressedID = nil }
            if started {
                onPicked()
                try? await Task.sleep(for: .milliseconds(600))
                MusicManager.shared.forceUpdate()
            }
        }
    }

    // MARK: - Buttons

    private func iconButton(_ systemName: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.gray)
                .frame(width: 22, height: 22)
                .background(Circle().fill(Color.white.opacity(0.08)))
        }
        .buttonStyle(.plain)
    }

    private func pillButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.black)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color(red: 0.12, green: 0.84, blue: 0.38)))
        }
        .buttonStyle(.plain)
    }
}

private struct PlaylistRow: View {
    let playlist: SpotifyPlaylist
    let isPressed: Bool
    var isPinned = false
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            cover
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 3) {
                    if isPinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 8))
                            .foregroundStyle(Color(red: 0.12, green: 0.84, blue: 0.38))
                    }
                    Text(playlist.name)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }
                Text(subtitle)
                    .font(.system(size: 10))
                    .foregroundStyle(.gray)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Image(systemName: "play.fill")
                .font(.system(size: 10))
                .foregroundStyle(.white)
                .opacity(hovering ? 0.9 : 0)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.white.opacity(isPressed ? 0.2 : hovering ? 0.1 : 0))
        )
        .scaleEffect(isPressed ? 0.97 : 1)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
    }

    private var subtitle: String {
        if isPinned { return "Pinned · Spotify" }
        var parts: [String] = []
        if let count = playlist.trackCount { parts.append("\(count) songs") }
        if !playlist.owner.isEmpty { parts.append(playlist.owner) }
        return parts.joined(separator: " · ")
    }

    private var cover: some View {
        AsyncImage(url: playlist.imageURL, transaction: Transaction(animation: .easeOut(duration: 0.2))) { phase in
            if case .success(let image) = phase {
                image.resizable().aspectRatio(contentMode: .fill)
            } else {
                ZStack {
                    Color.white.opacity(0.08)
                    Image(systemName: "music.note.list")
                        .font(.system(size: 12))
                        .foregroundStyle(.gray)
                }
            }
        }
        .frame(width: 32, height: 32)
        .clipShape(RoundedRectangle(cornerRadius: 5))
    }
}
