#!/bin/sh
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
TMPF=$(mktemp "${TMPDIR:-/tmp}/agy_qa_hook.XXXXXX")

# Fast stdin capture + pre-filter (~2ms on normal turns)
if ! cat > "$TMPF" 2>/dev/null; then
    rm -f "$TMPF"
    printf '{}\n'
    exit 0
fi

if ! grep -qi "/qa" "$TMPF" 2>/dev/null; then
    rm -f "$TMPF"
    printf '{}\n'
    exit 0
fi

if ! sh "$SCRIPT_DIR/fork-qa.sh" --hook-payload "$TMPF"; then
    rm -f "$TMPF"
    printf '{}\n'
    exit 0
fi
