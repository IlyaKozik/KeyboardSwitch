#!/bin/bash
# Run with bash KeyboardSwitch.sh on macOS. Leave existing hidutil remaps alone.
set -eu
if ! /usr/bin/xcode-select -p >/dev/null 2>&1; then
    echo "Install Apple Command Line Tools with xcode-select --install and retry."
    exit 1
fi
cd "$(dirname "$0")"
helper="$PWD/switch_host.py"
if [ ! -f "$helper" ]; then helper="$PWD/../switch_host.py"; fi
if [ ! -f "$helper" ]; then echo "Missing switch_host.py next to this script."; exit 1; fi
venv="$HOME/Library/Application Support/KeyboardSwitch/venv"
if [ ! -x "$venv/bin/python" ]; then python3 -m venv "$venv"; fi
if ! "$venv/bin/python" -c 'import hid' 2>/dev/null; then
    echo "Installing hidapi in the KeyboardSwitch environment..."
    "$venv/bin/python" -m pip install --only-binary=:all: 'hidapi>=0.15,<0.17'
fi
tmp=$(mktemp -d)
trap 'rm -f "$tmp/listen.c" "$tmp/listen"; rmdir "$tmp"' EXIT
cat > "$tmp/listen.c" <<'C'
#include <ApplicationServices/ApplicationServices.h>
#include <Carbon/Carbon.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <spawn.h>
#include <time.h>
#include <sys/wait.h>
#include <crt_externs.h>

static int pending, queued;
static CFMachPortRef tap;
static double now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec / 1e9;
}

static volatile sig_atomic_t stopped;
static bool held, swallowed[3];
static void stop(int sig) { stopped = 1; }

static CGEventRef shortcut(CGEventTapProxy proxy, CGEventType type,
                           CGEventRef event, void *ctx) {
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        held = false;
        memset(swallowed, 0, sizeof swallowed);
        pending = 0;
        CGEventTapEnable(tap, true);
        return event;
    }
    int key = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
    bool down = type == kCGEventKeyDown;
    if (key == kVK_F18) {
        held = down;
        return NULL;
    }
    int keys[] = { kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3 };
    for (int i = 0; i < 3; i++) {
        if (key != keys[i]) continue;
        if (swallowed[i]) {
            if (!down) swallowed[i] = false;
            return NULL;
        }
        if (held && down && !CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat)) {
            swallowed[i] = true;
            pending = i+1;
            return NULL;
        }
    }
    return event;
}

int main(int argc, char **argv) {
    CGEventMask mask = CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit(kCGEventKeyUp);
    tap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap,
        kCGEventTapOptionDefault, mask, shortcut, NULL);
    if (!tap) {
        puts("Allow Terminal in System Settings > Privacy & Security > Accessibility, then restart Terminal.");
        return 1;
    }
    CFRunLoopSourceRef source = CFMachPortCreateRunLoopSource(NULL, tap, 0);
    CFRunLoopAddSource(CFRunLoopGetCurrent(), source, kCFRunLoopCommonModes);
    signal(SIGINT, stop);
    signal(SIGTERM, stop);
    signal(SIGHUP, stop);
    puts("Hold Caps Lock and press 1, 2 or 3. Ctrl+C stops listening.");
    pid_t worker = 0;
    double deadline = 0;
    while (!stopped) {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.04, false);
        if (worker && waitpid(worker, NULL, WNOHANG) == worker) worker = 0;
        // Bound even a native HID call that never returns. Only stop our helper.
        if (worker > 0 && deadline && now() >= deadline) {
            kill(worker, SIGKILL);
            deadline = 0;
            puts("Four-second limit reached. Switch unconfirmed.");
            fflush(stdout);
        }
        if (pending && !held && !swallowed[0] && !swallowed[1] && !swallowed[2]) {
            queued = pending;
            pending = 0;
        }
        // Supersede stale work without blocking the event tap on waitpid.
        if (queued && worker > 0 && deadline) {
            kill(worker, SIGKILL);
            deadline = 0;
        }
        if (queued && !worker && !stopped) {
            char channel[] = { '0' + queued, 0 };
            char *args[] = {argv[1], argv[2], channel, NULL};
            printf("Requesting channel %d\n", queued);
            fflush(stdout);
            queued = 0;
            deadline = now() + 3.95;
            int err = posix_spawn(&worker, argv[1], NULL, NULL, args, *_NSGetEnviron());
            if (err) { worker = 0; puts(strerror(err)); }
        }
    }
    if (worker > 0) kill(worker, SIGKILL);
    return 0;
}
C
/usr/bin/clang "$tmp/listen.c" -framework ApplicationServices -framework Carbon -o "$tmp/listen"
"$venv/bin/python" - "$tmp/listen" "$helper" <<'PY'
import fcntl
import json
import re
import signal
import subprocess
import sys
from pathlib import Path

