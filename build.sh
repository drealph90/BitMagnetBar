#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_OUT="$ROOT_DIR/BitMagnetBar.app"
BUILD_DIR="$ROOT_DIR/build"
VENDOR_DIR="$ROOT_DIR/vendor"
OBJ_DIR="$BUILD_DIR/obj"

PG_VERSION="16.16"
PG_URL="https://ftp.postgresql.org/pub/source/v${PG_VERSION}/postgresql-${PG_VERSION}.tar.bz2"
PG_SHA256="9d5cd8633043b75740d5d59749c6b7365e6aeb53c47098b1a5e80bb18f87881a"
PG_TARBALL="$VENDOR_DIR/postgresql-${PG_VERSION}.tar.bz2"
PG_UNIVERSAL="$BUILD_DIR/postgres-universal"

BITMAGNET_REPO="https://github.com/bitmagnet-io/bitmagnet.git"
BITMAGNET_REF="${BITMAGNET_REF:-v0.10.1-beta.1}"
BITMAGNET_SRC="$VENDOR_DIR/bitmagnet"
BITMAGNET_UNIVERSAL="$BUILD_DIR/bitmagnet-universal"
BITMAGNET_REV_STAMP="$BUILD_DIR/.bitmagnet-rev"

CLEAN_BUILD=0
for arg in "$@"; do
  case "$arg" in
    --clean)
      CLEAN_BUILD=1
      ;;
    -h|--help)
      cat <<'EOF'
Usage: ./build.sh [--clean]

Builds a self-contained universal (arm64 + x86_64) BitMagnetBar.app bundle.
Missing vendored dependencies (PostgreSQL 16.16 and bitmagnet) are automatically
downloaded into ./vendor and verified before building.

Options:
  --clean    Remove cached build artifacts in ./build before building
  -h, --help Show this help message
EOF
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 1
      ;;
  esac
done

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Error: required tool '$1' not found in PATH." >&2
    exit 1
  fi
}

for tool in swiftc clang make lipo codesign otool install_name_tool plutil go git curl shasum tar; do
  require_cmd "$tool"
done

if [[ "$CLEAN_BUILD" -eq 1 ]]; then
  echo "Cleaning previous build cache..."
  rm -rf "$BUILD_DIR"
fi

mkdir -p "$BUILD_DIR" "$VENDOR_DIR" "$OBJ_DIR/ModuleCache" "$OBJ_DIR/gocache"
export CLANG_MODULE_CACHE_PATH="$OBJ_DIR/ModuleCache"
export GOCACHE="$OBJ_DIR/gocache"

# ------------------------------------------------------------------------------
# 0. Ensure vendored upstream sources exist and match expected checksums
# ------------------------------------------------------------------------------
echo "0/5 Checking vendored dependencies..."
if [[ ! -f "$PG_TARBALL" ]]; then
  echo "  -> Downloading PostgreSQL ${PG_VERSION} source tarball..."
  tmp_pg_tar="${PG_TARBALL}.tmp.$$"
  trap 'rm -f "$tmp_pg_tar"' EXIT
  curl -fsSL "$PG_URL" -o "$tmp_pg_tar"
  mv "$tmp_pg_tar" "$PG_TARBALL"
  trap - EXIT
fi

