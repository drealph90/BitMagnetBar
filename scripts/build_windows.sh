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

APP_VERSION="${APP_VERSION:-1.1.0}"
ARCH_MODE="all"
CLEAN_BUILD=0
BUILD_INSTALLER=1

usage() {
  cat <<'EOF'
Usage: ./scripts/build_windows.sh [options]

Builds self-contained Windows (x64 and/or arm64) BitMagnetBar portable .zip
archives and NSIS Setup.exe installers with bundled PostgreSQL 16.16 and
bitmagnet (CGO_ENABLED=0).

Options:
  --arch <x64|arm64|all>  Target architecture (default: all)
  --clean                 Remove cached Windows/PG build artifacts before building
  --no-installer          Skip building NSIS Setup.exe installers (zip only)
  --version <ver>         Override application version (default: 1.1.0)
  -h, --help              Show this help message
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
    --no-installer)
      BUILD_INSTALLER=0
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
  x64|amd64)
    TARGET_ARCHES=("x64")
    ;;
  arm64|aarch64)
    TARGET_ARCHES=("arm64")
    ;;
  all)
    TARGET_ARCHES=("x64" "arm64")
    ;;
  *)
    echo "Error: unsupported --arch '$ARCH_MODE' (expected x64, arm64, or all)" >&2
    exit 1
    ;;
esac

parse_version_quad() {
  local raw="${1%%[-+]*}"
  local p1=0 p2=0 p3=0 p4=0
  IFS='.' read -r p1 p2 p3 p4 <<< "$raw"
  p1="${p1:-0}"; p2="${p2:-0}"; p3="${p3:-0}"; p4="${p4:-0}"
  [[ "$p1" =~ ^[0-9]+$ ]] || p1=0
  [[ "$p2" =~ ^[0-9]+$ ]] || p2=0
  [[ "$p3" =~ ^[0-9]+$ ]] || p3=0
  [[ "$p4" =~ ^[0-9]+$ ]] || p4=0
  printf '%s.%s.%s.%s\n' "$p1" "$p2" "$p3" "$p4"
}

APP_VERSION_QUAD="$(parse_version_quad "$APP_VERSION")"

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

for tool in go git curl tar zip; do
  require_cmd "$tool"
done
if ! command -v sha256sum >/dev/null 2>&1 && ! command -v shasum >/dev/null 2>&1; then
  echo "Error: required tool 'sha256sum' or 'shasum' not found in PATH." >&2
  exit 1
fi
if [[ "$BUILD_INSTALLER" -eq 1 ]]; then
  require_cmd makensis
fi

HOST_UNAME_M="$(uname -m)"
case "$HOST_UNAME_M" in
  arm64|aarch64)
    HOST_DOCKER_PLATFORM="linux/arm64"
    HOST_DOCKER_TAG="arm64"
    ;;
  x86_64|amd64)
    HOST_DOCKER_PLATFORM="linux/amd64"
    HOST_DOCKER_TAG="amd64"
    ;;
  *)
    HOST_DOCKER_PLATFORM="linux/amd64"
    HOST_DOCKER_TAG="amd64"
    ;;
esac

LLVM_MINGW_IMG="bmb-llvm-mingw:${HOST_DOCKER_TAG}"

ensure_llvm_mingw_image() {
  require_cmd docker
  if docker image inspect "$LLVM_MINGW_IMG" >/dev/null 2>&1; then
    return
  fi
  if docker image inspect mstorsjo/llvm-mingw:latest >/dev/null 2>&1; then
    local existing_arch
    existing_arch="$(docker image inspect --format '{{.Architecture}}' mstorsjo/llvm-mingw:latest 2>/dev/null || true)"
    if [[ "$existing_arch" == "$HOST_DOCKER_TAG" ]]; then
      docker tag mstorsjo/llvm-mingw:latest "$LLVM_MINGW_IMG"
      return
    fi
  fi
  echo "  -> Pulling mstorsjo/llvm-mingw:latest ($HOST_DOCKER_PLATFORM)..."
  docker pull --platform "$HOST_DOCKER_PLATFORM" mstorsjo/llvm-mingw:latest >/dev/null
  docker tag mstorsjo/llvm-mingw:latest "$LLVM_MINGW_IMG"
}