SRC = "HIDKeyboardModifierMappingSrc"
DST = "HIDKeyboardModifierMappingDst"
shortcut = {SRC: 0x700000039, DST: 0x70000006D}
command = ["/usr/bin/hidutil", "property"]


def parse(raw):
    raw = raw.strip()
    if raw in ("(null)", "null"):
        return []
    try:
        rows = json.loads(raw)
    except ValueError:
        # Default hidutil output uses Apple's parenthesized property-list syntax.
        if not (raw.startswith("(") and raw.endswith(")")):
            raise ValueError("Unrecognized hidutil output")
        rows = []
        for obj in re.split(r"\}\s*,\s*\{", raw[1:-1].strip()):
            if not obj:
                continue
            row = {}
            for field in obj.strip("{} \t\r\n").strip().rstrip(";").split(";"):
                key, value = field.split("=")
                row[key.strip().strip('"')] = int(value.strip().strip('"'), 0)
            rows.append(row)
    if not isinstance(rows, list) or not all(
        isinstance(r, dict) and set(r) == {SRC, DST} and
        all(type(v) is int for v in r.values()) for r in rows
    ):
        raise ValueError("Unexpected mapping fields")
    return rows


def read():
    raw = subprocess.check_output(command + ["--get", "UserKeyMapping"], text=True)
    try:
        return parse(raw)
    except ValueError:
        sys.exit("Cannot interpret UserKeyMapping. No overwrite attempted.\n" + raw)


def write(rows):
    subprocess.run(command + ["--set", json.dumps({"UserKeyMapping": rows})],
                   check=True, stdout=subprocess.DEVNULL)


def run():
    rows = read()
    if any(r != shortcut and (r[SRC] in shortcut.values() or r[DST] in shortcut.values())
           for r in rows):
        sys.exit("Another mapping uses Caps Lock or F18. Left unchanged.\n" + str(rows))
    # Adopt an identical Caps Lock -> F18 left by an interrupted listener.
    others = [r for r in rows if r != shortcut]
    child = None
    stopping = False

    def stop(sig, frame):
        nonlocal stopping
        stopping = True
        if child is not None and child.poll() is None:
            child.terminate()

    for sig in (signal.SIGINT, signal.SIGHUP, signal.SIGTERM):
        signal.signal(sig, stop)
    try:
        if shortcut not in rows:
            write(others + [shortcut])
        else:
            print("Reusing Caps Lock -> F18. This mapping will be removed on exit.", flush=True)
        if shortcut not in read():
            sys.exit("Caps Lock remap failed. Check Terminal Input Monitoring access.")
        if not stopping:
            child = subprocess.Popen([sys.argv[1], sys.executable, sys.argv[2]])
            if stopping:
                child.terminate()
            return child.wait()
    finally:
        current = read()
        if shortcut in current:
            write([r for r in current if r != shortcut])


lock = open(Path(sys.prefix).parent / "listener.lock", "a")
try:
    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    sys.exit("KeyboardSwitch is already running. Stop it with Ctrl+C first.")
try:
    sys.exit(run())
except subprocess.CalledProcessError:
    sys.exit("hidutil failed. Check Terminal permissions and the Caps Lock mapping.")
PY
