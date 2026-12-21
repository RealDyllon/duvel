# Duvel

Duvel is a video player built for **watching Dolby Vision movies on Apple silicon Macs**.

Duvel uses [mpv](https://github.com/mpv-player/mpv) as its playback engine through libmpv. Open a local file or paste an HTTPS link, switch audio and subtitle tracks, and resume from the home screen.

[Download Duvel](https://github.com/RealDyllon/duvel/releases/latest) for macOS 15 or later. Unzip the download and move Duvel to Applications. This build is ad hoc signed and hasn’t been notarized by Apple, so macOS may block the first launch.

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