actual_pg_sha="$(shasum -a 256 "$PG_TARBALL" | awk '{print $1}')"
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
# 1. Build universal standalone PostgreSQL 16.16 (arm64 + x86_64, minos 13.0)
# ------------------------------------------------------------------------------
build_pg_arch() {
  local arch="$1"
  local build_triple="$2"
  local tmp_root="$3"
  local bdir="$tmp_root/build-$arch"
  local sdir="$tmp_root/stage-$arch"

  mkdir -p "$bdir" "$sdir"
  echo "  -> Configuring PostgreSQL ${PG_VERSION} ($arch)..."
  (
    cd "$bdir"
    env PATH=/usr/bin:/bin:/usr/sbin:/sbin \
      MACOSX_DEPLOYMENT_TARGET=13.0 \
      CC="clang -arch $arch -mmacosx-version-min=13.0" \
      CFLAGS="-O2" \
      LDFLAGS="-arch $arch -mmacosx-version-min=13.0" \
      ../src/configure \
      --build="$build_triple" \
      --prefix=/pg \
      --without-icu \
      --without-readline \
      --with-zlib \
      --disable-nls >/dev/null
    echo "  -> Compiling PostgreSQL ${PG_VERSION} ($arch)..."
    env PATH=/usr/bin:/bin:/usr/sbin:/sbin MACOSX_DEPLOYMENT_TARGET=13.0 make -j"$(sysctl -n hw.ncpu)" >/dev/null
    env PATH=/usr/bin:/bin:/usr/sbin:/sbin MACOSX_DEPLOYMENT_TARGET=13.0 make -C contrib/pg_trgm -j"$(sysctl -n hw.ncpu)" >/dev/null
    env PATH=/usr/bin:/bin:/usr/sbin:/sbin MACOSX_DEPLOYMENT_TARGET=13.0 make -C contrib/btree_gin -j"$(sysctl -n hw.ncpu)" >/dev/null
    env PATH=/usr/bin:/bin:/usr/sbin:/sbin make install DESTDIR="$sdir" >/dev/null
    env PATH=/usr/bin:/bin:/usr/sbin:/sbin make -C contrib/pg_trgm install DESTDIR="$sdir" >/dev/null
    env PATH=/usr/bin:/bin:/usr/sbin:/sbin make -C contrib/btree_gin install DESTDIR="$sdir" >/dev/null
  )
}

assemble_universal_postgres() {
  local arm_stage="$1/pg"
  local x86_stage="$2/pg"

  echo "  -> Merging universal PostgreSQL runtime into $PG_UNIVERSAL..."
  rm -rf "$PG_UNIVERSAL"
  mkdir -p "$PG_UNIVERSAL/bin" "$PG_UNIVERSAL/lib/postgresql" "$PG_UNIVERSAL/share"

  local bins=(postgres initdb pg_ctl pg_isready psql createdb pg_dump pg_restore)
  for b in "${bins[@]}"; do
    lipo -create "$arm_stage/bin/$b" "$x86_stage/bin/$b" -output "$PG_UNIVERSAL/bin/$b"
    chmod 0755 "$PG_UNIVERSAL/bin/$b"
    if otool -L "$PG_UNIVERSAL/bin/$b" | grep -q "/pg/lib/libpq.5.dylib"; then
      install_name_tool -change /pg/lib/libpq.5.dylib "@executable_path/../lib/libpq.5.dylib" "$PG_UNIVERSAL/bin/$b"
    fi
  done

  lipo -create "$arm_stage/lib/libpq.5.dylib" "$x86_stage/lib/libpq.5.dylib" -output "$PG_UNIVERSAL/lib/libpq.5.dylib"
  chmod 0755 "$PG_UNIVERSAL/lib/libpq.5.dylib"
  install_name_tool -id "@rpath/libpq.5.dylib" "$PG_UNIVERSAL/lib/libpq.5.dylib"
  ln -sf "libpq.5.dylib" "$PG_UNIVERSAL/lib/libpq.dylib"

  local name
  for dylib in "$arm_stage/lib/postgresql/"*.dylib; do
    name="$(basename "$dylib")"
    lipo -create "$arm_stage/lib/postgresql/$name" "$x86_stage/lib/postgresql/$name" -output "$PG_UNIVERSAL/lib/postgresql/$name"
    chmod 0755 "$PG_UNIVERSAL/lib/postgresql/$name"
    if otool -L "$PG_UNIVERSAL/lib/postgresql/$name" | grep -q "/pg/lib/libpq.5.dylib"; then
      install_name_tool -change /pg/lib/libpq.5.dylib "@loader_path/../libpq.5.dylib" "$PG_UNIVERSAL/lib/postgresql/$name"
    fi
  done

  cp -R "$arm_stage/share/postgresql" "$PG_UNIVERSAL/share/postgresql"
}

