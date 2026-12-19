#!/usr/bin/env bash
# Linux Access Manager installer/updater
# Installs the pinned LAM release without installing OS packages.
set -Eeuo pipefail
IFS=$'\n\t'

APP_NAME="linux-access-manager"
APP_VERSION="2.2.1"
INSTALL_DIR="/opt/${APP_NAME}"
BIN_LINK="/usr/local/bin/lam"
ARCHIVE_NAME="linux-access-manager-v2.1.zip"
ARCHIVE_URL="https://raw.githubusercontent.com/ipunkpras/linux-access-setup/main/${ARCHIVE_NAME}"
EXPECTED_SHA256="f835f18de54a67c8744a14a07480fb9777947f31236de2aab7923c64c8254a47"
MENU_PATCH_URL="https://raw.githubusercontent.com/ipunkpras/linux-access-setup/main/releases/v2.2.1/ui/menu.sh"
EXPECTED_MENU_SHA256="848ebef778c99ef76e78c8c5d40c955db114cfeb6ea5a47b86531b846dfff7b8"

say()  { printf '\033[1;34m[INFO]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[ERROR]\033[0m %s\n' "$*" >&2; exit 1; }

[[ ${EUID:-$(id -u)} -eq 0 ]] || die "Run as root: sudo bash install.sh"
command -v bash >/dev/null 2>&1 || die "Bash is required."

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/lam-install.XXXXXX")"
STAGE_DIR="${INSTALL_DIR}.staging.$$"
BACKUP_DIR="${INSTALL_DIR}.backup.$(date +%Y%m%d%H%M%S)"
cleanup() { rm -rf -- "$TMP_DIR" "$STAGE_DIR"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Downloader: no package manager or automatic dependency installation.
if command -v curl >/dev/null 2>&1; then
  say "Downloading LAM ${APP_VERSION}..."
  curl --fail --location --silent --show-error --retry 3 \
    "$ARCHIVE_URL" -o "$TMP_DIR/$ARCHIVE_NAME"
elif command -v wget >/dev/null 2>&1; then
  say "Downloading LAM ${APP_VERSION}..."
  wget -q --tries=3 "$ARCHIVE_URL" -O "$TMP_DIR/$ARCHIVE_NAME"
else
  die "Neither curl nor wget is installed. Install one and retry."
fi

# Verify integrity before extracting.
if command -v sha256sum >/dev/null 2>&1; then
  ACTUAL_SHA256="$(sha256sum "$TMP_DIR/$ARCHIVE_NAME" | awk '{print $1}')"
elif command -v shasum >/dev/null 2>&1; then
  ACTUAL_SHA256="$(shasum -a 256 "$TMP_DIR/$ARCHIVE_NAME" | awk '{print $1}')"
elif command -v openssl >/dev/null 2>&1; then
  ACTUAL_SHA256="$(openssl dgst -sha256 "$TMP_DIR/$ARCHIVE_NAME" | awk '{print $NF}')"
else
  die "No SHA-256 utility found (sha256sum, shasum, or openssl). Cannot verify download."
fi
[[ "$ACTUAL_SHA256" == "$EXPECTED_SHA256" ]] || die "SHA-256 verification failed. Download rejected."
say "SHA-256 verified."

mkdir -p "$TMP_DIR/extracted"
# Prefer the system ZIP utility, then use common alternatives. No package installs.
if command -v unzip >/dev/null 2>&1; then
  while IFS= read -r entry; do
    case "$entry" in
      /*|../*|*/../*|*/..) die "Unsafe path in archive: $entry" ;;
    esac
  done < <(unzip -Z1 "$TMP_DIR/$ARCHIVE_NAME")
  unzip -q "$TMP_DIR/$ARCHIVE_NAME" -d "$TMP_DIR/extracted"
elif command -v python3 >/dev/null 2>&1; then
  python3 - "$TMP_DIR/$ARCHIVE_NAME" "$TMP_DIR/extracted" <<'PY'
import os, sys, zipfile
archive, destination = sys.argv[1:]
root = os.path.realpath(destination)
with zipfile.ZipFile(archive) as zf:
    for member in zf.infolist():
        target = os.path.realpath(os.path.join(root, member.filename))
        if target != root and not target.startswith(root + os.sep):
            raise SystemExit("Unsafe path in archive: " + member.filename)
    zf.extractall(root)
PY
elif command -v busybox >/dev/null 2>&1 && busybox unzip -h >/dev/null 2>&1; then
  warn "Using BusyBox unzip; ensure BusyBox is up to date."
  busybox unzip -q "$TMP_DIR/$ARCHIVE_NAME" -d "$TMP_DIR/extracted"
