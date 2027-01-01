#!/usr/bin/env bash
# Fetch the Node.js the app bundles, then build the daemon's native modules
# for it into vendor/daemon-deps/, where embed-daemon.sh picks them up.
# Shared by package.sh and install.sh. Apple Silicon only.
#
# A side workspace, not `npm rebuild` in daemon/: that would break the local
# daemon, which runs on the person's own Node.js and may need another ABI.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DAEMON_DIR="$REPO_ROOT/daemon"
SIDE_DEPS="$REPO_ROOT/vendor/daemon-deps"

echo "==> Fetching vendored Node"
"$REPO_ROOT/bin/fetch-node.sh"

echo "==> Building native deps for vendored Node ABI"
rm -rf "$SIDE_DEPS"
mkdir -p "$SIDE_DEPS"
cp "$DAEMON_DIR/package.json" "$DAEMON_DIR/package-lock.json" "$SIDE_DEPS/"
PATH="$REPO_ROOT/vendor/node/bin:$PATH" \
  npm --prefix "$SIDE_DEPS" install --omit=dev --no-audit --no-fund --silent

# Verify the build produced an arm64 binary.
SIDE_SQLITE="$SIDE_DEPS/node_modules/better-sqlite3/build/Release/better_sqlite3.node"
if [ ! -f "$SIDE_SQLITE" ]; then
  echo "build-native-deps: build did not produce $SIDE_SQLITE" >&2
  exit 1
fi
SIDE_ARCH="$(file "$SIDE_SQLITE" | grep -oE 'arm64|x86_64' | head -n1)"
if [ "$SIDE_ARCH" != "arm64" ]; then
  echo "build-native-deps: better-sqlite3 is $SIDE_ARCH, expected arm64" >&2
  exit 1
fi
echo "build-native-deps: better-sqlite3 OK"
