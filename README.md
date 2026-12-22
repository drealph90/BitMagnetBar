# BitMagnetBar

[![CI](https://github.com/drealph90/BitMagnetBar/actions/workflows/ci.yml/badge.svg)](https://github.com/drealph90/BitMagnetBar/actions/workflows/ci.yml)
![Platform](https://img.shields.io/badge/platform-macOS%20%7C%20Windows%20%7C%20Linux-blue)
![Architecture](https://img.shields.io/badge/arch-arm64%20%7C%20x86__64-lightgrey)
![License](https://img.shields.io/badge/license-MIT-green)

A self-contained menu bar / system tray application that bundles and manages **PostgreSQL 16.16** and the **[bitmagnet](https://github.com/bitmagnet-io/bitmagnet)** DHT crawler (`http_server`, `queue_server`, and `dht_crawler`) across **macOS**, **Windows**, and **Linux**.

Designed to run out of the box with **zero external runtime dependencies**—no Docker, no Homebrew, no VC++ Redistributable, no system PostgreSQL, and no Go toolchain required.

---

## Features

- **Native Tray UI on Every OS**:
  - **macOS (`13.0+`)**: Native Swift/AppKit menu bar app (`LSUIElement`) with custom vector template icon, `⌘` keyboard shortcuts, and universal (`arm64` + `x86_64`) support.
  - **Windows (`10+`)**: Pure-Go system tray app (`x64` & `arm64`, `-H windowsgui`) with embedded multi-resolution `.ico`/manifest resources, dark/light taskbar icons, double-click Web UI launch, and no console popups.
  - **Linux (`x86_64` & `arm64`/`aarch64`)**: Pure-Go system tray app using D-Bus StatusNotifierItem (`org.kde.StatusNotifierWatcher`), portable `.tar.gz`, and single-file `.AppImage` bundles.
- **One-Click Service Lifecycle**:
  - **Start Service**: Initializes an isolated PostgreSQL 16.16 cluster with SCRAM-SHA-256 authentication (`0600` local credentials), creates the `bitmagnet` database, and launches `bitmagnet worker run --all`.
  - **Stop Service & Clean Exit**: Gracefully shuts down BitMagnet first and then stops PostgreSQL (`pg_ctl stop -m fast`). Prevents duplicate app instances via native OS locking (`flock` on macOS/Linux, named Mutex on Windows).
- **Live Telemetry & Dynamic Port Selection**:
  - Polls BitMagnet's GraphQL health and search endpoints to display **indexed torrent count**, **DHT status** (`Active`, `Bootstrapping…`, `Inactive`, `Degraded`), **Web UI** URL, and **DHT port**.
  - Automatically falls back to open local ports if `55432` (PostgreSQL), `3333` (HTTP/GraphQL), or `3334` (DHT TCP/UDP) are already occupied.
- **Convenience Controls**:
  - **Open Web UI…** in your default browser (`http://127.0.0.1:3333` by default)
  - **Start Service on Launch** toggle (persisted in `UserDefaults` on macOS, `settings.json` on Windows/Linux)
  - **Open Logs Folder…** & **Open Data Folder…** shortcuts
- **Self-Contained PostgreSQL 16.16 + Extensions**:
  - Bundles `postgres`, `initdb`, `pg_ctl`, `pg_isready`, `psql`, `createdb`, `pg_dump`, `pg_restore`, `libpq`, and extensions (`pg_trgm`, `btree_gin`, `plpgsql`) compiled directly from PostgreSQL `16.16` source:
    - macOS: universal (`arm64` + `x86_64`) against system libs & `@executable_path/../lib/libpq.5.dylib`
    - Windows: native UCRT via `llvm-mingw` (`x64` & `arm64`, zero external DLLs outside bundled `LIBPQ.dll`)
    - Linux: Ubuntu 22.04 (`glibc 2.35+`) baseline with `$ORIGIN` RPATH relocation

---

## Installation (Pre-built Releases)

Download the archive or installer for your platform from the [Releases](https://github.com/drealph90/BitMagnetBar/releases) page (optional `.sha256` checksum files are published alongside every asset):

| Platform | Architecture | Package | Notes |
| --- | --- | --- | --- |
| macOS `13.0+` | Universal (`arm64` + `x86_64`) | `BitMagnetBar-macos-universal.zip` | Unzip and move `BitMagnetBar.app` to `/Applications` |
| Windows `10+` | `x64` | `BitMagnetBar-Setup-x64.exe` | Per-user installer (Start Menu, Desktop, optional Startup, Uninstaller) |
| Windows `10+` | `arm64` | `BitMagnetBar-Setup-arm64.exe` | Per-user installer for Windows on ARM |
| Windows `10+` | `x64` / `arm64` | `BitMagnetBar-windows-{x64,arm64}.zip` | Portable zip; extract and run `BitMagnetBar.exe` |
| Linux | `x86_64` | `BitMagnetBar-linux-x86_64.AppImage` | `chmod +x` and run directly (FUSE2/3 or `--appimage-extract-and-run`) |
| Linux | `arm64` / `aarch64` | `BitMagnetBar-linux-aarch64.AppImage` | `chmod +x` and run directly on ARM64 Linux |
| Linux | `x86_64` / `arm64` | `BitMagnetBar-linux-{x86_64,arm64}.tar.gz` | Extract `tar -xzf ...` and run `./BitMagnetBar/BitMagnetBar` |

### Platform Notes

- **macOS Gatekeeper:** Pre-built releases are ad-hoc signed without an Apple Developer ID certificate. If macOS blocks launching `BitMagnetBar.app`, either **Right-click → Open** in Finder or clear quarantine in Terminal:

  ```zsh
  xattr -cr /Applications/BitMagnetBar.app
  ```

- **Windows SmartScreen:** Pre-built `.exe` binaries are unsigned; choose **More info → Run anyway** if Windows Defender SmartScreen prompts on first launch. The installer installs per-user under `%LOCALAPPDATA%\Programs\BitMagnetBar` (no administrator privileges required), and uninstalling preserves your crawler database under `%LOCALAPPDATA%\BitMagnetBar`.
- **Linux System Tray:** BitMagnetBar uses standard StatusNotifierItem (`org.kde.StatusNotifierWatcher`) over session D-Bus (built into KDE Plasma, XFCE, MATE, Cinnamon, LXQt, Waybar, etc.; on stock GNOME, enable the AppIndicator/KStatusNotifierItem extension).

---

## Building from Source

All build scripts automatically download and SHA-256 verify upstream PostgreSQL `16.16`, shallow-clone `bitmagnet` (`v0.10.1-beta.1`), and fetch AppImage tools (on Linux) into `vendor/`.

### macOS (`BitMagnetBar.app`)

**Prerequisites:** macOS 13.0+ with Xcode Command Line Tools (`xcode-select --install`), Go 1.23.6+, `git`, `curl`, `shasum`, `tar`.

```zsh
git clone https://github.com/drealph90/BitMagnetBar.git
cd BitMagnetBar
./build.sh
```

Pass `./build.sh --clean` to discard cached `build/` artifacts before rebuilding.

### Windows (`BitMagnetBar-windows-{x64,arm64}.zip` & `Setup-{x64,arm64}.exe`)

**Prerequisites (macOS or Linux host):** **Go 1.27+**, **Docker** (used for `mstorsjo/llvm-mingw`), **NSIS (`makensis`)**, `zip`, `git`, `curl`, `tar`.

```bash
./scripts/build_windows.sh
```

Useful flags: `--arch x64`, `--arch arm64`, `--no-installer` (portable `.zip` only), `--clean`, `--version 1.1.0`.

### Linux (`BitMagnetBar-linux-{x86_64,arm64}.tar.gz` & `.AppImage`)

**Prerequisites (macOS or Linux host):** **Go 1.27+**, **Docker** (`ubuntu:22.04` build container for `glibc 2.35` baseline; on x86_64 hosts building `arm64`, register QEMU binfmt support), `git`, `curl`, `tar`.

```bash
./scripts/build_linux.sh
```

Useful flags: `--arch x86_64`, `--arch arm64`, `--no-appimage` (`.tar.gz` only), `--clean`, `--version 1.1.0`.

### Running Go Unit Tests

```bash
cd tray
go vet ./...
go test -v ./...
```

---

## Data, Logs & Configuration

Runtime state is stored strictly per-user and isolated from any system PostgreSQL installation:

| OS | Default Data Directory | PostgreSQL IPC |
| --- | --- | --- |
| **macOS** | `~/Library/Application Support/BitMagnetBar/` | TCP `127.0.0.1` + Unix socket `/tmp/bmb-pg-<uid>` |
| **Windows** | `%LOCALAPPDATA%\BitMagnetBar\` | TCP `127.0.0.1` loopback |
| **Linux** | `~/.local/share/BitMagnetBar/` (or `$XDG_DATA_HOME/BitMagnetBar/`) | TCP `127.0.0.1` + Unix socket `/tmp/bmb-pg-<uid>` |

Inside the data directory:

| Path | Purpose |
| --- | --- |
| `pgdata/` | Isolated PostgreSQL 16.16 database cluster |
| `xdg/config`, `xdg/data` | BitMagnet XDG configuration and runtime data |
| `logs/service.log` | BitMagnetBar lifecycle & health log (auto-rotated) |
| `logs/postgres.log` | PostgreSQL server log (auto-rotated) |
| `logs/bitmagnet.log` | BitMagnet crawler & HTTP server log (auto-rotated) |
| `db-credentials` | Randomly generated local PostgreSQL password (`0600`) |
| `settings.json` | Persisted tray preferences on Windows & Linux |

Override the data directory on any platform with `BITMAGNETBAR_DATA_DIR`:

```zsh
BITMAGNETBAR_DATA_DIR=/tmp/bitmagnet-test ./BitMagnetBar
```

---

## Project Structure

```text
BitMagnetBar/
├── app/                         # macOS Swift/AppKit menu bar application
│   ├── Info.plist
│   ├── ServiceManager.swift
│   ├── StatusBarController.swift
│   ├── AppDelegate.swift
│   └── main.swift
├── tray/                        # Pure-Go Windows & Linux tray application (CGO_ENABLED=0)
│   ├── go.mod / go.sum
│   ├── cmd/bitmagnetbar/        # Tray UI, lifecycle manager & OS-specific backends
│   ├── cmd/genicon/             # Multi-res .ico, 256px .png & Windows .syso generator
│   └── internal/appicon/        # Procedural vector magnet/glyph rasterizer
├── packaging/
│   ├── linux/                   # AppRun launcher & XDG bitmagnetbar.desktop entry
│   └── windows/installer.nsi    # Per-user NSIS installer & uninstaller script
├── scripts/
│   ├── make_icon.swift          # macOS AppIcon.icns generator
│   ├── build_windows.sh         # Windows x64/arm64 cross-build & NSIS packaging script
│   └── build_linux.sh           # Linux x86_64/arm64 cross-build & AppImage packaging script
├── .github/workflows/
│   ├── ci.yml                   # Swift lint/build + Go vet/test, cross-compile & NSIS/desktop checks
│   └── release.yml              # Parallel macOS, Windows & Linux builds + GitHub Release upload
├── build.sh                     # Self-contained universal macOS .app build script
├── LICENSE                      # MIT License (BitMagnetBar)
└── THIRD_PARTY_NOTICES.md       # Licenses for bundled PostgreSQL 16, bitmagnet & Go/packaging components
```

---

## License & Acknowledgments

- **BitMagnetBar** is licensed under the [MIT License](LICENSE).
- Built with and bundles **[bitmagnet](https://github.com/bitmagnet-io/bitmagnet)** (MIT License), **[PostgreSQL](https://www.postgresql.org/)** (PostgreSQL License), and pure-Go system tray/packaging libraries listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
