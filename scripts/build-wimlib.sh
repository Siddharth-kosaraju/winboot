#!/bin/bash
# Builds a self-contained, universal (arm64 + x86_64) wimlib-imagex from the
# pinned source tarball in vendor/. Output: build/wimlib/wimlib-imagex
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION=1.14.5
SHA256=84221a3abd5b91228f15f8e6065c335a336237b5738197b75bf419eea561a194
TARBALL="$ROOT/vendor/wimlib-$VERSION.tar.gz"
OUT="$ROOT/build/wimlib"
MIN_MACOS=13.0

# Always check the source before running its configure script.
echo "$SHA256  $TARBALL" | shasum -a 256 -c - >/dev/null || {
  echo "error: $TARBALL is missing or does not match the pinned hash" >&2; exit 1; }

if [[ -x "$OUT/wimlib-imagex" ]] && [[ "$(lipo -archs "$OUT/wimlib-imagex")" == "x86_64 arm64" ]]; then
  echo "wimlib: already built"; exit 0
fi

rm -rf "$OUT"; mkdir -p "$OUT"
for ARCH in arm64 x86_64; do
  echo "wimlib: building $ARCH"
  SRC="$OUT/src-$ARCH"; mkdir -p "$SRC"
  tar xzf "$TARBALL" -C "$SRC" --strip-components 1
  HOST=$([[ $ARCH == arm64 ]] && echo aarch64-apple-darwin || echo x86_64-apple-darwin)
  FLAGS="-arch $ARCH -mmacosx-version-min=$MIN_MACOS"
  # PKG_CONFIG=true: configure insists on pkg-config, but with FUSE and NTFS-3G
  # disabled nothing is looked up through it.
  ( cd "$SRC" &&
    ./configure --host="$HOST" --disable-shared --enable-static \
      --without-fuse --without-ntfs-3g \
      CC=clang CFLAGS="-O2 $FLAGS" LDFLAGS="$FLAGS" PKG_CONFIG=/usr/bin/true &&
    make -j"$(sysctl -n hw.ncpu)" wimlib-imagex
  ) >"$OUT/build-$ARCH.log" 2>&1 || { tail -30 "$OUT/build-$ARCH.log" >&2; exit 1; }
done

lipo -create "$OUT/src-arm64/wimlib-imagex" "$OUT/src-x86_64/wimlib-imagex" -output "$OUT/wimlib-imagex"
strip -x "$OUT/wimlib-imagex"
# It must depend on nothing but macOS itself.
if otool -L "$OUT/wimlib-imagex" | grep '^\s' | grep -vE '/usr/lib/|/System/Library/'; then
  echo "error: wimlib-imagex links to a non-system library" >&2; exit 1
fi
echo "wimlib: done ($(lipo -archs "$OUT/wimlib-imagex"))"
