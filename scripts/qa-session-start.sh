#!/bin/sh
set -eu

# Zero-overhead fast path (~1ms) for all normal agy sessions
if [ -z "${AGY_QA_CONTEXT_FILE:-}" ] || [ ! -f "$AGY_QA_CONTEXT_FILE" ]; then
    printf '{}\n'
    exit 0
fi

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

has_real_python3() {
    PY_PATH=$(command -v python3 2>/dev/null || true)
    [ -n "$PY_PATH" ] || return 1
    case "$(uname -s 2>/dev/null || true)" in
        Darwin)
            # Avoid triggering the macOS Xcode CLT installer stub at /usr/bin/python3
            if [ "$PY_PATH" = "/usr/bin/python3" ]; then
                xcode-select -p >/dev/null 2>&1 || return 1
            fi
            ;;
        MINGW*|MSYS*|CYGWIN*)
            case "$PY_PATH" in
                *WindowsApps*) return 1 ;;
            esac
            ;;
    esac
    return 0
}

if has_real_python3; then
    python3 "$SCRIPT_DIR/qa-lib.py" session-start || printf '{}\n'
elif command -v node >/dev/null 2>&1; then
    node "$SCRIPT_DIR/qa-lib.mjs" session-start || printf '{}\n'
else
    printf '{}\n'
fi