if [[ "$CLEAN_BUILD" -eq 1 ]]; then
  echo "Cleaning cached Windows build artifacts..."
  for arch in "${TARGET_ARCHES[@]}"; do
    rm -rf "$BUILD_DIR/postgres-win-${arch}" "$BUILD_DIR/stage-win-${arch}" "$BUILD_DIR/bitmagnet-win-${arch}.exe" "$BUILD_DIR/.bitmagnet-rev-win-${arch}"
  done
  rm -rf "$BUILD_DIR/AppIcon.ico"
fi

mkdir -p "$BUILD_DIR" "$VENDOR_DIR" "$DIST_DIR" "$OBJ_DIR/gocache"
export GOCACHE="$OBJ_DIR/gocache"

cleanup_syso() {
  rm -f "$TRAY_DIR/cmd/bitmagnetbar"/rsrc_windows_*.syso
}
trap cleanup_syso EXIT

# ------------------------------------------------------------------------------
# 0. Ensure vendored upstream sources exist and match expected checksums
# ------------------------------------------------------------------------------
echo "0/5 Checking vendored dependencies (Windows: ${TARGET_ARCHES[*]})..."
if [[ ! -f "$PG_TARBALL" ]]; then
  echo "  -> Downloading PostgreSQL ${PG_VERSION} source tarball..."
  tmp_pg_tar="${PG_TARBALL}.tmp.$$"
  curl -fsSL "$PG_URL" -o "$tmp_pg_tar"
  mv "$tmp_pg_tar" "$PG_TARBALL"
fi

actual_pg_sha="$(file_sha256 "$PG_TARBALL")"
if [[ "$actual_pg_sha" != "$PG_SHA256" ]]; then
  echo "Error: SHA-256 mismatch for $PG_TARBALL" >&2
  echo "  expected: $PG_SHA256" >&2
  echo "  actual:   $actual_pg_sha" >&2
  exit 1
fi

if [[ ! -f "$BITMAGNET_SRC/go.mod" ]]; then
  echo "  -> Cloning bitmagnet (${BITMAGNET_REF})..."
  rm -rf "$BITMAGNET_SRC"
  git clone --depth 1 --branch "$BITMAGNET_REF" "$BITMAGNET_REPO" "$BITMAGNET_SRC"
fi

# ------------------------------------------------------------------------------
# 1. Cross-compile standalone Windows PostgreSQL 16.16 via llvm-mingw
# ------------------------------------------------------------------------------
build_pg_windows() {
  local win_arch="$1"
  local pg_out="$BUILD_DIR/postgres-win-${win_arch}"

  if [[ -f "$pg_out/bin/postgres.exe" ]] && \
     [[ -f "$pg_out/bin/libpq.dll" ]] && \
     [[ -f "$pg_out/lib/libpq.dll" ]] && \
     [[ -f "$pg_out/lib/postgresql/pg_trgm.dll" ]] && \
     [[ -f "$pg_out/lib/postgresql/btree_gin.dll" ]] && \
     [[ -f "$pg_out/share/postgresql/postgres.bki" ]]; then
    echo "  -> Reusing cached Windows PostgreSQL runtime ($win_arch): $pg_out"
    return
  fi

  ensure_llvm_mingw_image

  local triple
  case "$win_arch" in
    x64)   triple="x86_64-w64-mingw32" ;;
    arm64) triple="aarch64-w64-mingw32" ;;
    *)
      echo "Error: unknown Windows arch '$win_arch'" >&2
      exit 1
      ;;
  esac

  echo "  -> Cross-compiling PostgreSQL ${PG_VERSION} for Windows ($win_arch / $triple)..."
  rm -rf "$pg_out"
  mkdir -p "$pg_out"

  docker run --rm -i \
    --platform "$HOST_DOCKER_PLATFORM" \
    -e PG_VERSION="$PG_VERSION" \
    -e TARGET_TRIPLE="$triple" \
    -e HOST_UID="$(id -u)" \
    -e HOST_GID="$(id -g)" \
    -v "$VENDOR_DIR:/vendor:ro" \
    -v "$pg_out:/out" \
    "$LLVM_MINGW_IMG" \
    bash -s <<'DOCKER_EOF'
