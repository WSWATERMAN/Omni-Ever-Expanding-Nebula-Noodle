#!/bin/sh
set -eu

MANIFEST_URL='https://raw.githubusercontent.com/WSWATERMAN/Omni-Ever-Expanding-Nebula-Noodle/refs/heads/main/geronimo/manifest.json'
FALLBACK_VERSION='1.1.0'
FALLBACK_URL='https://github.com/WSWATERMAN/Omni-Ever-Expanding-Nebula-Noodle/releases/download/v1.1.0/geronimo-1.1.0.zip'
FALLBACK_SHA256='1d27ea2eccbbe9276a8be3b062d7c27c557c79224d03056431623ba97dbd36bc'
INSTALL_DIR="$HOME/.local/share/geronimo"
BIN_DIR="$HOME/.local/bin"

fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

PY=''
for candidate in python3 python3.13 python3.12 python3.11 python3.10 python3.9 python; do
    if command -v "$candidate" >/dev/null 2>&1 &&
       "$candidate" -c 'import sys; sys.exit(sys.version_info < (3, 9))' 2>/dev/null; then
        PY=$(command -v "$candidate")
        break
    fi
done
[ -n "$PY" ] || fail 'Python 3.9 or newer is required.'

if command -v curl >/dev/null 2>&1; then
    download() { curl -fsSL --connect-timeout 30 "$1" -o "$2"; }
elif command -v wget >/dev/null 2>&1; then
    download() { wget -q --timeout=30 -O "$2" "$1"; }
else
    fail 'curl or wget is required.'
fi

TMP=$(mktemp -d "${TMPDIR:-/tmp}/geronimo.XXXXXXXX") || fail 'Cannot create temporary directory.'
cleanup() { rm -rf "$TMP"; }
trap cleanup 0
trap 'exit 1' HUP INT TERM

if download "$MANIFEST_URL" "$TMP/manifest.json"; then
    "$PY" - "$TMP/manifest.json" > "$TMP/release" <<'PYEOF' || fail 'Invalid release manifest.'
import json
import re
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    data = json.load(handle)
if not isinstance(data, dict):
    raise ValueError("manifest must be an object")
version, url, digest = (data.get(key) for key in ("latest", "url", "sha256"))
if not isinstance(version, str) or not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
    raise ValueError("invalid version")
expected = ("https://github.com/WSWATERMAN/Omni-Ever-Expanding-Nebula-Noodle/"
            "releases/download/v" + version + "/geronimo-" + version + ".zip")
if url != expected:
    raise ValueError("invalid release URL")
if not isinstance(digest, str) or not re.fullmatch(r"[0-9a-fA-F]{64}", digest):
    raise ValueError("invalid SHA-256")
print(version, url, digest.lower(), sep="\n")
PYEOF
    VERSION=$(sed -n '1p' "$TMP/release")
    PACKAGE_URL=$(sed -n '2p' "$TMP/release")
    SHA256=$(sed -n '3p' "$TMP/release")
else
    printf '%s\n' 'Release feed unavailable; using bundled release information.' >&2
    VERSION=$FALLBACK_VERSION
    PACKAGE_URL=$FALLBACK_URL
    SHA256=$FALLBACK_SHA256
fi

printf 'Downloading Geronimo %s...\n' "$VERSION"
download "$PACKAGE_URL" "$TMP/geronimo.zip" || fail 'Release download failed.'
"$PY" - "$TMP/geronimo.zip" "$SHA256" <<'PYEOF' || fail 'Release checksum mismatch.'
import hashlib
import sys

digest = hashlib.sha256()
with open(sys.argv[1], "rb") as handle:
    for block in iter(lambda: handle.read(1024 * 1024), b""):
        digest.update(block)
if digest.hexdigest() != sys.argv[2]:
    raise SystemExit(1)
PYEOF

mkdir "$TMP/package"
"$PY" - "$TMP/geronimo.zip" "$TMP/package" <<'PYEOF' || fail 'Invalid release archive.'
import pathlib
import stat
import sys
import zipfile

