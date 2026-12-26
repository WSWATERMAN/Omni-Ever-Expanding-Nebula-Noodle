#!/bin/sh
# Geronimo 1.1.0 installer.
#   curl -fsSL https://raw.githubusercontent.com/WSWATERMAN/Omni-Ever-Expanding-Nebula-Noodle/refs/heads/main/install_geronimo.sh | sh
#   curl -fsSL <this-script> | sh
# Checks everything before it touches the machine, installs nothing system-wide,
# and can be re-run to upgrade in place.

set -eu

# Where the release feed lives. It is passed in rather than baked into the
# package, so publishing a release never means rebuilding the installer.
MANIFEST_URL="${GERONIMO_MANIFEST:-https://raw.githubusercontent.com/WSWATERMAN/Omni-Ever-Expanding-Nebula-Noodle/refs/heads/main/geronimo/manifest.json}"
PKG_URL="${GERONIMO_PKG_URL:-}"

# A fresh install must work even when the release feed cannot be read (offline,
# DNS, or the feed not published yet), so the newest package is also named here
# with its checksum. The feed always wins when it answers: this only decides what
# happens when nothing answers.
FALLBACK_VERSION="1.1.0"
FALLBACK_PKG_URL="https://github.com/WSWATERMAN/Omni-Ever-Expanding-Nebula-Noodle/releases/download/v1.1.0/geronimo-1.1.0.zip"
FALLBACK_SHA256="1d27ea2eccbbe9276a8be3b062d7c27c557c79224d03056431623ba97dbd36bc"

INSTALL_DIR="${GERONIMO_DIR:-$HOME/.local/share/geronimo}"
REQUIRED_PY_MAJOR=3
REQUIRED_PY_MINOR=9

say()  { printf '%s\n' "$*"; }
step() { printf '  %s\n' "$*"; }
fail() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

say ""
say "Geronimo installer"
say "=================="
say ""

# --- 1. platform ------------------------------------------------------------
OS="$(uname -s 2>/dev/null || echo unknown)"
case "$OS" in
  Linux|Darwin) step "platform: $OS" ;;
  *) fail "unsupported platform '$OS'. Geronimo's install path is POSIX only for now." ;;
esac

# --- 2. downloader ----------------------------------------------------------
if command -v curl >/dev/null 2>&1; then
  DOWNLOAD="curl -fsSL"
elif command -v wget >/dev/null 2>&1; then
  DOWNLOAD="wget -qO-"
else
  fail "neither curl nor wget is available. Install one and re-run."
fi
step "downloader: ${DOWNLOAD%% *}"

# --- 3. python 3.9+ ---------------------------------------------------------
PY=""
for candidate in python3 python3.13 python3.12 python3.11 python3.10 python3.9 python; do
  if command -v "$candidate" >/dev/null 2>&1; then
    if "$candidate" -c "import sys; sys.exit(0 if sys.version_info[:2] >= ($REQUIRED_PY_MAJOR, $REQUIRED_PY_MINOR) else 1)" 2>/dev/null; then
      PY="$(command -v "$candidate")"
      break
    fi
  fi
done
[ -n "$PY" ] || fail "Python $REQUIRED_PY_MAJOR.$REQUIRED_PY_MINOR or newer is required but was not found.
       macOS: brew install python
       Debian/Ubuntu: sudo apt install python3 python3-venv"
step "python: $PY ($("$PY" -c 'import platform; print(platform.python_version())'))"

# pipx builds a private environment per tool, which needs venv *and* ensurepip.
# Plenty of Linux boxes have python3 without python3-venv - a minimal image, a
# server somebody set up once - and telling those people to go install a package
# before they can try this is a bad first answer. So there are two ways in: pipx
# when isolated environments work, and a vendored install beside the source when
# they do not. Neither touches the system Python's site-packages.
MODE="pipx"
if ! "$PY" -c "import venv, ensurepip" 2>/dev/null; then
  MODE="vendor"
  step "venv/ensurepip: missing, so installing without an isolated environment"
else
  step "venv + ensurepip: present"
fi

# --- 4. pipx (skipped in vendor mode) ---------------------------------------
PIPX=""
if [ "$MODE" = "vendor" ]; then
  :
elif command -v pipx >/dev/null 2>&1; then
  PIPX="$(command -v pipx)"
  step "pipx: $PIPX"