set -euo pipefail

rm -rf /tmp/pgwork
mkdir -p /tmp/pgwork/src /tmp/pgwork/build /tmp/pgwork/dest
tar -xjf "/vendor/postgresql-${PG_VERSION}.tar.bz2" -C /tmp/pgwork/src --strip-components=1

# Clang + mingw-w64 compatibility patches for PostgreSQL 16.16:
# 1) Clang errors on GCC-specific __builtin_setjmp signature inside mingw64 guard.
# 2) lld rejects @0 ordinals in unused pgevent/exports.txt.
python3 - <<'PY_PATCH'
from pathlib import Path

c_h = Path("/tmp/pgwork/src/src/include/c.h")
text = c_h.read_text()
old = "#ifdef __MINGW64__"
new = "#if defined(__MINGW64__) && !defined(__clang__)"
if old not in text:
    raise SystemExit("Expected '#ifdef __MINGW64__' not found in src/include/c.h")
c_h.write_text(text.replace(old, new, 1))

exports = Path("/tmp/pgwork/src/src/bin/pgevent/exports.txt")
if exports.exists():
    exp_text = exports.read_text()
    exp_text = exp_text.replace("DllUnregisterServer@0", "DllUnregisterServer")
    exp_text = exp_text.replace("DllRegisterServer@0", "DllRegisterServer")
    exports.write_text(exp_text)
PY_PATCH

BUILD_TRIPLE="$(sh /tmp/pgwork/src/config/config.guess)"
cd /tmp/pgwork/build

CC="${TARGET_TRIPLE}-clang" \
AR="${TARGET_TRIPLE}-ar" \
RANLIB="${TARGET_TRIPLE}-ranlib" \
WINDRES="${TARGET_TRIPLE}-windres" \
DLLTOOL="${TARGET_TRIPLE}-dlltool" \
CFLAGS="-O2" \
/tmp/pgwork/src/configure \
  --host="$TARGET_TRIPLE" \
  --build="$BUILD_TRIPLE" \
  --prefix=/pg \
  --without-icu \
  --without-readline \
  --without-zlib \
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

for b in postgres.exe initdb.exe pg_ctl.exe pg_isready.exe psql.exe createdb.exe pg_dump.exe pg_restore.exe; do
  cp "$PG_DEST/bin/$b" "/out/bin/$b"
done

cp "$PG_DEST/lib/libpq.dll" /out/bin/libpq.dll
cp "$PG_DEST/lib/libpq.dll" /out/lib/libpq.dll

for dll in "$PG_DEST/lib/postgresql/"*.dll; do
  base="$(basename "$dll")"
  if [[ "$base" == "pgevent.dll" ]]; then
    continue
  fi
  cp "$dll" "/out/lib/postgresql/$base"
done

cp -R "$PG_DEST/share/postgresql" /out/share/postgresql

