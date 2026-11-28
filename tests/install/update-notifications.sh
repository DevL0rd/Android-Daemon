#!/usr/bin/env bash
set -euo pipefail

REPO=$(cd "$(dirname "$0")/../.." && pwd)
ROOT=$(mktemp -d "${TMPDIR:-/var/tmp}/android-daemon-update-notifications.XXXXXX")
trap 'rm -rf "$ROOT"' EXIT
SHIMS="$ROOT/shims"
SUPPORT="$ROOT/support"
STATE_DIR="$ROOT/state"
CHECKOUT="$ROOT/checkout"
LOG="$STATE_DIR/update.log"
export HOME="$ROOT/home"
export CALLS="$ROOT/notifications.log"
failures=0

mkdir -p "$SHIMS" "$SUPPORT" "$STATE_DIR" "$HOME" "$CHECKOUT"
for tool in bash cat cut dirname find sha256sum sort sed flock tee rm mkdir readlink basename env uname head tr touch getent id git grep wc; do
    ln -s "$(command -v "$tool")" "$SHIMS/$tool"
done
cat >"$SHIMS/runuser" <<'SHIM'
#!/bin/bash
shift 3
shift 2
while [[ $1 == *=* ]]; do shift; done
exec "$@"
SHIM
cat >"$SHIMS/pacman" <<'SHIM'
#!/bin/bash
echo "python 3.14-1"
SHIM
cat >"$SHIMS/gdbus" <<'SHIM'
#!/bin/bash
if [[ -n ${GDBUS_FAILS:-} ]]; then
    echo "$GDBUS_FAILS" >&2
    exit 1
fi
printf '%s\n' "$*" >>"$CALLS"
SHIM
chmod +x "$SHIMS/runuser" "$SHIMS/pacman" "$SHIMS/gdbus"

cp "$REPO/packaging/lib.sh" "$REPO/packaging/system-update" "$SUPPORT/"
printf 'Target = python\n' >"$ROOT/update.hook"
sed -i "s|^UPDATE_HOOK=.*|UPDATE_HOOK=\"$ROOT/update.hook\"|" "$SUPPORT/lib.sh"
cat >"$SUPPORT/install" <<'SHIM'
#!/bin/bash
echo "the installer could not build the widgets"
exit 1
SHIM
chmod +x "$SUPPORT/install"
printf '%s\n%s\n' "$CHECKOUT" "$(id -un)" >"$STATE_DIR/source"
printf 'stale\n' >"$STATE_DIR/dependencies"
git -C "$CHECKOUT" init --quiet
git -C "$CHECKOUT" -c user.name=test -c user.email=test@example.invalid commit --quiet --allow-empty -m initial

check() {
    local description=$1
    shift
    if "$@"; then
        echo "  ok    $description"
    else
        echo "  FAIL  $description"
        failures=$((failures + 1))
    fi
}

notified() {
    grep -qF -- "$1" "$CALLS" 2>/dev/null
}

notifications() {
    [[ -f $CALLS ]] || { echo 0; return; }
    wc -l <"$CALLS"
}

update() {
    PATH="$SHIMS" LINUX_ANDROID_DAEMON_SUPPORT="$SUPPORT" UPDATE_SOURCE_STATE="$STATE_DIR/source" "$SUPPORT/system-update" 2>&1 | cat >"$ROOT/update.out" || true
}

echo "A failed system update"
update
check "it records the failure" test -s "$STATE_DIR/update-failed"
check "it notifies once" test "$(notifications)" = 1
check "the notification says the update failed" notified "Linux Android Daemon update failed"
check "the notification is critical" notified "<byte 2>"
check "the notification never expires" notified "{'urgency': <byte 2>} 0"
check "the notification names the log" notified "$LOG"
check "the notification names the retry" notified "run ./install.sh in $CHECKOUT"
check "the log holds the reason" grep -q "the installer could not build the widgets" "$LOG"
check "the failed marker holds the checkout and package fingerprint" test "$(wc -c <"$STATE_DIR/update-failed")" = 65

echo "A later update with the same inputs"
: >"$CALLS"
cp "$LOG" "$ROOT/first.log"
update
check "it is skipped" grep -q "last update failed for these inputs, skipping" "$ROOT/update.out"
check "the skip notifies once" test "$(notifications)" = 1
check "the skip notification says the update was skipped" notified "Linux Android Daemon update skipped"
check "the skip notification is critical" notified "{'urgency': <byte 2>} 0"
check "the skip notification names the log" notified "$LOG"
check "the skip notification names the retry" notified "run ./install.sh in $CHECKOUT"
check "the skip leaves the failure log" cmp -s "$LOG" "$ROOT/first.log"

echo "A changed system library"
cp "$STATE_DIR/update-failed" "$ROOT/first.failed"
cat >"$SHIMS/pacman" <<'SHIM'
#!/bin/bash
echo "python 3.15-1"
SHIM
: >"$CALLS"
update
check "it is tried again" notified "Linux Android Daemon update failed"
check "it is not skipped" test "$(grep -c 'last update failed' "$ROOT/update.out")" = 0
check "the failed marker follows the library versions" test "$(<"$STATE_DIR/update-failed")" != "$(<"$ROOT/first.failed")"

echo "A notification that cannot be sent"
rm -f "$STATE_DIR/update-failed"
: >"$CALLS"
GDBUS_FAILS="no notification service on the bus" update
check "the reason is logged" grep -q 'could not send the "Linux Android Daemon update failed" desktop notification: no notification service on the bus' "$ROOT/update.out"
check "the failure is still recorded" test -s "$STATE_DIR/update-failed"

if ((failures)); then
    echo "$failures check(s) failed"
    exit 1
fi
echo "All update notification checks passed."