else
  step "pipx: not installed, installing it for the current user"
  if ! "$PY" -m pip install --user --quiet pipx 2>/dev/null; then
    say ""
    say "  pip could not install pipx. Trying the isolated bootstrap instead."
    "$PY" -m venv "$HOME/.local/share/pipx-bootstrap" \
      && "$HOME/.local/share/pipx-bootstrap/bin/pip" install --quiet pipx \
      || MODE="vendor"
  fi
  # pipx may land in ~/.local/bin, in the interpreter's scripts dir, or in the
  # bootstrap venv when --user pip was refused (PEP 668 managed environments).
  for candidate in \
    "$HOME/.local/bin/pipx" \
    "$HOME/.local/share/pipx-bootstrap/bin/pipx" \
    "$("$PY" -c 'import sysconfig;print(sysconfig.get_path("scripts"))')/pipx"; do
    if [ -x "$candidate" ]; then PIPX="$candidate"; break; fi
  done
  [ -n "$PIPX" ] || PIPX="$(command -v pipx 2>/dev/null || true)"
  if [ -n "$PIPX" ]; then
    step "pipx: $PIPX"
  else
    MODE="vendor"
    step "pipx: unavailable, using a vendored install instead"
  fi
fi

# --- 5. fetch and unpack ----------------------------------------------------
TMPDIR_G="$(mktemp -d 2>/dev/null || mktemp -d -t geronimo)"
trap 'rm -rf "${TMPDIR_G:-}"' EXIT INT TERM

# --- 5a. resolve the release from the manifest -------------------------------
if [ -z "$PKG_URL" ]; then
  step "resolving latest release"
  if "$PY" -c 'import json,urllib.request,sys
url = sys.argv[1]
with urllib.request.urlopen(url, timeout=30) as r:
    data = json.load(r)
print(data.get("latest", ""))
print(data.get("url", ""))
print(data.get("sha256", ""))' "$MANIFEST_URL" > "$TMPDIR_G/release" 2>"$TMPDIR_G/release.err"; then
    FEED_VERSION="$(sed -n 1p "$TMPDIR_G/release")"
    FEED_URL="$(sed -n 2p "$TMPDIR_G/release")"
    FEED_SHA256="$(sed -n 3p "$TMPDIR_G/release")"
  else
    step "release feed unreachable"
    FEED_VERSION=""
    FEED_URL=""
    FEED_SHA256=""
  fi

  # The fuller of the two, by version. A feed can lag behind (it is edited by a
  # human, and raw hosts serve cached copies for minutes), but an installer must
  # never install something older than the package it already carries.
  PICKED="$("$PY" - "$FEED_VERSION" "$FALLBACK_VERSION" <<'PYEOF'
import sys
def v(text):
    parts = []
    for chunk in (text or "").strip().lstrip("vV").split("."):
        digits = ""
        for ch in chunk:
            if ch.isdigit():
                digits += ch
            else:
                break
        parts.append(int(digits) if digits else 0)
    return tuple(parts) or (0,)
print("feed" if v(sys.argv[1]) >= v(sys.argv[2]) else "bundled")
PYEOF
)"
  if [ "$PICKED" = "feed" ] && [ -n "$FEED_URL" ]; then
    RELEASE_VERSION="$FEED_VERSION"
    PKG_URL="$FEED_URL"
    PKG_SHA256="$FEED_SHA256"
    step "release: ${RELEASE_VERSION:-unknown} (from the release feed)"
  else
    RELEASE_VERSION="$FALLBACK_VERSION"
    PKG_URL="$FALLBACK_PKG_URL"
    PKG_SHA256="$FALLBACK_SHA256"
    step "release: $RELEASE_VERSION (bundled with this installer)"
  fi
  [ -n "$PKG_URL" ] || fail "the release manifest did not name a download."
else
  PKG_SHA256=""
  step "using package URL from the environment"
fi

step "downloading package"
# shellcheck disable=SC2086
$DOWNLOAD "$PKG_URL" > "$TMPDIR_G/geronimo.zip" \
  || fail "download failed from $PKG_URL"

[ -s "$TMPDIR_G/geronimo.zip" ] || fail "downloaded file is empty."
"$PY" - "$TMPDIR_G/geronimo.zip" <<'PYEOF' || fail "the downloaded file is not a valid zip."
import sys, zipfile
raise SystemExit(0 if zipfile.is_zipfile(sys.argv[1]) else 1)
PYEOF
step "download verified"

if [ -n "$PKG_SHA256" ]; then
  "$PY" - "$TMPDIR_G/geronimo.zip" "$PKG_SHA256" <<'PYEOF' || fail "the download did not match its published checksum. Nothing was installed."
import hashlib, sys
data = open(sys.argv[1], "rb").read()
raise SystemExit(0 if hashlib.sha256(data).hexdigest() == sys.argv[2].lower() else 1)
PYEOF
  step "checksum matches"