with zipfile.ZipFile(sys.argv[1]) as archive:
    for entry in archive.infolist():
        path = pathlib.PurePosixPath(entry.filename)
        if (path.is_absolute() or ".." in path.parts or "\\" in entry.filename
                or stat.S_ISLNK(entry.external_attr >> 16)):
            raise ValueError("unsafe archive entry: " + entry.filename)
    archive.extractall(sys.argv[2])
PYEOF
[ -f "$TMP/package/pyproject.toml" ] && [ -f "$TMP/package/src/geronimo/cli.py" ] ||
    fail 'Release archive is missing the Geronimo package.'

MODE=vendor
if "$PY" -m venv "$TMP/venv-check" >/dev/null 2>&1; then
    MODE=pipx
fi

mkdir -p "$HOME/.local/share" "$BIN_DIR"
if [ "$MODE" = pipx ]; then
    if command -v pipx >/dev/null 2>&1; then
        PIPX=$(command -v pipx)
    elif [ -x "$HOME/.local/share/pipx-bootstrap/bin/pipx" ]; then
        PIPX="$HOME/.local/share/pipx-bootstrap/bin/pipx"
    else
        "$PY" -m venv "$HOME/.local/share/pipx-bootstrap" || fail 'Could not create pipx environment.'
        "$HOME/.local/share/pipx-bootstrap/bin/python" -m pip install pipx ||
            fail 'Could not install pipx.'
        PIPX="$HOME/.local/share/pipx-bootstrap/bin/pipx"
    fi
else
    "$PY" -m pip install --upgrade --target "$TMP/package/vendor" "$TMP/package" ||
        fail 'Could not install Geronimo and its dependencies.'
fi

"$PY" - "$TMP/package/upgrade.json" "$MANIFEST_URL" "$MODE" <<'PYEOF'
import json
import sys
with open(sys.argv[1], "w", encoding="utf-8") as handle:
    json.dump({"manifest": sys.argv[2], "mode": sys.argv[3]}, handle, indent=2)
    handle.write("\n")
PYEOF

if [ -e "$INSTALL_DIR" ] || [ -L "$INSTALL_DIR" ]; then
    [ -f "$INSTALL_DIR/upgrade.json" ] || fail "Refusing to replace unmanaged directory: $INSTALL_DIR"
    mv "$INSTALL_DIR" "$TMP/previous" || fail 'Could not move previous installation.'
fi
if ! mv "$TMP/package" "$INSTALL_DIR"; then
    [ ! -e "$TMP/previous" ] || mv "$TMP/previous" "$INSTALL_DIR"
    fail 'Could not install release files.'
fi

if [ "$MODE" = pipx ]; then
    if ! PIPX_BIN_DIR="$BIN_DIR" "$PIPX" install --python "$PY" --force "$INSTALL_DIR"; then
        rm -rf "$INSTALL_DIR"
        [ ! -e "$TMP/previous" ] || mv "$TMP/previous" "$INSTALL_DIR"
        fail 'pipx installation failed.'
    fi
    [ -x "$BIN_DIR/ger" ] || fail 'pipx did not create the ger launcher.'
else
    "$PY" - "$PY" "$BIN_DIR" <<'PYEOF'
import os
import shlex
import sys
import tempfile

python, bindir = sys.argv[1:]
for name in ("ger", "geronimo"):
    fd, temporary = tempfile.mkstemp(prefix=".geronimo-", dir=bindir)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write("#!/bin/sh\n")
            handle.write('PYTHONPATH="$HOME/.local/share/geronimo/src:$HOME/.local/share/geronimo/vendor${PYTHONPATH:+:$PYTHONPATH}"\n')
            handle.write("export PYTHONPATH\n")
            handle.write("exec " + shlex.quote(python) + ' -m geronimo "$@"\n')
        os.chmod(temporary, 0o755)
        os.replace(temporary, os.path.join(bindir, name))
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)
PYEOF
fi

"$BIN_DIR/ger" --version || fail 'Installed launcher failed.'
printf 'Installed Geronimo %s. Run %s/ger.\n' "$VERSION" "$BIN_DIR"
