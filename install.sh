#!/usr/bin/env sh
# galias installer — https://github.com/flaxodotdev/galias
set -eu

REPO="flaxodotdev/galias"
VERSION="${VERSION:-0.1.0}"
INSTALL_DIR="${INSTALL_DIR:-$HOME/.local/bin}"
BIN_NAME="galias"

# detect OS/arch
OS="$(uname -s)"
ARCH="$(uname -m)"

case "$OS" in
  Darwin) OS="macos" ;;
  Linux) OS="linux" ;;
  *) echo "Unsupported OS: $OS" >&2; exit 1 ;;
esac

case "$ARCH" in
  x86_64|amd64) ARCH="x86_64" ;;
  arm64|aarch64) ARCH="aarch64" ;;
  *) echo "Unsupported arch: $ARCH" >&2; exit 1 ;;
esac

# map to release asset name
if [ "$OS" = "macos" ]; then
  TARGET="${ARCH}-macos"
elif [ "$OS" = "linux" ]; then
  # prefer musl static if available, fallback to gnu
  TARGET="${ARCH}-linux-musl"
  # check if musl asset exists, otherwise use gnu
fi

ASSET="galias-${TARGET}"
URL="https://github.com/${REPO}/releases/download/${VERSION}/${ASSET}"

# Windows
if [ "${OS-}" = "Windows_NT" ] || [ "${WINDIR-}" != "" ]; then
  echo "Windows: download galias.exe from https://github.com/${REPO}/releases/tag/${VERSION}" >&2
  exit 1
fi

echo "Installing $BIN_NAME $VERSION for $TARGET to $INSTALL_DIR..."
mkdir -p "$INSTALL_DIR"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT INT TERM

echo "Downloading $URL..."
if command -v curl >/dev/null 2>&1; then
  curl -fsSL "$URL" -o "$TMP/$BIN_NAME"
elif command -v wget >/dev/null 2>&1; then
  wget -q "$URL" -O "$TMP/$BIN_NAME"
else
  echo "Need curl or wget" >&2; exit 1
fi

chmod +x "$TMP/$BIN_NAME"
mv "$TMP/$BIN_NAME" "$INSTALL_DIR/$BIN_NAME"
echo "Installed to $INSTALL_DIR/$BIN_NAME"

# check PATH
case ":$PATH:" in
  *":$INSTALL_DIR:"*) ;;
  *) echo "Add to PATH: export PATH=\"\$HOME/.local/bin:\$PATH\"  (then restart shell)" >&2 ;;
esac

echo "Run: $BIN_NAME --help  or  $BIN_NAME  (TUI)"
echo "Add to shell: $BIN_NAME --install zsh >> ~/.zshrc"
