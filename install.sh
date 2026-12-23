#!/bin/zsh
# Builds Cloud Only with SwiftPM, installs it atomically to ~/Applications,
# cleans up stale copies/registrations, and restarts its launchd login agent.
#
# Nothing runs on a timer. The app watches iCloud Drive through FSEvents; with
# its watchdog switch on it removes whatever iCloud downloads by itself and
# cancels iCloud's download queue, otherwise removal waits for the button.
set -euo pipefail

usage='usage: install.sh [--help]'
if (( $# > 0 )); then
	case "$1" in
		--help|-h) echo "$usage"; exit 0 ;;
		*) echo "$usage" >&2; exit 2 ;;
	esac
fi

PROJECT_DIR="${0:A:h}"
APPS="${HOME}/Applications"
APP="${APPS}/Cloud Only.app"
BINARY="${APP}/Contents/MacOS/Cloud Only"
BUNDLE_ID="com.ancplua.CloudOnly"
VERSION="2.5.4"
BUILD="19"
AGENT_LABEL="com.ancplua.CloudOnly.sweep"
AGENT_PLIST="${HOME}/Library/LaunchAgents/${AGENT_LABEL}.plist"
DOMAIN="gui/$(id -u)"
SERVICE="${DOMAIN}/${AGENT_LABEL}"
LOG="${HOME}/Library/Logs/CloudOnly-sweep.log"
SIGNING_DIR="${HOME}/Library/Application Support/CloudOnly/signing"
SIGNING_KEYCHAIN="${SIGNING_DIR}/signing.keychain-db"
SIGNING_PASSWORD="${SIGNING_DIR}/keychain-password"
SIGNING_NAME="Cloud Only Local Signing"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

source_digest() {
	python3 - "$PROJECT_DIR" <<'PY'
import hashlib
import sys
from pathlib import Path

root = Path(sys.argv[1])
inputs = [root / 'Package.swift', root / 'install.sh']
inputs.extend(
    p for p in (root / 'CloudOnly').rglob('*')
    if '__pycache__' not in p.parts and not any(part.startswith('.') for part in p.parts)
)
digest = hashlib.sha256()
for path in sorted(inputs):
    if path.is_file():
        rel = path.relative_to(root).as_posix().encode()
        digest.update(rel + b'\0' + hashlib.sha256(path.read_bytes()).digest())
print(digest.hexdigest())
PY
}

publish_bundle() {
	python3 - "$1" "$2" <<'PY'
import ctypes
import os
import sys

source, destination = map(os.fsencode, sys.argv[1:])
if os.path.lexists(destination):
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.renamex_np(source, destination, 2) != 0:  # RENAME_SWAP on macOS
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error), os.fsdecode(destination))
else:
    os.rename(source, destination)
PY
}

# macOS ties Full Disk Access to the app's code requirement. An ad hoc signature has
# only its hash, so every build lost the grant; a certificate that stays the same keeps it.
# The self-signed key lives in a keychain of its own, outside the search list.
create_signing_identity() (
	umask 077
	mkdir -p "$SIGNING_DIR"
	new="$(mktemp -d "${SIGNING_DIR}/.new.XXXXXXXX")"
	trap 'rm -rf "$new"' EXIT
	password="$(/usr/bin/openssl rand -hex 32)"
	cat > "${new}/request.cnf" <<CNF
[req]
distinguished_name = name
x509_extensions = usage
prompt = no
[name]
CN = ${SIGNING_NAME}
[usage]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
CNF
	/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 7300 \
		-config "${new}/request.cnf" -keyout "${new}/key.pem" -out "${new}/cert.pem" 2>/dev/null
	security create-keychain -p "$password" "${new}/signing.keychain-db"
	security set-keychain-settings "${new}/signing.keychain-db"
	security import "${new}/key.pem" -k "${new}/signing.keychain-db" -T /usr/bin/codesign >/dev/null
	security import "${new}/cert.pem" -k "${new}/signing.keychain-db" >/dev/null
	security set-key-partition-list -S apple-tool:,apple:,codesign: -s \
		-k "$password" "${new}/signing.keychain-db" >/dev/null
	print -r -- "$password" > "$SIGNING_PASSWORD"
	mv -f "${new}/signing.keychain-db" "$SIGNING_KEYCHAIN"
)

