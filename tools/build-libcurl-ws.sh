#!/bin/sh
# Build a workspace-local libcurl with WebSocket support.
#
# Why: Ubuntu's system libcurl 8.5.0 (8.5.0-2ubuntu10.16) is built WITHOUT
# USE_WEBSOCKETS -- `curl -V` lists no ws/wss protocols, ws:// URLs fail
# with CURLE_UNSUPPORTED_PROTOCOL, and the exported curl_ws_* symbols are
# stubs returning CURLE_NOT_BUILT_IN. lua/muse/link/ws.lua needs a libcurl
# with the ws/wss schemes, so this builds one from the official tarball
# into <repo>/.deps/curl and nothing is installed system-wide.
#
# Usage: tools/build-libcurl-ws.sh [version]   (default 8.5.0)
# Requires: gcc, make, libssl-dev, zlib1g-dev (already on this machine).
# Takes ~1 minute. Re-running it rebuilds and reinstalls into .deps/curl.

set -eu

VERSION="${1:-8.5.0}"
REPO="$(cd "$(dirname "$0")/.." && pwd)"
PREFIX="$REPO/.deps/curl"
SRC="/tmp/curl-$VERSION"

if [ ! -d "$SRC" ]; then
  cd /tmp
  curl -sL -o "curl-$VERSION.tar.gz" "https://curl.se/download/curl-$VERSION.tar.gz"
  tar xzf "curl-$VERSION.tar.gz"
fi

cd "$SRC"
./configure --prefix="$PREFIX" --enable-websockets --with-openssl \
  --disable-ftp --disable-file --disable-ldap --disable-ldaps \
  --disable-rtsp --disable-dict --disable-telnet --disable-tftp \
  --disable-pop3 --disable-imap --disable-smb --disable-smtp \
  --disable-gopher --disable-mqtt \
  --without-libpsl --without-libidn2 --without-nghttp2 \
  --without-brotli --without-zstd > /tmp/curl-configure.log 2>&1
make -j2 > /tmp/curl-make.log 2>&1
make install > /tmp/curl-install.log 2>&1

echo "installed to $PREFIX"
"$PREFIX/bin/curl" -V | grep -E "Protocols|WebSockets" || true
