#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/build"
VENDOR_DIR="$ROOT_DIR/vendor"
DIST_DIR="$ROOT_DIR/dist"
TRAY_DIR="$ROOT_DIR/tray"
OBJ_DIR="$BUILD_DIR/obj"

PG_VERSION="16.16"
PG_URL="https://ftp.postgresql.org/pub/source/v${PG_VERSION}/postgresql-${PG_VERSION}.tar.bz2"
PG_SHA256="9d5cd8633043b75740d5d59749c6b7365e6aeb53c47098b1a5e80bb18f87881a"
PG_TARBALL="$VENDOR_DIR/postgresql-${PG_VERSION}.tar.bz2"

BITMAGNET_REPO="https://github.com/bitmagnet-io/bitmagnet.git"
BITMAGNET_REF="${BITMAGNET_REF:-v0.10.1-beta.1}"
BITMAGNET_SRC="$VENDOR_DIR/bitmagnet"
BITMAGNET_REV_STAMP="$BUILD_DIR/.bitmagnet-rev"

APPIMAGETOOL_VER="1.9.1"
APPIMAGETOOL_URL_X86_64="https://github.com/AppImage/appimagetool/releases/download/${APPIMAGETOOL_VER}/appimagetool-x86_64.AppImage"
APPIMAGETOOL_SHA256_X86_64="ed4ce84f0d9caff66f50bcca6ff6f35aae54ce8135408b3fa33abfc3cb384eb0"
APPIMAGETOOL_URL_AARCH64="https://github.com/AppImage/appimagetool/releases/download/${APPIMAGETOOL_VER}/appimagetool-aarch64.AppImage"
APPIMAGETOOL_SHA256_AARCH64="f0837e7448a0c1e4e650a93bb3e85802546e60654ef287576f46c71c126a9158"

RUNTIME_TAG="20251108"
RUNTIME_URL_X86_64="https://github.com/AppImage/type2-runtime/releases/download/${RUNTIME_TAG}/runtime-x86_64"
RUNTIME_SHA256_X86_64="2fca8b443c92510f1483a883f60061ad09b46b978b2631c807cd873a47ec260d"
RUNTIME_URL_AARCH64="https://github.com/AppImage/type2-runtime/releases/download/${RUNTIME_TAG}/runtime-aarch64"
RUNTIME_SHA256_AARCH64="00cbdfcf917cc6c0ff6d3347d59e0ca1f7f45a6df1a428a0d6d8a78664d87444"

APP_VERSION="${APP_VERSION:-1.1.0}"
ARCH_MODE="all"
CLEAN_BUILD=0
BUILD_APPIMAGE=1

usage() {
  cat <<'EOF'
Usage: ./scripts/build_linux.sh [options]

Builds self-contained Linux (x86_64 and/or arm64) BitMagnetBar portable .tar.gz
archives and AppImage bundles with relocated PostgreSQL 16.16 and bitmagnet
(CGO_ENABLED=0).

Options:
  --arch <x86_64|arm64|all>  Target architecture (default: all)
  --clean                    Remove cached Linux/PG build artifacts before building
  --no-appimage              Skip building .AppImage bundles (.tar.gz only)
  --version <ver>            Override application version (default: 1.1.0)
  -h, --help                 Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --arch)
      shift
      [[ $# -gt 0 ]] || { echo "Error: --arch requires a value" >&2; exit 1; }
      ARCH_MODE="$1"
      ;;
    --clean)
      CLEAN_BUILD=1
      ;;
    --no-appimage)
      BUILD_APPIMAGE=0
      ;;
    --version)
      shift
      [[ $# -gt 0 ]] || { echo "Error: --version requires a value" >&2; exit 1; }
      APP_VERSION="$1"
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
  shift
done

APP_VERSION="${APP_VERSION#v}"

case "$ARCH_MODE" in
  x86_64|amd64|x64)
    TARGET_ARCHES=("x86_64")
    ;;
  arm64|aarch64)
    TARGET_ARCHES=("arm64")
    ;;
  all)
    TARGET_ARCHES=("x86_64" "arm64")
    ;;
  *)
    echo "Error: unsupported --arch '$ARCH_MODE' (expected x86_64, arm64, or all)" >&2
    exit 1
    ;;