sign_app() {
	local identity
	security unlock-keychain -p "$(<"$SIGNING_PASSWORD")" "$SIGNING_KEYCHAIN"
	identity="$(security find-certificate -c "$SIGNING_NAME" -Z "$SIGNING_KEYCHAIN" | awk '/^SHA-1 hash:/ { print $3 }')"
	codesign --force --keychain "$SIGNING_KEYCHAIN" --sign "$identity" "$1"
	security lock-keychain "$SIGNING_KEYCHAIN"
	codesign --verify --deep --strict "$1"
}

agent_loaded() {
	launchctl print "$SERVICE" >/dev/null 2>&1
}

agent_field() {
	launchctl print "$SERVICE" 2>/dev/null | awk -v field="\t$1 = " 'index($0, field) == 1 { print substr($0, length(field) + 1) }'
}

unload_agent() {
	if agent_loaded; then
		launchctl bootout "$SERVICE" 2>/dev/null || true
		local i
		for ((i=0; i<100; i++)); do
			agent_loaded || return 0
			sleep 0.1
		done
		echo "Timed out unloading ${AGENT_LABEL}." >&2
		return 1
	fi
}

stop_running_instances() {
	python3 - "$$" <<'PY'
import os
import signal
import subprocess
import sys
import time

self_pid = int(sys.argv[1])
markers = (
    '/Cloud Only.app/Contents/MacOS/Cloud Only',
    '/CloudOnly.app/Contents/MacOS/CloudOnly',
)

def matching_pids():
    p = subprocess.run(['/bin/ps', '-axo', 'pid=,command='], capture_output=True, text=True)
    found = []
    for line in p.stdout.splitlines():
        parts = line.strip().split(None, 1)
        if len(parts) != 2 or not parts[0].isdigit():
            continue
        pid = int(parts[0])
        cmd = parts[1].strip()
        if pid == self_pid:
            continue
        if any(cmd.startswith(m) or m in cmd for m in markers):
            # Ignore one-shot CLI invocations if any are not the menu bar binary itself.
            if any(cmd.endswith(m) or (m + ' ') in cmd for m in markers):
                found.append(pid)
    return found

pids = matching_pids()
if not pids:
    sys.exit(0)
print(f"Stopping running Cloud Only instance(s): {', '.join(map(str, pids))}")
for pid in pids:
    try:
        os.kill(pid, signal.SIGTERM)
    except ProcessLookupError:
        pass
deadline = time.monotonic() + 5.0
while time.monotonic() < deadline and matching_pids():
    time.sleep(0.1)
stragglers = matching_pids()
if stragglers:
    for pid in stragglers:
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    kill_deadline = time.monotonic() + 2.0
    while time.monotonic() < kill_deadline and matching_pids():
        time.sleep(0.1)
PY
}

wait_for_agent() {
	local previous="" pid i
	for ((i=0; i<150; i++)); do
		pid="$(agent_field pid || true)"
		if [[ -n "$pid" && "$pid" == "$previous" ]]; then
			return 0
		fi
		previous="$pid"
		sleep 0.1
	done
	echo "Timed out waiting for ${AGENT_LABEL} to start." >&2
	return 1
}

mkdir -p "$APPS" "${HOME}/Library/LaunchAgents" "${HOME}/Library/Logs"

LOCK="${APPS}/.cloud-only-install.lock"
if ! /usr/bin/shlock -p "$$" -f "$LOCK"; then
	echo "Another Cloud Only installation is in progress." >&2
	exit 75
fi