"${TARGET_TRIPLE}-strip" --strip-unneeded \
  /out/bin/*.exe \
  /out/bin/libpq.dll \
  /out/lib/libpq.dll \
  /out/lib/postgresql/*.dll

# Verify postgres.exe still exports backend symbols needed by extensions (avoid grep -q + pipefail SIGPIPE)
llvm-readobj --coff-exports /out/bin/postgres.exe | grep "Name: MemoryContextAlloc" >/dev/null

# Verify zero non-Windows DLL dependencies outside LIBPQ.dll and postgres.exe
while IFS= read -r pe; do
  while IFS= read -r dll_line; do
    dll_name="$(echo "$dll_line" | awk '{print $NF}')"
    upper="$(echo "$dll_name" | tr '[:lower:]' '[:upper:]')"
    case "$upper" in
      API-MS-WIN-CRT-*|KERNEL32.DLL|USER32.DLL|ADVAPI32.DLL|WS2_32.DLL|SECUR32.DLL|SHELL32.DLL|CRYPT32.DLL|BCRYPT.DLL|NTDLL.DLL|SHLWAPI.DLL|NETAPI32.DLL|IPHLPAPI.DLL|USERENV.DLL|LIBPQ.DLL|POSTGRES.EXE)
        ;;
      *)
        echo "Error: unexpected external DLL dependency '$dll_name' in $pe" >&2
        exit 1
        ;;
    esac
  done < <(llvm-objdump -p "$pe" | grep "DLL Name:" || true)
done < <(find /out/bin /out/lib -maxdepth 2 -type f \( -name '*.exe' -o -name '*.dll' \) | sort)

chmod -R a+rX /out
chown -R "${HOST_UID}:${HOST_GID}" /out 2>/dev/null || true
echo "    [docker] PostgreSQL ${PG_VERSION} ($TARGET_TRIPLE) verified cleanly."
DOCKER_EOF

  if [[ ! -f "$pg_out/bin/postgres.exe" ]]; then
    echo "Error: PostgreSQL staging failed for Windows ($win_arch): missing $pg_out/bin/postgres.exe" >&2
    exit 1
  fi
}

echo "1/5 Preparing standalone Windows PostgreSQL ${PG_VERSION} runtimes..."
for arch in "${TARGET_ARCHES[@]}"; do
  build_pg_windows "$arch"
done

# ------------------------------------------------------------------------------
# 2. Cross-compile BitMagnet binaries for Windows (CGO_ENABLED=0)
# ------------------------------------------------------------------------------
echo "2/5 Building Windows BitMagnet binaries..."
BITMAGNET_REV="$(git -C "$BITMAGNET_SRC" rev-parse HEAD 2>/dev/null || echo "unknown")"
GIT_TAG="$(git -C "$BITMAGNET_SRC" describe --tags --always --dirty 2>/dev/null || echo "dev")"
CACHED_WIN_REV=""
for arch in "${TARGET_ARCHES[@]}"; do
  go_arch="$arch"
  [[ "$arch" == "x64" ]] && go_arch="amd64"
  bm_out="$BUILD_DIR/bitmagnet-win-${arch}.exe"
  bm_stamp="$BUILD_DIR/.bitmagnet-rev-win-${arch}"
  CACHED_WIN_REV=""
  if [[ -f "$bm_stamp" ]]; then
    CACHED_WIN_REV="$(cat "$bm_stamp")"
  fi
  if [[ -f "$bm_out" ]] && [[ "$CACHED_WIN_REV" == "$BITMAGNET_REV" ]]; then
    echo "  -> Reusing cached $bm_out ($BITMAGNET_REV)"
  else
    echo "  -> Building bitmagnet ($arch -> windows/$go_arch)..."
    (
      cd "$BITMAGNET_SRC"
      CGO_ENABLED=0 GOOS=windows GOARCH="$go_arch" go build -mod=readonly \
        -ldflags "-s -w -X github.com/bitmagnet-io/bitmagnet/internal/version.GitTag=$GIT_TAG" \
        -o "$bm_out" .
    )
    printf '%s\n' "$BITMAGNET_REV" > "$bm_stamp"
  fi
done

# ------------------------------------------------------------------------------
# 3. Generate Windows AppIcon.ico and COFF resource (.syso) objects
# ------------------------------------------------------------------------------
echo "3/5 Generating Windows icons and COFF resources..."
(
  cd "$TRAY_DIR"
  go run -mod=readonly ./cmd/genicon \
    -ico "$BUILD_DIR/AppIcon.ico" \
    -syso-dir "$TRAY_DIR/cmd/bitmagnetbar" \
    -syso-arches "amd64,arm64" \
    -version "$APP_VERSION_QUAD"
)

# ------------------------------------------------------------------------------
# 4. Build pure-Go BitMagnetBar.exe tray apps & stage portable directories
# ------------------------------------------------------------------------------
echo "4/5 Building BitMagnetBar.exe tray apps..."
for arch in "${TARGET_ARCHES[@]}"; do
  go_arch="$arch"
  [[ "$arch" == "x64" ]] && go_arch="amd64"

  stage_root="$BUILD_DIR/stage-win-${arch}"
  app_dir="$stage_root/BitMagnetBar"
  rm -rf "$stage_root"
  mkdir -p "$app_dir/bin" "$app_dir/postgres"

  echo "  -> Compiling BitMagnetBar.exe ($arch -> windows/$go_arch)..."
  (
    cd "$TRAY_DIR"
    CGO_ENABLED=0 GOOS=windows GOARCH="$go_arch" go build -mod=readonly \
      -ldflags "-H windowsgui -s -w" \
      -o "$app_dir/BitMagnetBar.exe" ./cmd/bitmagnetbar
  )

  cp "$BUILD_DIR/bitmagnet-win-${arch}.exe" "$app_dir/bin/bitmagnet.exe"
  cp -RP "$BUILD_DIR/postgres-win-${arch}/bin" "$app_dir/postgres/bin"
  cp -RP "$BUILD_DIR/postgres-win-${arch}/lib" "$app_dir/postgres/lib"
  cp -RP "$BUILD_DIR/postgres-win-${arch}/share" "$app_dir/postgres/share"
  cp "$ROOT_DIR/LICENSE" "$app_dir/LICENSE"
  cp "$ROOT_DIR/THIRD_PARTY_NOTICES.md" "$app_dir/THIRD_PARTY_NOTICES.md"
  cp "$ROOT_DIR/README.md" "$app_dir/README.md"
done

cleanup_syso

# ------------------------------------------------------------------------------
# 5. Package portable .zip archives, NSIS installers, and .sha256 checksums
# ------------------------------------------------------------------------------
echo "5/5 Packaging Windows release artifacts..."
for arch in "${TARGET_ARCHES[@]}"; do
  stage_root="$BUILD_DIR/stage-win-${arch}"
  app_dir="$stage_root/BitMagnetBar"

  zip_name="BitMagnetBar-windows-${arch}.zip"
  zip_path="$DIST_DIR/$zip_name"
  rm -f "$zip_path" "${zip_path}.sha256"
  echo "  -> Creating $zip_name..."
  (
    cd "$stage_root"
    zip -r -q "$zip_path" BitMagnetBar
  )
  write_sha256_file "$DIST_DIR" "$zip_name"

  if [[ "$BUILD_INSTALLER" -eq 1 ]]; then
    exe_name="BitMagnetBar-Setup-${arch}.exe"
    exe_path="$DIST_DIR/$exe_name"
    rm -f "$exe_path" "${exe_path}.sha256"
    echo "  -> Creating $exe_name with makensis..."
    makensis -WX -V2 \
      -DSTAGING_DIR="$app_dir" \
      -DOUTFILE="$exe_path" \
      -DICON_FILE="$BUILD_DIR/AppIcon.ico" \
      -DLICENSE_FILE="$ROOT_DIR/LICENSE" \
      -DAPP_VERSION="$APP_VERSION" \
      -DAPP_VERSION_QUAD="$APP_VERSION_QUAD" \
      -DTARGET_ARCH="$arch" \
      "$ROOT_DIR/packaging/windows/installer.nsi"
    write_sha256_file "$DIST_DIR" "$exe_name"
  fi
done

echo "Done! Built Windows artifacts in $DIST_DIR:"
ls -lh "$DIST_DIR"/BitMagnetBar-* 2>/dev/null || true