elif command -v bsdtar >/dev/null 2>&1; then
  bsdtar -xf "$TMP_DIR/$ARCHIVE_NAME" -C "$TMP_DIR/extracted"
elif command -v 7z >/dev/null 2>&1; then
  7z x "$TMP_DIR/$ARCHIVE_NAME" "-o$TMP_DIR/extracted" -y >/dev/null
else
  die "No ZIP extractor found. Install unzip (recommended), or provide Python 3, BusyBox, bsdtar, or 7z."
fi

LAM_SCRIPT="$(find "$TMP_DIR/extracted" -type f -path '*/linux-access-manager-v2.1/lam' -print -quit)"
[[ -n "$LAM_SCRIPT" ]] || die "Expected LAM entrypoint was not found in the archive."
SOURCE_DIR="$(dirname "$LAM_SCRIPT")"

# Apply the versioned incremental TUI renderer. The patch is checksum-pinned.
say "Downloading incremental TUI renderer..."
if command -v curl >/dev/null 2>&1; then
  curl --fail --location --silent --show-error --retry 3 \
    "$MENU_PATCH_URL" -o "$TMP_DIR/menu.sh"
else
  wget -q --tries=3 "$MENU_PATCH_URL" -O "$TMP_DIR/menu.sh"
fi
if command -v sha256sum >/dev/null 2>&1; then
  MENU_SHA256="$(sha256sum "$TMP_DIR/menu.sh" | awk '{print $1}')"
elif command -v shasum >/dev/null 2>&1; then
  MENU_SHA256="$(shasum -a 256 "$TMP_DIR/menu.sh" | awk '{print $1}')"
else
  MENU_SHA256="$(openssl dgst -sha256 "$TMP_DIR/menu.sh" | awk '{print $NF}')"
fi
[[ "$MENU_SHA256" == "$EXPECTED_MENU_SHA256" ]] || die "TUI renderer SHA-256 verification failed."
install -m 0644 "$TMP_DIR/menu.sh" "$SOURCE_DIR/ui/menu.sh"

# Fix launcher path resolution for the /usr/local/bin/lam symlink and bump version.
PATCHED_LAM="$TMP_DIR/lam.patched"
while IFS= read -r line || [[ -n "$line" ]]; do
  case "$line" in
    'LAM_ROOT='*)
      printf '%s\n' 'LAM_ENTRY="$(readlink -f -- "${BASH_SOURCE[0]}")"'
      printf '%s\n' 'LAM_ROOT="$(cd -- "$(dirname -- "$LAM_ENTRY")" && pwd -P)"'
      ;;
    'LAM_VERSION='*)
      printf '%s\n' 'LAM_VERSION="2.2.1"'
      ;;
    '# Linux Access Manager '*)
      printf '%s\n' '# Linux Access Manager v2.2.1 - Incremental Bash TUI'
      ;;
    'lam_cleanup() {')
      printf '%s\n' "$line"
      printf '%s\n' "  printf '\\033[?25h'"
      ;;
    *) printf '%s\n' "$line" ;;
  esac
done < "$LAM_SCRIPT" > "$PATCHED_LAM"
install -m 0755 "$PATCHED_LAM" "$LAM_SCRIPT"

# Validate all shell sources before touching the current installation.
while IFS= read -r -d '' script; do
  bash -n "$script" || die "Bash syntax check failed: $script"
done < <(find "$SOURCE_DIR" -type f -name '*.sh' -print0)
bash -n "$LAM_SCRIPT" || die "Bash syntax check failed: $LAM_SCRIPT"

say "Preparing installation at ${INSTALL_DIR}..."
mkdir -p "$STAGE_DIR"
cp -a "$SOURCE_DIR/." "$STAGE_DIR/"
chmod 0755 "$STAGE_DIR/lam"

# Keep the previous version for rollback; swap only after validation succeeds.
if [[ -e "$INSTALL_DIR" ]]; then
  mv -- "$INSTALL_DIR" "$BACKUP_DIR"
fi
if ! mv -- "$STAGE_DIR" "$INSTALL_DIR"; then
  [[ ! -e "$BACKUP_DIR" ]] || mv -- "$BACKUP_DIR" "$INSTALL_DIR"
  die "Could not activate new installation; previous version restored."
fi

mkdir -p "$(dirname "$BIN_LINK")"
ln -sfn "$INSTALL_DIR/lam" "$BIN_LINK"

say "Linux Access Manager ${APP_VERSION} installed successfully."
if [[ -e "$BACKUP_DIR" ]]; then
  say "Previous installation backup: ${BACKUP_DIR}"
fi
say "Run the application with: sudo lam"