STAGE=""
PLIST_TEMP=""
cleanup() {
	local rc=$?
	trap - EXIT
	set +e
	if [[ -n "$STAGE" ]]; then
		"$LSREGISTER" -u "$STAGE/Cloud Only.app" 2>/dev/null || true
		rm -rf "$STAGE"
	fi
	[[ -n "$PLIST_TEMP" ]] && rm -f "$PLIST_TEMP"
	rm -f "$LOCK"
	exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

# Hidden staging folder inside ~/Applications so Spotlight skips it and RENAME_SWAP stays on the same volume.
STAGE="$(mktemp -d "${APPS}/.cloud-only-install.XXXXXXXX")"
STAGED_APP="${STAGE}/Cloud Only.app"
DIGEST="$(source_digest)"

swift build --package-path "$PROJECT_DIR" --scratch-path "${STAGE}/swift" -c release
BIN_DIR="$(swift build --package-path "$PROJECT_DIR" --scratch-path "${STAGE}/swift" -c release --show-bin-path)"
BUILT_BINARY="${BIN_DIR}/CloudOnly"
if [[ ! -x "$BUILT_BINARY" ]]; then
	echo "Expected release binary at ${BUILT_BINARY} was not built." >&2
	exit 1
fi

mkdir -p "${STAGED_APP}/Contents/MacOS" "${STAGED_APP}/Contents/Resources"
cp "$BUILT_BINARY" "${STAGED_APP}/Contents/MacOS/Cloud Only"
cp "${PROJECT_DIR}/CloudOnly/Resources/AppIcon.icns" "${STAGED_APP}/Contents/Resources/AppIcon.icns"

cat > "${STAGED_APP}/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleDisplayName</key>
	<string>Cloud Only</string>
	<key>CFBundleExecutable</key>
	<string>Cloud Only</string>
	<key>CFBundleIdentifier</key>
	<string>${BUNDLE_ID}</string>
	<key>CFBundleIconFile</key>
	<string>AppIcon</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>Cloud Only</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>${VERSION}</string>
	<key>CFBundleVersion</key>
	<string>${BUILD}</string>
	<key>CloudOnlySourceDigest</key>
	<string>${DIGEST}</string>
	<key>LSApplicationCategoryType</key>
	<string>public.app-category.utilities</string>
	<key>LSMinimumSystemVersion</key>
	<string>15.0</string>
	<key>LSUIElement</key>
	<true/>
	<key>NSAppleEventsUsageDescription</key>
	<string>Cloud Only closes Finder windows that show iCloud Drive before cancelling iCloud's download queue; an open window re-queues the folder.</string>
	<key>NSHighResolutionCapable</key>
	<true/>
	<key>NSPrincipalClass</key>
	<string>NSApplication</string>
	<key>NSSupportsAutomaticGraphicsSwitching</key>
	<true/>
</dict>
</plist>
PLIST

xattr -cr "$STAGED_APP"
NEW_IDENTITY=0
if [[ ! -s "$SIGNING_KEYCHAIN" || ! -s "$SIGNING_PASSWORD" ]]; then
	create_signing_identity
	NEW_IDENTITY=1
fi
sign_app "$STAGED_APP"

# Unload launchd first so it cannot respawn the old binary while we stop processes and swap bundles.
unload_agent
stop_running_instances

publish_bundle "$STAGED_APP" "$APP"

# Remove exact alternate/legacy bundle paths and stale staging folders from prior interrupted runs.
for candidate in \
	"/Applications/Cloud Only.app" \
	"/Applications/CloudOnly.app" \
	"${APPS}/CloudOnly.app" \
	"${APPS}/Cloud Only.app.old" \
	"${APPS}/Cloud Only.app.bak"; do
	if [[ -e "$candidate" || -L "$candidate" ]]; then
		"$LSREGISTER" -u "$candidate" 2>/dev/null || true
		if rm -rf "$candidate" 2>/dev/null; then
			echo "Removed stale bundle: ${candidate}"
		else
			echo "Warning: stale bundle remains at ${candidate} (remove manually with elevated permissions)." >&2
		fi
	fi
done

for leftover in "${APPS}"/.cloud-only-install.*(N); do
	[[ "$leftover" == "$STAGE" || "$leftover" == "$LOCK" ]] && continue
	"$LSREGISTER" -u "${leftover}/Cloud Only.app" 2>/dev/null || true
	rm -rf "$leftover" 2>/dev/null || true
done

# Unregister any stale LaunchServices entries for Cloud Only other than $APP, then register $APP.
python3 - "$LSREGISTER" "$BUNDLE_ID" "$APP" <<'PY'
import os
import subprocess
import sys

lsregister, bundle_id, keep_app = sys.argv[1:]
keep_real = os.path.realpath(keep_app)
dump = subprocess.run([lsregister, '-dump'], capture_output=True, text=True, errors='replace').stdout
stale = []
for block in dump.split('--------------------------------------------------------------------------------'):
    if 'identifier:' not in block or bundle_id not in block:
        continue
    ident_match = False
    path = None
    for line in block.splitlines():
        stripped = line.strip()
        if stripped.startswith('identifier:'):
            if stripped.split(':', 1)[1].strip() == bundle_id:
                ident_match = True
        elif stripped.startswith('path:'):
            raw = stripped.split(':', 1)[1].strip()
            if raw.endswith(')') and ' (0x' in raw:
                raw = raw.rsplit(' (0x', 1)[0]
            path = raw
    if ident_match and path and os.path.realpath(path) != keep_real:
        stale.append(path)
for path in dict.fromkeys(stale):
    subprocess.run([lsregister, '-u', path], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
PY
"$LSREGISTER" -f "$APP" 2>/dev/null || true

PLIST_TEMP="$(mktemp "${HOME}/Library/LaunchAgents/.cloud-only-plist.XXXXXXXX")"
cat > "$PLIST_TEMP" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>${AGENT_LABEL}</string>
	<key>ProgramArguments</key>
	<array>
		<string>${BINARY}</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>ProcessType</key>
	<string>Background</string>
	<key>LowPriorityIO</key>
	<true/>
	<key>StandardOutPath</key>
	<string>${LOG}</string>
	<key>StandardErrorPath</key>
	<string>${LOG}</string>
</dict>
</plist>
PLIST
mv -f "$PLIST_TEMP" "$AGENT_PLIST"
PLIST_TEMP=""

# No StartInterval and no --sweep: nothing runs on a timer.
BTM_DISALLOWED=0
if /usr/bin/sfltool dumpbtm 2>/dev/null | grep -B 3 -A 3 -F "${AGENT_LABEL}" | grep -q 'disallowed'; then
	BTM_DISALLOWED=1
fi

if (( BTM_DISALLOWED )); then
	launchctl bootstrap "$DOMAIN" "$AGENT_PLIST" 2>/dev/null || true
	if ! wait_for_agent 2>/dev/null; then
		open -a "$APP"
		sleep 1
	fi
else
	launchctl bootstrap "$DOMAIN" "$AGENT_PLIST"
	wait_for_agent
fi

RUNNING_PID="$(agent_field pid || true)"
if [[ -z "$RUNNING_PID" ]]; then
	RUNNING_PID="$(/usr/bin/pgrep -f "/Cloud Only.app/Contents/MacOS/Cloud Only" | head -n 1 || true)"
fi
RUNNING_CMD=""
if [[ -n "$RUNNING_PID" ]]; then
	RUNNING_CMD="$(/bin/ps -o command= -p "$RUNNING_PID" 2>/dev/null | sed 's/^ *//' || true)"
fi
MTIME="$(/usr/bin/stat -f '%Sm' -t '%Y-%m-%d %H:%M:%S' "$BINARY" 2>/dev/null || echo unknown)"
BUNDLE_COUNT="$(python3 - "$APPS" <<'PY'
import os, sys
apps = sys.argv[1]
paths = [
    '/Applications/Cloud Only.app',
    '/Applications/CloudOnly.app',
    os.path.join(apps, 'Cloud Only.app'),
    os.path.join(apps, 'CloudOnly.app'),
]
print(sum(1 for p in paths if os.path.exists(p)))
PY
)"
LS_COUNT="$(python3 - "$LSREGISTER" "$BUNDLE_ID" <<'PY'
import subprocess, sys
lsregister, bundle_id = sys.argv[1:]
dump = subprocess.run([lsregister, '-dump'], capture_output=True, text=True, errors='replace').stdout
count = 0
for block in dump.split('--------------------------------------------------------------------------------'):
    for line in block.splitlines():
        s = line.strip()
        if s.startswith('identifier:') and s.split(':', 1)[1].strip() == bundle_id:
            count += 1
            break
print(count)
PY
)"