echo "1/5 Preparing standalone PostgreSQL ${PG_VERSION} runtime..."
if [[ ! -x "$PG_UNIVERSAL/bin/postgres" ]] || [[ ! -f "$PG_UNIVERSAL/lib/postgresql/pg_trgm.dylib" ]]; then
  if [[ -d "/tmp/bmb-pgbuild/stage-arm64/pg/bin" ]] && [[ -d "/tmp/bmb-pgbuild/stage-x86_64/pg/bin" ]]; then
    echo "  -> Using pre-staged arm64 & x86_64 PostgreSQL builds from /tmp/bmb-pgbuild..."
    assemble_universal_postgres "/tmp/bmb-pgbuild/stage-arm64" "/tmp/bmb-pgbuild/stage-x86_64"
  else
    TMP_PG_BUILD="/tmp/bmb-pgbuild-$$"
    trap 'rm -rf "$TMP_PG_BUILD"' EXIT
    mkdir -p "$TMP_PG_BUILD/src"
    tar -xjf "$PG_TARBALL" -C "$TMP_PG_BUILD/src" --strip-components=1
    build_pg_arch arm64 aarch64-apple-darwin "$TMP_PG_BUILD"
    build_pg_arch x86_64 x86_64-apple-darwin "$TMP_PG_BUILD"
    assemble_universal_postgres "$TMP_PG_BUILD/stage-arm64" "$TMP_PG_BUILD/stage-x86_64"
    rm -rf "$TMP_PG_BUILD"
    trap - EXIT
  fi
else
  echo "  -> Reusing cached $PG_UNIVERSAL"
fi

# ------------------------------------------------------------------------------
# 2. Build universal BitMagnet binary (arm64 + amd64)
# ------------------------------------------------------------------------------
echo "2/5 Building universal BitMagnet binary..."
BITMAGNET_REV="$(git -C "$BITMAGNET_SRC" rev-parse HEAD 2>/dev/null || echo "unknown")"
CACHED_REV=""
if [[ -f "$BITMAGNET_REV_STAMP" ]]; then
  CACHED_REV="$(cat "$BITMAGNET_REV_STAMP")"
fi

if [[ -x "$BITMAGNET_UNIVERSAL" ]] && [[ "$CACHED_REV" == "$BITMAGNET_REV" ]]; then
  echo "  -> Reusing cached $BITMAGNET_UNIVERSAL ($BITMAGNET_REV)"
else
  GIT_TAG="$(git -C "$BITMAGNET_SRC" describe --tags --always --dirty 2>/dev/null || echo "dev")"
  (
    cd "$BITMAGNET_SRC"
    CGO_ENABLED=0 GOOS=darwin GOARCH=arm64 go build -mod=readonly \
      -ldflags "-s -w -X github.com/bitmagnet-io/bitmagnet/internal/version.GitTag=$GIT_TAG" \
      -o "$BUILD_DIR/bitmagnet-arm64" .
    CGO_ENABLED=0 GOOS=darwin GOARCH=amd64 go build -mod=readonly \
      -ldflags "-s -w -X github.com/bitmagnet-io/bitmagnet/internal/version.GitTag=$GIT_TAG" \
      -o "$BUILD_DIR/bitmagnet-amd64" .
  )
  lipo -create "$BUILD_DIR/bitmagnet-arm64" "$BUILD_DIR/bitmagnet-amd64" -output "$BITMAGNET_UNIVERSAL"
  chmod 0755 "$BITMAGNET_UNIVERSAL"
  printf '%s\n' "$BITMAGNET_REV" > "$BITMAGNET_REV_STAMP"
fi

# ------------------------------------------------------------------------------
# 3. Generate AppIcon.icns
# ------------------------------------------------------------------------------
echo "3/5 Generating AppIcon.icns..."
HOST_ARCH="$(uname -m)"
swiftc -O -warnings-as-errors \
  -target "${HOST_ARCH}-apple-macosx13.0" \
  -module-cache-path "$OBJ_DIR/ModuleCache" \
  -Xcc -fmodules-cache-path="$OBJ_DIR/ModuleCache" \
  -framework AppKit \
  -framework CoreGraphics \
  "$ROOT_DIR/scripts/make_icon.swift" \
  -o "$OBJ_DIR/make_icon"

"$OBJ_DIR/make_icon" "$BUILD_DIR/AppIcon.icns"

