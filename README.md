<p align="center">
  <img src="assets/icon.png" alt="GDriveBar icon" width="128" height="128">
</p>

<h1 align="center">GDriveBar</h1>

<p align="center">A lightweight native macOS menu bar wrapper for mounting Google Drive (and any other <code>rclone</code> remote) via <strong><code>rclone</code> + <a href="https://github.com/macos-fuse-t/fuse-t">FUSE-T</a></strong>—no kernel extensions, no Electron, and <strong>zero background sync</strong> when unmounted.</p>

<p align="center">
  <img src="assets/screenshot.png" alt="GDriveBar menu" width="320">
</p>

- **Native Swift / AppKit** (`LSUIElement`, no Dock icon, ~30 MB RAM)
- **Kextless mounting:** uses `rclone mount` + FUSE-T (`--vfs-cache-mode full -o noappledouble`)
- **Works with MacPorts, Homebrew, or `~/.local/bin`:** auto-detects `rclone` and `libfuse-t.dylib`
- **Built-in large-file transfers:** dedicated **Upload to Drive…** and **Download from Drive…** actions using `rclone copy` with live progress, cancel support, and bandwidth caps

## Features

- **Mount / Unmount / Remount** with automatic wake-from-sleep stale-mount recovery
- **Safe Unmount guard:** warns if VFS uploads or an active `rclone copy` are still in progress
- **Live quota display** (`rclone about`, cached every 10 minutes)
- **Active upload/copy indicator:** orange cloud icon + in-place live progress without menu flicker
- **Options:** Read-Only Mount toggle, Bandwidth Limit (`Unlimited` / `2 MB/s` / `5 MB/s`), Desktop Shortcut toggle, multi-remote switcher (`rclone listremotes`)
- **VFS Cache management:** live cache size, Reveal in Finder, Clear Cache (when unmounted)
- **Test Connection / Auth Check** (`rclone lsd`) with OAuth reconnect hint
- **Launch at Login** toggle, optional unexpected-unmount macOS notifications, single-instance `flock`

## Prerequisites

1. **Install [FUSE-T](https://github.com/macos-fuse-t/fuse-t)** (kextless FUSE for macOS — download the `.pkg` from its Releases page or install via Homebrew cask).
2. **Install `rclone`** and configure your Google Drive remote (e.g., named `gdrive:`):
   ```sh
   # MacPorts
   sudo port install rclone

   # or Homebrew
   brew install rclone

   # Configure your remote
   rclone config
   ```

## Install

### Option 1: Download from Releases
1. Download `GDriveBar-universal.zip` from the [Releases](https://github.com/sundaking/GDriveBar/releases) page (universal `arm64` + `x86_64`, macOS 12+).
2. Unzip and drag `GDriveBar.app` to `/Applications/`.
3. Because release builds are ad-hoc signed (not notarized with a paid Apple Developer ID), clear Gatekeeper quarantine once:
   ```sh
   xattr -cr /Applications/GDriveBar.app
   ```

### Option 2: Build from source
Requires Xcode Command Line Tools (`xcode-select --install`):

```sh
git clone https://github.com/sundaking/GDriveBar.git
cd GDriveBar
./build.sh
open -a GDriveBar
```

## Related menu bar apps

- **[ClamBar](https://github.com/sundaking/ClamBar)** — lightweight on-demand macOS menu bar wrapper for ClamAV + local SHA-256 VirusTotal hash lookup
- **[TunnelBar](https://github.com/sundaking/TunnelBar)** — lightweight native macOS menu bar manager for persistent SSH port-forwarding tunnels from `~/.ssh/config`
- **[PortBar](https://github.com/sundaking/PortBar)** — zero-dependency native macOS menu bar monitor and process killer for local listening TCP dev ports

## License

[MIT](LICENSE)