esac

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Error: required tool '$1' not found in PATH." >&2
    exit 1
  fi
}

file_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

write_sha256_file() {
  local dir="$1"
  local filename="$2"
  if command -v sha256sum >/dev/null 2>&1; then
    (cd "$dir" && sha256sum "$filename" > "${filename}.sha256")
  else
    (cd "$dir" && shasum -a 256 "$filename" > "${filename}.sha256")
  fi
}

download_and_verify() {
  local url="$1"
  local dest="$2"
  local expected_sha="$3"
  local mode="${4:-0644}"

  if [[ ! -f "$dest" ]]; then
    echo "  -> Downloading $(basename "$dest")..."
    local tmp_file="${dest}.tmp.$$"
    curl -fsSL "$url" -o "$tmp_file"
    mv "$tmp_file" "$dest"
  fi
  chmod "$mode" "$dest"

  local actual_sha
  actual_sha="$(file_sha256 "$dest")"
  if [[ "$actual_sha" != "$expected_sha" ]]; then
    echo "Error: SHA-256 mismatch for $dest" >&2
    echo "  expected: $expected_sha" >&2
    echo "  actual:   $actual_sha" >&2
    exit 1
  fi
}

for tool in go git curl tar docker; do
  require_cmd "$tool"
done
if ! command -v sha256sum >/dev/null 2>&1 && ! command -v shasum >/dev/null 2>&1; then
  echo "Error: required tool 'sha256sum' or 'shasum' not found in PATH." >&2
  exit 1
fi

HOST_UNAME_M="$(uname -m)"
case "$HOST_UNAME_M" in
  arm64|aarch64)
    HOST_LINUX_ARCH="arm64"
    HOST_AI_ARCH="aarch64"
    ;;
  x86_64|amd64)
    HOST_LINUX_ARCH="x86_64"
    HOST_AI_ARCH="x86_64"
    ;;
  *)
    HOST_LINUX_ARCH="x86_64"
    HOST_AI_ARCH="x86_64"
    ;;
esac

