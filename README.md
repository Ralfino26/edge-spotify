<div align="center">
  <img src="boringNotch/Assets.xcassets/AppIcon.appiconset/notch-stage-icon2%2013.png" width="96" alt="Edge Spotify icon">

  # Edge Spotify

  *Spotify in your MacBook notch. Hover to control it, click the cover to switch playlists.*

  ![macOS](https://img.shields.io/badge/macOS-14%2B-black?style=flat-square&logo=apple)
  ![Swift](https://img.shields.io/badge/Swift-SwiftUI-F05138?style=flat-square&logo=swift&logoColor=white)
  [![License](https://img.shields.io/badge/License-GPL--3.0-blue?style=flat-square)](LICENSE)

  [Features](#features) • [Getting started](#getting-started) • [Usage](#usage) • [Playlists](#playlists) • [How it works](#how-it-works)

</div>

![Edge Spotify demo](assets/demo.gif)

Edge Spotify is a minimal macOS notch app for Spotify and anything else in system Now Playing. It is a fork of [Boring Notch](https://github.com/TheBoredTeam/boring.notch), keeping its notch chrome and music live activity and stripping everything else. No Dock icon, no menu bar icon: just the notch.

## Features

- **Notch player**: hover the notch for artwork, title, artist, a scrubbable progress bar and playback controls.
- **Playlist picker**: click the album cover to scroll through your Spotify playlists and start one on shuffle with a single click, without Spotify coming to the front. Most recently played comes first, and Spotify's own mixes can be pinned by link.
- **Swipe to close**: swipe up on the open notch to close it.
- **Now Playing support**: also works with Apple Music and other apps that report to system Now Playing.
- **Starts at login**: registers itself as a login item on first launch.

## Getting started

### Requirements

- macOS 14 or later (built for MacBooks with a notch)
- Full [Xcode](https://developer.apple.com/xcode/) (the Command Line Tools alone are not enough)
- The Spotify desktop app
- Spotify Premium, for the playlist picker only (see [Playlists](#playlists))

### Build and install

```bash
git clone https://github.com/Ralfino26/edge-spotify.git
cd edge-spotify
./Scripts/run.sh
```

`run.sh` builds a Release version, installs it to `/Applications/EdgeSpotify.app` (replacing any running copy) and launches it.

To build without installing:

```bash
./Scripts/build.sh
open .build/EdgeSpotify.app
```

> [!NOTE]
> Run Edge Spotify from `/Applications`, not from `.build`, so the login item keeps working after a reboot.

## Usage

1. Play something in Spotify (or another app that reports Now Playing).
2. Hover the MacBook notch to open the player.
3. Click the album cover to open your playlists. Right-click it to open Spotify, disconnect your Spotify account or reset the client ID.

Manage starting at login under **System Settings → General → Login Items** (EdgeSpotify).

## Playlists

The playlist list and playback use the Spotify Web API, so the picker needs a one-time setup with your own Spotify developer app.

1. Create an app in the [Spotify developer dashboard](https://developer.spotify.com/dashboard).
2. Add this redirect URI exactly, select **Web API** and save:
   ```
   http://127.0.0.1:43821/callback
   ```
3. Copy the app's **Client ID**.
4. In the notch, click the album cover, then **Paste Client ID** → **Connect Spotify**, and approve in the browser.

> [!IMPORTANT]
> Spotify requires Premium on the account that owns a Development Mode app, and only accepts `127.0.0.1` (not `localhost`) for local redirect URIs. A mismatch shows up as `redirect_uri: Not matching configuration`.

### Mixes

Spotify doesn't give personal developer apps its own playlists (Daily Mix, Discover Weekly, Release Radar, other mixes), so they don't show up in the list by themselves. Pin them instead:

1. In Spotify, open the mix and choose **Share → Copy link**.
2. Open the playlist picker and click the pin button.

Pinned mixes stay at the top of the list, with their name and cover from Spotify's public link preview. Right-click one to unpin it. If the Web API won't start a mix, Edge Spotify plays it through the Spotify app instead.

### Order

The most recently played playlists and mixes come first: anything started from the notch moves to the top right away, and what you play in Spotify itself is picked up from your recently played and current playback each time you open the list. Spotify only keeps your last 50 songs, so Edge Spotify remembers when each playlist last played. Playlists you haven't played yet follow in your library's order.

> [!TIP]
> The playlists themselves refresh in the background when you open the list, at most every five minutes. If you connected before this ordering was added, click **Reconnect Spotify** once to grant access to your recently played.

## How it works

| Part | What it does |
| --- | --- |
| [`SpotifyController`](boringNotch/MediaControllers/SpotifyController.swift) | Reads the current track and sends play, pause, skip and seek to the Spotify app through AppleScript. |
| [`NowPlayingController`](boringNotch/MediaControllers/NowPlayingController.swift) | Reads system Now Playing through the bundled [`mediaremote-adapter`](mediaremote-adapter/). |
| [`SpotifyAuth`](boringNotch/managers/SpotifyAuth.swift) | Spotify login with Authorization Code + PKCE. The browser redirects to a one-shot listener on `127.0.0.1:43821`; the refresh token is stored in your Keychain. |
| [`SpotifyPlaylistStore`](boringNotch/managers/SpotifyPlaylistStore.swift) | Fetches and caches your playlists, keeps pinned mixes and the recently played order, and starts a playlist on this Mac's Spotify device through the Web API so Spotify stays in the background. |
| [`PlaylistPickerView`](boringNotch/components/Music/PlaylistPickerView.swift) | The scrolling playlist list next to the album cover. |

Playlists are cached in `~/Library/Containers/com.byralf.edgespotify/Data/Library/Application Support/EdgeSpotify/`. No data leaves your Mac except the calls to Spotify.