fi

mkdir -p "$INSTALL_DIR"
# python's zipfile is used so 'unzip' is not a prerequisite
"$PY" - "$TMPDIR_G/geronimo.zip" "$INSTALL_DIR" <<'PYEOF'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as z:
    z.extractall(sys.argv[2])
PYEOF
[ -f "$INSTALL_DIR/pyproject.toml" ] || fail "unpacked package is missing pyproject.toml."
step "unpacked to $INSTALL_DIR"

# --- 6. install -------------------------------------------------------------
if [ "$MODE" = "vendor" ]; then
  # Dependencies into a directory beside the source, and a small launcher that
  # puts both on the path. This is the whole trick: no venv, no pipx, no
  # site-packages, and `ger` still behaves like a normal command.
  step "installing dependencies into $INSTALL_DIR/vendor"
  DEPS="$("$PY" - "$INSTALL_DIR" <<'PYEOF'
import sys, tomllib, pathlib
data = tomllib.loads(pathlib.Path(sys.argv[1], "pyproject.toml").read_text())
print(" ".join(data["project"]["dependencies"]))
PYEOF
)"
  # shellcheck disable=SC2086
  "$PY" -m pip install --quiet --upgrade --target "$INSTALL_DIR/vendor" $DEPS \
    >"$TMPDIR_G/pip.log" 2>&1 \
    || { say ""; cat "$TMPDIR_G/pip.log" >&2; fail "could not install the Python dependencies (log above)."; }

  BIN_DIR="$HOME/.local/bin"
  mkdir -p "$BIN_DIR"
  for name in ger geronimo; do
    cat > "$BIN_DIR/$name" <<LAUNCHER
#!/bin/sh
# Geronimo launcher (vendored install: no virtualenv, nothing system-wide).
INSTALL="$INSTALL_DIR"
PYTHON="$PY"
exec "\$PYTHON" -c 'import sys; root = sys.argv[1]; sys.argv[1:] = sys.argv[2:]; sys.path[:0] = [root + "/src", root + "/vendor"]; from geronimo.cli import main; sys.exit(main())' "\$INSTALL" "\$@"
LAUNCHER
    chmod +x "$BIN_DIR/$name"
  done
  step "installed (launcher: $BIN_DIR/ger)"
else
  step "installing with pipx"
  "$PIPX" install --force "$INSTALL_DIR" >"$TMPDIR_G/pipx.log" 2>&1 \
    || { say ""; cat "$TMPDIR_G/pipx.log" >&2; fail "pipx install failed (log above)."; }
  step "installed"
fi

# --- 6a. leave the upgrade pointer ------------------------------------------
"$PY" - "$INSTALL_DIR" "$MANIFEST_URL" "$MODE" <<'PYEOF'
import json, os, sys
target, manifest, mode = sys.argv[1], sys.argv[2], sys.argv[3]
with open(os.path.join(target, "upgrade.json"), "w", encoding="utf-8") as fh:
    json.dump({"manifest": manifest, "mode": mode}, fh, indent=2)
    fh.write("\n")
PYEOF
step "upgrade pointer written (:upgrade reads this URL)"

# --- 7. PATH check ----------------------------------------------------------
if [ "$MODE" = "vendor" ]; then
  BIN_DIR="$HOME/.local/bin"
else
  BIN_DIR="$("$PIPX" environment --value PIPX_BIN_DIR 2>/dev/null || echo "$HOME/.local/bin")"
fi
case ":$PATH:" in
  *":$BIN_DIR:"*) PATH_OK=1 ;;
  *) PATH_OK=0 ;;
esac

say ""
VERSION_LINE="$("$BIN_DIR/ger" --version 2>/dev/null || "$BIN_DIR/geronimo" --version 2>/dev/null || echo 'geronimo installed')"
say "Done. $VERSION_LINE"

if [ "$PATH_OK" = "1" ]; then
  say "Run it with: ger"
  say "Later, upgrade from inside the shell with: :upgrade"
else
  say "Run it with: $BIN_DIR/ger"
  say ""
  say "$BIN_DIR is not on your PATH yet. Add it once, in your shell profile:"
  case "${SHELL:-}" in
    */zsh)  say "  echo 'export PATH=\"$BIN_DIR:\$PATH\"' >> ~/.zshrc" ;;
    */bash) say "  echo 'export PATH=\"$BIN_DIR:\$PATH\"' >> ~/.bash_profile" ;;
    *)      say "  export PATH=\"$BIN_DIR:\$PATH\"" ;;
  esac
  say "Then open a new terminal (or run the line above) and use: ger"
fi
say ""