echo "Installed: ${APP} (v${VERSION} build ${BUILD}, digest ${DIGEST[1,12]}, binary ${MTIME})"
echo "Running:   PID ${RUNNING_PID:-none}: ${RUNNING_CMD:-not running} (LaunchAgent ${AGENT_LABEL})"
echo "Verified:  ${BUNDLE_COUNT} Cloud Only bundle(s) in Applications; ${LS_COUNT} LaunchServices entry(ies) for ${BUNDLE_ID}"
if (( BTM_DISALLOWED )); then
	echo "Warning:   macOS Login Items has '${AGENT_LABEL}' marked disallowed; enable 'Cloud Only' under System Settings > General > Login Items & Extensions > Allow in the Background so it starts automatically at login." >&2
fi
if (( NEW_IDENTITY )); then
	echo "Access:    new signing certificate; remove Cloud Only from Full Disk Access and add it once more. Later installs keep the grant."
fi
echo "Watchdog:  menu switch 'Undo iCloud's own downloads' (defaults key autoClearEnabled)"
echo "Manual:    '${BINARY}' --sweep | --clean-cache | --dedupe [--dry-run] [--reference <dir>] <folder>"
echo "Uninstall: launchctl bootout ${SERVICE} && rm '${AGENT_PLIST}'"