ensure_linux_builder_image() {
  local arch="$1"
  local docker_platform builder_img
  if [[ "$arch" == "arm64" ]]; then
    docker_platform="linux/arm64"
    builder_img="bmb-linux-builder:ubuntu22.04-arm64"
  else
    docker_platform="linux/amd64"
    builder_img="bmb-linux-builder:ubuntu22.04-amd64"
  fi

  if docker image inspect "$builder_img" >/dev/null 2>&1; then
    return
  fi

  echo "  -> Creating cached Ubuntu 22.04 Linux builder image ($docker_platform)..."
  docker build --platform "$docker_platform" -t "$builder_img" - >/dev/null <<'DOCKERFILE'
FROM ubuntu:22.04
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
    build-essential \
    bzip2 \
    ca-certificates \
    desktop-file-utils \
    file \
    patchelf \
    zlib1g-dev \
  && rm -rf /var/lib/apt/lists/*
DOCKERFILE
}

builder_image_for_arch() {
  if [[ "$1" == "arm64" ]]; then
    echo "bmb-linux-builder:ubuntu22.04-arm64"
  else
    echo "bmb-linux-builder:ubuntu22.04-amd64"
  fi
}

docker_platform_for_arch() {
  if [[ "$1" == "arm64" ]]; then
    echo "linux/arm64"
  else
    echo "linux/amd64"
  fi
}

if [[ "$CLEAN_BUILD" -eq 1 ]]; then
  echo "Cleaning cached Linux build artifacts..."
  for arch in "${TARGET_ARCHES[@]}"; do
    rm -rf \
      "$BUILD_DIR/postgres-linux-${arch}" \
      "$BUILD_DIR/stage-linux-${arch}" \
      "$BUILD_DIR/AppDir-${arch}" \
      "$BUILD_DIR/bitmagnet-linux-${arch}" \
      "$BUILD_DIR/.bitmagnet-rev-linux-${arch}"
  done
  rm -f "$BUILD_DIR/bitmagnetbar-256.png"
fi

mkdir -p "$BUILD_DIR" "$VENDOR_DIR" "$DIST_DIR" "$OBJ_DIR/gocache"
export GOCACHE="$OBJ_DIR/gocache"

# ------------------------------------------------------------------------------
# 0. Ensure vendored upstream sources & AppImage tools exist and verify SHA-256
# ------------------------------------------------------------------------------
echo "0/5 Checking vendored dependencies (Linux: ${TARGET_ARCHES[*]})..."
download_and_verify "$PG_URL" "$PG_TARBALL" "$PG_SHA256" 0644

if [[ ! -f "$BITMAGNET_SRC/go.mod" ]]; then
  echo "  -> Cloning bitmagnet (${BITMAGNET_REF})..."
  rm -rf "$BITMAGNET_SRC"
  git clone --depth 1 --branch "$BITMAGNET_REF" "$BITMAGNET_REPO" "$BITMAGNET_SRC"
fi

if [[ "$BUILD_APPIMAGE" -eq 1 ]]; then
  if [[ "$HOST_AI_ARCH" == "aarch64" ]]; then
    download_and_verify "$APPIMAGETOOL_URL_AARCH64" "$VENDOR_DIR/appimagetool-aarch64.AppImage" "$APPIMAGETOOL_SHA256_AARCH64" 0755
  else
    download_and_verify "$APPIMAGETOOL_URL_X86_64" "$VENDOR_DIR/appimagetool-x86_64.AppImage" "$APPIMAGETOOL_SHA256_X86_64" 0755
  fi
  for arch in "${TARGET_ARCHES[@]}"; do
    if [[ "$arch" == "arm64" ]]; then
      download_and_verify "$RUNTIME_URL_AARCH64" "$VENDOR_DIR/runtime-aarch64" "$RUNTIME_SHA256_AARCH64" 0755
    else
      download_and_verify "$RUNTIME_URL_X86_64" "$VENDOR_DIR/runtime-x86_64" "$RUNTIME_SHA256_X86_64" 0755
    fi
  done
fi

# ------------------------------------------------------------------------------
# 1. Compile and relocate standalone Linux PostgreSQL 16.16 in Ubuntu 22.04
# ------------------------------------------------------------------------------
build_pg_linux() {
  local linux_arch="$1"
  local pg_out="$BUILD_DIR/postgres-linux-${linux_arch}"

  if [[ -x "$pg_out/bin/postgres" ]] && \
     [[ -f "$pg_out/lib/libpq.so.5" ]] && \
     [[ -f "$pg_out/lib/postgresql/pg_trgm.so" ]] && \
     [[ -f "$pg_out/lib/postgresql/btree_gin.so" ]] && \
     [[ -f "$pg_out/share/postgresql/postgres.bki" ]]; then
    echo "  -> Reusing cached Linux PostgreSQL runtime ($linux_arch): $pg_out"
    return
  fi

  ensure_linux_builder_image "$linux_arch"
  local builder_img docker_platform
  builder_img="$(builder_image_for_arch "$linux_arch")"
  docker_platform="$(docker_platform_for_arch "$linux_arch")"

  echo "  -> Compiling PostgreSQL ${PG_VERSION} for Linux ($linux_arch) in Ubuntu 22.04..."
  rm -rf "$pg_out"
  mkdir -p "$pg_out"

  docker run --rm -i \
    --platform "$docker_platform" \
    -e PG_VERSION="$PG_VERSION" \
    -e HOST_UID="$(id -u)" \
    -e HOST_GID="$(id -g)" \
    -v "$VENDOR_DIR:/vendor:ro" \
    -v "$pg_out:/out" \
    "$builder_img" \
    bash -s <<'DOCKER_EOF'
set -euo pipefail

rm -rf /tmp/pgwork
mkdir -p /tmp/pgwork/src /tmp/pgwork/build /tmp/pgwork/dest
tar -xjf "/vendor/postgresql-${PG_VERSION}.tar.bz2" -C /tmp/pgwork/src --strip-components=1

cd /tmp/pgwork/build
CFLAGS="-O2" \
/tmp/pgwork/src/configure \
  --prefix=/pg \
  --disable-rpath \
  --without-icu \
  --without-readline \
  --with-zlib \
  --disable-nls >/dev/null

JOBS="$(nproc)"
make -j"$JOBS" >/dev/null
make -C contrib/pg_trgm -j"$JOBS" >/dev/null
make -C contrib/btree_gin -j"$JOBS" >/dev/null

make install DESTDIR=/tmp/pgwork/dest >/dev/null
make -C contrib/pg_trgm install DESTDIR=/tmp/pgwork/dest >/dev/null
make -C contrib/btree_gin install DESTDIR=/tmp/pgwork/dest >/dev/null

PG_DEST="/tmp/pgwork/dest/pg"
mkdir -p /out/bin /out/lib/postgresql /out/share

for b in postgres initdb pg_ctl pg_isready psql createdb pg_dump pg_restore; do
  cp "$PG_DEST/bin/$b" "/out/bin/$b"
  chmod 0755 "/out/bin/$b"
  patchelf --set-rpath '$ORIGIN/../lib' "/out/bin/$b"
done

cp -a "$PG_DEST/lib/libpq.so"* /out/lib/
for f in /out/lib/libpq.so*; do
  if [[ ! -L "$f" ]]; then
    chmod 0755 "$f"
    patchelf --set-rpath '$ORIGIN' "$f"
  fi
done

for so in "$PG_DEST/lib/postgresql/"*.so; do
  base="$(basename "$so")"
  cp "$so" "/out/lib/postgresql/$base"
  chmod 0755 "/out/lib/postgresql/$base"
  patchelf --set-rpath '$ORIGIN/..' "/out/lib/postgresql/$base"
done

cp -R "$PG_DEST/share/postgresql" /out/share/postgresql

strip --strip-unneeded \
  /out/bin/* \
  /out/lib/libpq.so.* \
  /out/lib/postgresql/*.so

# Verify zero unresolved shared libraries or hardcoded /pg paths
for elf in /out/bin/* /out/lib/libpq.so.* /out/lib/postgresql/*.so; do
  if [[ -L "$elf" ]]; then
    continue
  fi
  ldd_out="$(ldd "$elf" 2>&1 || true)"
  if echo "$ldd_out" | grep -E 'not found|/pg/' >/dev/null; then
    echo "Error: invalid shared library linkage in $elf:" >&2
    echo "$ldd_out" >&2
    exit 1
  fi
done

# Ensure clean permissions across all staged files/directories
find /out -type d -exec chmod 0755 {} +
find /out/share -type f -exec chmod 0644 {} +
chown -R "${HOST_UID}:${HOST_GID}" /out 2>/dev/null || true
echo "    [docker] Linux PostgreSQL ${PG_VERSION} verified cleanly."
DOCKER_EOF

  if [[ ! -x "$pg_out/bin/postgres" ]]; then
    echo "Error: PostgreSQL staging failed for Linux ($linux_arch): missing $pg_out/bin/postgres" >&2
    exit 1
  fi
}

echo "1/5 Preparing standalone Linux PostgreSQL ${PG_VERSION} runtimes..."
for arch in "${TARGET_ARCHES[@]}"; do
  build_pg_linux "$arch"
done

# ------------------------------------------------------------------------------
# 2. Build BitMagnet binaries for Linux (CGO_ENABLED=0)
# ------------------------------------------------------------------------------
echo "2/5 Building Linux BitMagnet binaries..."
BITMAGNET_REV="$(git -C "$BITMAGNET_SRC" rev-parse HEAD 2>/dev/null || echo "unknown")"
GIT_TAG="$(git -C "$BITMAGNET_SRC" describe --tags --always --dirty 2>/dev/null || echo "dev")"

for arch in "${TARGET_ARCHES[@]}"; do
  go_arch="$arch"
  [[ "$arch" == "x86_64" ]] && go_arch="amd64"
  bm_out="$BUILD_DIR/bitmagnet-linux-${arch}"
  bm_stamp="$BUILD_DIR/.bitmagnet-rev-linux-${arch}"
  cached_rev=""
  if [[ -f "$bm_stamp" ]]; then
    cached_rev="$(cat "$bm_stamp")"
  fi
  if [[ -x "$bm_out" ]] && [[ "$cached_rev" == "$BITMAGNET_REV" ]]; then
    echo "  -> Reusing cached $bm_out ($BITMAGNET_REV)"
  else
    echo "  -> Building bitmagnet ($arch -> linux/$go_arch)..."
    (
      cd "$BITMAGNET_SRC"
      CGO_ENABLED=0 GOOS=linux GOARCH="$go_arch" go build -mod=readonly \
        -ldflags "-s -w -X github.com/bitmagnet-io/bitmagnet/internal/version.GitTag=$GIT_TAG" \
        -o "$bm_out" .
    )
    chmod 0755 "$bm_out"
    printf '%s\n' "$BITMAGNET_REV" > "$bm_stamp"
  fi
done

# ------------------------------------------------------------------------------
# 3. Render 256x256 PNG application icon
# ------------------------------------------------------------------------------
echo "3/5 Generating Linux application icon..."
(
  cd "$TRAY_DIR"
  go run -mod=readonly ./cmd/genicon \
    -png "$BUILD_DIR/bitmagnetbar-256.png" \
    -png-size 256
)

# ------------------------------------------------------------------------------
# 4. Build pure-Go BitMagnetBar tray apps & stage portable directories
# ------------------------------------------------------------------------------
echo "4/5 Building BitMagnetBar tray apps..."
for arch in "${TARGET_ARCHES[@]}"; do
  go_arch="$arch"
  [[ "$arch" == "x86_64" ]] && go_arch="amd64"

  stage_root="$BUILD_DIR/stage-linux-${arch}"
  app_dir="$stage_root/BitMagnetBar"
  rm -rf "$stage_root"
  mkdir -p "$app_dir/bin" "$app_dir/postgres"

  echo "  -> Compiling BitMagnetBar ($arch -> linux/$go_arch)..."
  (
    cd "$TRAY_DIR"
    CGO_ENABLED=0 GOOS=linux GOARCH="$go_arch" go build -mod=readonly \
      -ldflags "-s -w" \
      -o "$app_dir/BitMagnetBar" ./cmd/bitmagnetbar
  )
  chmod 0755 "$app_dir/BitMagnetBar"

  cp "$BUILD_DIR/bitmagnet-linux-${arch}" "$app_dir/bin/bitmagnet"
  chmod 0755 "$app_dir/bin/bitmagnet"

  cp -RP "$BUILD_DIR/postgres-linux-${arch}/bin" "$app_dir/postgres/bin"
  cp -RP "$BUILD_DIR/postgres-linux-${arch}/lib" "$app_dir/postgres/lib"
  cp -RP "$BUILD_DIR/postgres-linux-${arch}/share" "$app_dir/postgres/share"
  cp "$ROOT_DIR/packaging/linux/bitmagnetbar.desktop" "$app_dir/bitmagnetbar.desktop"
  cp "$BUILD_DIR/bitmagnetbar-256.png" "$app_dir/bitmagnetbar.png"
  cp "$ROOT_DIR/LICENSE" "$app_dir/LICENSE"
  cp "$ROOT_DIR/THIRD_PARTY_NOTICES.md" "$app_dir/THIRD_PARTY_NOTICES.md"
  cp "$ROOT_DIR/README.md" "$app_dir/README.md"
done

# ------------------------------------------------------------------------------
# 5. Package portable .tar.gz archives, .AppImage bundles, and .sha256 checksums
# ------------------------------------------------------------------------------
echo "5/5 Packaging Linux release artifacts..."
create_tar_gz() {
  local src_parent="$1"
  local folder_name="$2"
  local dest_tar="$3"
  if [[ "$(uname -s)" == "Darwin" ]]; then
    COPYFILE_DISABLE=1 tar --no-xattrs -C "$src_parent" -czf "$dest_tar" "$folder_name"
  else
    tar -C "$src_parent" -czf "$dest_tar" "$folder_name"
  fi
}

for arch in "${TARGET_ARCHES[@]}"; do
  stage_root="$BUILD_DIR/stage-linux-${arch}"
  app_dir="$stage_root/BitMagnetBar"

  tar_name="BitMagnetBar-linux-${arch}.tar.gz"
  tar_path="$DIST_DIR/$tar_name"
  rm -f "$tar_path" "${tar_path}.sha256"
  echo "  -> Creating $tar_name..."
  create_tar_gz "$stage_root" "BitMagnetBar" "$tar_path"
  write_sha256_file "$DIST_DIR" "$tar_name"

  if [[ "$BUILD_APPIMAGE" -eq 1 ]]; then
    ensure_linux_builder_image "$HOST_LINUX_ARCH"
    host_builder_img="$(builder_image_for_arch "$HOST_LINUX_ARCH")"
    host_docker_platform="$(docker_platform_for_arch "$HOST_LINUX_ARCH")"

    ai_arch="$arch"
    [[ "$arch" == "arm64" ]] && ai_arch="aarch64"

    appdir="$BUILD_DIR/AppDir-${arch}"
    rm -rf "$appdir"
    mkdir -p \
      "$appdir/usr/bin" \
      "$appdir/usr/postgres" \
      "$appdir/usr/share/applications" \
      "$appdir/usr/share/icons/hicolor/256x256/apps"

    cp "$ROOT_DIR/packaging/linux/AppRun" "$appdir/AppRun"
    chmod 0755 "$appdir/AppRun"
    cp "$ROOT_DIR/packaging/linux/bitmagnetbar.desktop" "$appdir/bitmagnetbar.desktop"
    cp "$ROOT_DIR/packaging/linux/bitmagnetbar.desktop" "$appdir/usr/share/applications/bitmagnetbar.desktop"
    cp "$BUILD_DIR/bitmagnetbar-256.png" "$appdir/bitmagnetbar.png"
    cp "$BUILD_DIR/bitmagnetbar-256.png" "$appdir/usr/share/icons/hicolor/256x256/apps/bitmagnetbar.png"
    ln -sf "bitmagnetbar.png" "$appdir/.DirIcon"

    cp "$app_dir/BitMagnetBar" "$appdir/usr/bin/BitMagnetBar"
    chmod 0755 "$appdir/usr/bin/BitMagnetBar"
    cp "$app_dir/bin/bitmagnet" "$appdir/usr/bin/bitmagnet"
    chmod 0755 "$appdir/usr/bin/bitmagnet"
    cp -RP "$app_dir/postgres/bin" "$appdir/usr/postgres/bin"
    cp -RP "$app_dir/postgres/lib" "$appdir/usr/postgres/lib"
    cp -RP "$app_dir/postgres/share" "$appdir/usr/postgres/share"
    cp "$ROOT_DIR/LICENSE" "$appdir/LICENSE"
    cp "$ROOT_DIR/THIRD_PARTY_NOTICES.md" "$appdir/THIRD_PARTY_NOTICES.md"

    ai_name="BitMagnetBar-linux-${ai_arch}.AppImage"
    ai_path="$DIST_DIR/$ai_name"
    rm -f "$ai_path" "${ai_path}.sha256"

    echo "  -> Creating $ai_name with appimagetool ($HOST_AI_ARCH host tool)..."
    docker run --rm -i \
      --platform "$host_docker_platform" \
      -e ARCH="$ai_arch" \
      -e VERSION="$APP_VERSION" \
      -e HOST_AI_ARCH="$HOST_AI_ARCH" \
      -e AI_ARCH="$ai_arch" \
      -e AI_NAME="$ai_name" \
      -e APPIMAGE_EXTRACT_AND_RUN=1 \
      -e HOST_UID="$(id -u)" \
      -e HOST_GID="$(id -g)" \
      -v "$appdir:/AppDir" \
      -v "$VENDOR_DIR:/vendor:ro" \
      -v "$DIST_DIR:/dist" \
      "$host_builder_img" \
      bash -s <<'DOCKER_EOF'
set -euo pipefail
desktop-file-validate /AppDir/bitmagnetbar.desktop
"/vendor/appimagetool-${HOST_AI_ARCH}.AppImage" \
  --appimage-extract-and-run \
  --runtime-file "/vendor/runtime-${AI_ARCH}" \
  --no-appstream \
  /AppDir \
  "/dist/${AI_NAME}"
chmod 0755 "/dist/${AI_NAME}"
chown "${HOST_UID}:${HOST_GID}" "/dist/${AI_NAME}" 2>/dev/null || true
DOCKER_EOF
    if [[ ! -x "$ai_path" ]]; then
      echo "Error: AppImage creation failed: missing $ai_path" >&2
      exit 1
    fi
    write_sha256_file "$DIST_DIR" "$ai_name"
  fi
done

echo "Done! Built Linux artifacts in $DIST_DIR:"
ls -lh "$DIST_DIR"/BitMagnetBar-* 2>/dev/null || true
