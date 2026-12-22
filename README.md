# BitMagnetBar

[![CI](https://github.com/drealph90/BitMagnetBar/actions/workflows/ci.yml/badge.svg)](https://github.com/drealph90/BitMagnetBar/actions/workflows/ci.yml)
![Platform](https://img.shields.io/badge/macOS-13.0%2B-blue)
![Architecture](https://img.shields.io/badge/arch-arm64%20%7C%20x86__64-lightgrey)
![License](https://img.shields.io/badge/license-MIT-green)

A self-contained native macOS menu bar application that bundles and manages **PostgreSQL 16.16** and the **[bitmagnet](https://github.com/bitmagnet-io/bitmagnet)** DHT crawler (`http_server`, `queue_server`, and `dht_crawler`) inside a single Universal (`arm64` + `x86_64`) `.app` bundle.

Designed to run out of the box on macOS 13.0 (Ventura) and later with **zero external runtime dependencies**—no Docker, no Homebrew, no system PostgreSQL, and no Go toolchain required.

---

## Features

- **Native Menu Bar App (`LSUIElement`)**: Lives quietly in the macOS menu bar with a custom vector template icon that adapts to service state (`Stopped`, `Starting`, `Running`, `Stopping`, `Error`), without cluttering the Dock.
- **One-Click Service Lifecycle**:
  - **Start Service (`⌘S`)**: Initializes an isolated PostgreSQL 16 cluster with SCRAM-SHA-256 authentication (`0600` local credentials), creates the `bitmagnet` database, and launches `bitmagnet worker run --all`.
  - **Stop Service (`⌘X`) & Clean Exit (`⌘Q`)**: Gracefully terminates BitMagnet (`SIGTERM` with fallback) and cleanly shuts down PostgreSQL (`pg_ctl stop -m fast`). Also handles `SIGTERM`/`SIGINT` and prevents duplicate app instances.
- **Live Telemetry & Dynamic Port Selection**:
  - Polls BitMagnet's GraphQL health and search endpoints to show live **indexed torrent count**, **DHT status** (`Active`, `Bootstrapping…`, `Inactive`, `Degraded`), **Web UI** address, and **DHT port** in the menu.
  - Automatically selects fallback ports if `55432` (PostgreSQL), `3333` (HTTP/GraphQL), or `3334` (DHT TCP/UDP) are already in use.
- **Convenience Controls**:
  - **Open Web UI… (`⌘O`)** in your default browser (`http://127.0.0.1:3333` by default)
  - **Start Service on Launch** toggle (persisted in `UserDefaults`)
  - **Open Logs Folder… (`⌘L`)** & **Open Data Folder…** shortcuts
- **Zero External Runtime Dependencies**:
  - Universal (`arm64` + `x86_64`) `bitmagnet` binary built with `CGO_ENABLED=0`
  - Universal (`arm64` + `x86_64`) PostgreSQL 16.16 binaries (`postgres`, `initdb`, `pg_ctl`, `pg_isready`, `psql`, `createdb`, `pg_dump`, `pg_restore`) + `pg_trgm`, `btree_gin`, and `plpgsql` extensions linked strictly against macOS system libraries and bundled `@executable_path/../lib/libpq.5.dylib` (`minos 13.0`).

---

## Installation (Pre-built Release)

1. Download `BitMagnetBar-macos-universal.zip` from the [Releases](https://github.com/drealph90/BitMagnetBar/releases) page (and optionally verify its checksum with `shasum -a 256 -c BitMagnetBar-macos-universal.zip.sha256`).
2. Unzip and move `BitMagnetBar.app` into `/Applications`.
3. Launch `BitMagnetBar.app` from Finder or Terminal:

```zsh
open /Applications/BitMagnetBar.app
```

> **Note on Gatekeeper:** Pre-built releases are ad-hoc signed without an Apple Developer ID certificate. If macOS blocks launching `BitMagnetBar.app` after downloading, either **Right-click → Open** in Finder, or remove the quarantine attribute in Terminal:
>
> ```zsh
> xattr -cr /Applications/BitMagnetBar.app
> ```

---

## Building from Source

### Prerequisites

- macOS 13.0+ with **Xcode Command Line Tools** (`xcode-select --install`)
- **Go 1.23.6+** (`brew install go` or official installer)
- Standard tools: `git`, `curl`, `shasum`, `tar`

### Build

```zsh
git clone https://github.com/drealph90/BitMagnetBar.git
cd BitMagnetBar
./build.sh
```

What `./build.sh` does:
1. Downloads and SHA-256 verifies PostgreSQL `16.16` and shallow-clones `bitmagnet` (`v0.10.1-beta.1`) into `vendor/` if not already present.
2. Cross-compiles universal (`arm64` + `x86_64`) PostgreSQL 16.16 + `pg_trgm` / `btree_gin` extensions, rewriting install names to `@executable_path/../lib/libpq.5.dylib` / `@loader_path/../libpq.5.dylib`.
3. Cross-compiles universal (`arm64` + `x86_64`) `bitmagnet` (`CGO_ENABLED=0`).
4. Generates `AppIcon.icns` via [scripts/make_icon.swift](scripts/make_icon.swift).
5. Compiles the Swift/AppKit menu bar app, assembles `BitMagnetBar.app`, ad-hoc signs all bundled binaries inside-out, and verifies self-contained library linkage via `otool -L` and `codesign --verify`.

To force a clean rebuild (clearing cached `build/` artifacts):

```zsh
./build.sh --clean
```

---

## Data, Logs & Configuration

All runtime state is stored per-user under `~/Library/Application Support/BitMagnetBar/`:

| Path | Purpose |
| --- | --- |
| `pgdata/` | Isolated PostgreSQL 16.16 database cluster |
| `xdg/config`, `xdg/data` | BitMagnet XDG configuration and runtime data |
| `logs/service.log` | BitMagnetBar lifecycle & health log (auto-rotated) |
| `logs/postgres.log` | PostgreSQL server log (auto-rotated) |
| `logs/bitmagnet.log` | BitMagnet crawler & HTTP server log (auto-rotated) |
| `db-credentials` | Randomly generated local PostgreSQL password (`0600`) |

Unix domain sockets for PostgreSQL are placed under `/tmp/bmb-pg-<uid>` (`0700`).

You can override the data directory location for testing or isolation by setting `BITMAGNETBAR_DATA_DIR`:

```zsh
BITMAGNETBAR_DATA_DIR=/tmp/bitmagnet-test open BitMagnetBar.app
```

---

## Project Structure

```text
BitMagnetBar/
├── app/
│   ├── Info.plist               # App bundle metadata & ATS local networking settings
│   ├── ServiceManager.swift     # PostgreSQL & BitMagnet lifecycle, ports, and GraphQL polling
│   ├── StatusBarController.swift# NSStatusItem menu UI & dynamic vector status bar icon
│   ├── AppDelegate.swift        # App startup, duplicate-instance guard, signal handling
│   └── main.swift               # NSApplication entry point (.accessory policy)
├── scripts/
│   └── make_icon.swift          # Procedural 1024px–16px AppIcon.icns generator
├── .github/workflows/
│   ├── ci.yml                   # Fast Swift compilation, Info.plist & zsh syntax check
│   └── release.yml              # Full universal .app build & GitHub Release packaging
├── build.sh                     # Self-contained universal macOS .app build script
├── LICENSE                      # MIT License (BitMagnetBar)
└── THIRD_PARTY_NOTICES.md       # Licenses for bundled PostgreSQL 16 & bitmagnet
```

---

## License & Acknowledgments

- **BitMagnetBar** is licensed under the [MIT License](LICENSE).
- Built with and bundles **[bitmagnet](https://github.com/bitmagnet-io/bitmagnet)** (MIT License) and **[PostgreSQL](https://www.postgresql.org/)** (PostgreSQL License). See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for full license texts.
