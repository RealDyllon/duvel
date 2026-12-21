# Duvel

Duvel is a video player built for **watching Dolby Vision movies on Apple silicon Macs**.

Duvel uses [mpv](https://github.com/mpv-player/mpv) as its playback engine through libmpv. Open a local file or paste an HTTPS link, switch audio and subtitle tracks, and resume from the home screen.

## Install

Requires an Apple silicon Mac running macOS 15 or later.

1. Download the **arm64 ZIP** from the [latest release](https://github.com/RealDyllon/duvel/releases/latest).
2. Unzip it, drag **Duvel.app** into **Applications**, then open it.
3. If macOS says Apple can’t verify Duvel, dismiss the alert. Go to **System Settings → Privacy & Security**, scroll down to **Security**, click **Open Anyway** next to Duvel, and confirm.

Duvel is ad hoc signed and hasn’t been notarized by Apple. Only approve a copy you trust. If macOS reports malware or a damaged app, stop and [check Apple’s guidance](https://support.apple.com/en-us/102445).

### Terminal alternative

For the verification warning in step 3, you can remove the download quarantine flag from Duvel alone. First, in Terminal, type `shasum -a 256` followed by a space, drag the downloaded ZIP into the window, and press Return.

Only continue if the checksum matches the SHA-256 value on the release page.

```sh
xattr -d com.apple.quarantine /Applications/Duvel.app
open /Applications/Duvel.app
```

## Keyboard shortcuts

| Key | Action |
| --- | --- |
| ⌘O | Open a movie |
| ⇧⌘O | Open a URL |
| ⌃O | Browse WebDAV |
| Space | Play or pause |
| ← / → | Skip five seconds |
| F6 | Show diagnostics |
| F7 | Toggle hardware decoding |

## Comparing HDR playback

Find a scene with bright highlights and deep shadows. Use **F8** and **F9** to compare SDR and HDR10, then **F11** to return to automatic rendering. The **Picture** menu also has a Dolby Vision mode via libplacebo (**F10**) and an experimental Apple playback path (**F12**).

## Build from source

You’ll need macOS 15 or later on Apple silicon, Xcode, Homebrew, and [uv](https://docs.astral.sh/uv/).

Check [Dependencies.lock](Vendor/Dependencies.lock) first. The build requires **exact Homebrew versions**, including formula revisions. If Homebrew installs a newer version, the script stops and prints the expected and active versions.

```sh
brew install uv ffmpeg libass libplacebo vulkan-headers vulkan-loader molten-vk pkgconf
./build.sh
open .build/Duvel.app
```

The first build fetches mpv, applies Duvel’s macOS renderer and frame timing patches, and builds libmpv locally. The app and build tools live under `.build/`.

## Smoke tests

Run these from a logged-in macOS desktop. Each command builds and launches a separate test app.

```sh
./build.sh --smoke         # Playback, seeking, tracks, and resume
./build.sh --direct-smoke  # HTTPS transport and playback
```

For packaging and publishing a build, see the [release guide](docs/RELEASE.md).