# ------------------------------------------------------------------------------
# 4. Build universal BitMagnetBar Swift AppKit app
# ------------------------------------------------------------------------------
echo "4/5 Building universal BitMagnetBar.app..."
plutil -lint "$ROOT_DIR/app/Info.plist" >/dev/null

SWIFT_SOURCES=(
  "$ROOT_DIR/app/ServiceManager.swift"
  "$ROOT_DIR/app/StatusBarController.swift"
  "$ROOT_DIR/app/AppDelegate.swift"
  "$ROOT_DIR/app/main.swift"
)

swiftc -O -warnings-as-errors \
  -target arm64-apple-macosx13.0 \
  -module-cache-path "$OBJ_DIR/ModuleCache" \
  -Xcc -fmodules-cache-path="$OBJ_DIR/ModuleCache" \
  -framework AppKit \
  -framework Security \
  "${SWIFT_SOURCES[@]}" \
  -o "$OBJ_DIR/BitMagnetBar-arm64"

swiftc -O -warnings-as-errors \
  -target x86_64-apple-macosx13.0 \
  -module-cache-path "$OBJ_DIR/ModuleCache" \
  -Xcc -fmodules-cache-path="$OBJ_DIR/ModuleCache" \
  -framework AppKit \
  -framework Security \
  "${SWIFT_SOURCES[@]}" \
  -o "$OBJ_DIR/BitMagnetBar-x86_64"

rm -rf "$APP_OUT"
mkdir -p "$APP_OUT/Contents/MacOS" "$APP_OUT/Contents/Resources/bin" "$APP_OUT/Contents/Resources/postgres"
cp "$ROOT_DIR/app/Info.plist" "$APP_OUT/Contents/Info.plist"
cp "$BUILD_DIR/AppIcon.icns" "$APP_OUT/Contents/Resources/AppIcon.icns"

lipo -create "$OBJ_DIR/BitMagnetBar-arm64" "$OBJ_DIR/BitMagnetBar-x86_64" -output "$APP_OUT/Contents/MacOS/BitMagnetBar"
chmod 0755 "$APP_OUT/Contents/MacOS/BitMagnetBar"

cp "$BITMAGNET_UNIVERSAL" "$APP_OUT/Contents/Resources/bin/bitmagnet"
chmod 0755 "$APP_OUT/Contents/Resources/bin/bitmagnet"

cp -R "$PG_UNIVERSAL/bin" "$APP_OUT/Contents/Resources/postgres/bin"
cp -R "$PG_UNIVERSAL/lib" "$APP_OUT/Contents/Resources/postgres/lib"
cp -R "$PG_UNIVERSAL/share" "$APP_OUT/Contents/Resources/postgres/share"

# ------------------------------------------------------------------------------
# 5. Ad-hoc sign inside-out & verify self-containment
# ------------------------------------------------------------------------------
echo "5/5 Code-signing bundle & verifying self-containment..."
codesign --force --sign - "$APP_OUT/Contents/Resources/postgres/lib/libpq.5.dylib"
for dylib in "$APP_OUT/Contents/Resources/postgres/lib/postgresql/"*.dylib; do
  codesign --force --sign - "$dylib"
done
for bin in "$APP_OUT/Contents/Resources/postgres/bin/"*; do
  codesign --force --sign - "$bin"
done
codesign --force --sign - "$APP_OUT/Contents/Resources/bin/bitmagnet"
codesign --force --deep --sign - "$APP_OUT"

codesign --verify --deep --strict "$APP_OUT"

for mach in \
  "$APP_OUT/Contents/MacOS/BitMagnetBar" \
  "$APP_OUT/Contents/Resources/bin/bitmagnet" \
  "$APP_OUT/Contents/Resources/postgres/bin/"* \
  "$APP_OUT/Contents/Resources/postgres/lib/libpq.5.dylib" \
  "$APP_OUT/Contents/Resources/postgres/lib/postgresql/"*.dylib; do
  if otool -L "$mach" | grep -qE '/opt/homebrew|/usr/local|/pg/'; then
    echo "Error: non-portable library linkage detected in $mach:" >&2
    otool -L "$mach" >&2
    exit 1
  fi
done

echo "Done! Built self-contained app:"
echo "  $APP_OUT"
du -sh "$APP_OUT"
