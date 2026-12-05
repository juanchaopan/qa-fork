#!/bin/sh
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

HOOK_PAYLOAD=""
WORK_DIR=""
TRANSCRIPT_PATH=""
ARTIFACT_DIR=""
ORIG_CONV_ID="${ANTIGRAVITY_CONVERSATION_ID:-}"
MODEL_ARG=""
INITIAL_QUESTION=""
NEW_WINDOW="0"
NO_REMOTE_CONTROL="0"
KEEP_SESSION="0"
INLINE_FROM_LATEST="0"
INSTALL_HOTKEY="0"
UNINSTALL_HOTKEY="0"
HOTKEY_COMBO=""
DRY_RUN="0"

while [ "$#" -gt 0 ]; do
    case "$1" in
        --hook-payload)
            HOOK_PAYLOAD="${2:-}"; shift 2 ;;
        --work-dir)
            WORK_DIR="${2:-}"; shift 2 ;;
        --transcript)
            TRANSCRIPT_PATH="${2:-}"; shift 2 ;;
        --model)
            MODEL_ARG="${2:-}"; shift 2 ;;
        --question)
            INITIAL_QUESTION="${2:-}"; shift 2 ;;
        --new-window)
            NEW_WINDOW="1"; shift ;;
        --no-remote-control)
            NO_REMOTE_CONTROL="1"; shift ;;
        --keep)
            KEEP_SESSION="1"; shift ;;
        --inline-from-latest)
            INLINE_FROM_LATEST="1"; shift ;;
        --install-hotkey)
            INSTALL_HOTKEY="1"; shift ;;
        --uninstall-hotkey)
            UNINSTALL_HOTKEY="1"; shift ;;
        --key)
            HOTKEY_COMBO="${2:-}"; shift 2 ;;
        --dry-run)
            DRY_RUN="1"; shift ;;
        *)
            shift ;;
    esac
done

has_real_python3() {
    PY_PATH=$(command -v python3 2>/dev/null || true)
    [ -n "$PY_PATH" ] || return 1
    case "$(uname -s 2>/dev/null || true)" in
        Darwin)
            if [ "$PY_PATH" = "/usr/bin/python3" ]; then
                xcode-select -p >/dev/null 2>&1 || return 1
            fi
            ;;
        MINGW*|MSYS*|CYGWIN*)
            # Skip Windows Store python3 stub during local tests
            case "$PY_PATH" in
                *WindowsApps*) return 1 ;;
            esac
            ;;
    esac
    return 0
}

LIB_RUNNER=""
if has_real_python3; then
    LIB_RUNNER="python3"
elif command -v node >/dev/null 2>&1; then
    LIB_RUNNER="node"
fi

run_lib() {
    if [ "$LIB_RUNNER" = "python3" ]; then
        python3 "$SCRIPT_DIR/qa-lib.py" "$@"
    elif [ "$LIB_RUNNER" = "node" ]; then
        node "$SCRIPT_DIR/qa-lib.mjs" "$@"
    else
        return 1
    fi
}

sh_single_quote() {
    printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

applescript_escape() {
    printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

IS_HOOK_MODE="0"
if [ -n "$HOOK_PAYLOAD" ]; then
    IS_HOOK_MODE="1"
    if [ -z "$LIB_RUNNER" ]; then
        rm -f "$HOOK_PAYLOAD"
        printf '{}\n'
        exit 0
    fi
    QA_ACTION="passthrough"
    PARSED_VARS=$(run_lib parse-hook-sh "$HOOK_PAYLOAD" || printf "QA_ACTION='passthrough'\n")
    eval "$PARSED_VARS"
    if [ "$QA_ACTION" != "run" ]; then
        printf '{}\n'
        exit 0
    fi
fi

if [ "$INSTALL_HOTKEY" = "1" ] || [ "$UNINSTALL_HOTKEY" = "1" ]; then
    if [ "$UNINSTALL_HOTKEY" = "1" ]; then
        INST_OUT=$(sh "$SCRIPT_DIR/install-hotkey.sh" --uninstall 2>&1 || true)
    elif [ -n "$HOTKEY_COMBO" ]; then
        INST_OUT=$(sh "$SCRIPT_DIR/install-hotkey.sh" --key "$HOTKEY_COMBO" 2>&1 || true)
    else
        INST_OUT=$(sh "$SCRIPT_DIR/install-hotkey.sh" 2>&1 || true)
    fi
    if [ "$IS_HOOK_MODE" = "1" ]; then
        run_lib terminate-json "$INST_OUT"
    else
        printf '%s\n' "$INST_OUT"
    fi
    exit 0
fi

APP_DATA_DIR="${ANTIGRAVITY_APP_DATA_DIR:-$HOME/.gemini/antigravity-cli}"
AGY_BIN=$(command -v agy 2>/dev/null || printf 'agy')

if [ "$INLINE_FROM_LATEST" = "1" ] && [ -z "$TRANSCRIPT_PATH" ] && [ -n "$LIB_RUNNER" ]; then
    QA_CANCELED="0"
    TARGET_FILTER_DIR="$WORK_DIR"
    if [ -z "$TARGET_FILTER_DIR" ]; then
        TARGET_FILTER_DIR=$(pwd)
    fi
    LATEST_VARS=$(run_lib pick-main-sh "$APP_DATA_DIR" "$AGY_BIN" "$DRY_RUN" "$TARGET_FILTER_DIR" || true)
    eval "$LATEST_VARS"
    if [ "$QA_CANCELED" = "1" ]; then
        exit 0
    fi
fi

if [ -z "$WORK_DIR" ] || [ ! -d "$WORK_DIR" ]; then
    WORK_DIR=$(pwd)
fi

if [ -z "$ARTIFACT_DIR" ] && [ -n "$ORIG_CONV_ID" ]; then
    ARTIFACT_DIR="$APP_DATA_DIR/brain/$ORIG_CONV_ID"
fi

if [ -z "$TRANSCRIPT_PATH" ] && [ -n "$ARTIFACT_DIR" ]; then
    TRANSCRIPT_PATH="$ARTIFACT_DIR/.system_generated/logs/transcript.jsonl"
fi

if [ -n "$ARTIFACT_DIR" ]; then
    SCRATCH_DIR="$ARTIFACT_DIR/scratch"
else
    SCRATCH_DIR="${TMPDIR:-/tmp}/agy-qa-fork"
fi
mkdir -p "$SCRATCH_DIR"

RESOLVED_MODEL="${MODEL_ARG:-gemini-4-hydrogen-low}"
STAMP=$(date +%Y%m%d_%H%M%S)_$$
CONTEXT_FILE="$SCRATCH_DIR/qa-context-$STAMP.md"

if [ -n "$LIB_RUNNER" ]; then
    PROMPT_CHARS=$(run_lib build-handoff "$CONTEXT_FILE" "$TRANSCRIPT_PATH" "$ORIG_CONV_ID" "$WORK_DIR" "$ARTIFACT_DIR" "$INITIAL_QUESTION")
else
    cat > "$CONTEXT_FILE" <<EOF
# Independent Q&A Fork of Main Conversation
- Original Conversation ID: \`$ORIG_CONV_ID\`
- Workspace Directory: \`$WORK_DIR\`
- Compact Transcript: \`$TRANSCRIPT_PATH\`

Read the transcript file above to answer the user's follow-up questions in read-only mode.
EOF
    PROMPT_CHARS=$(wc -c < "$CONTEXT_FILE" | tr -d ' ')
fi

# ==============================================================================
# Inline Hotkey Mode (e.g. triggered directly inside a new tmux/terminal split)
# ==============================================================================
if [ "$INLINE_FROM_LATEST" = "1" ]; then
    if [ "$DRY_RUN" = "1" ]; then
        rm -f "$CONTEXT_FILE"
        printf '{"dryRun":true,"mode":"inline-from-latest","originalConversationId":"%s","transcriptPath":"%s","model":"%s","promptChars":%s,"libRunner":"%s"}\n' \
            "$ORIG_CONV_ID" "$TRANSCRIPT_PATH" "$RESOLVED_MODEL" "${PROMPT_CHARS:-0}" "$LIB_RUNNER"
        exit 0
    fi

    cd "$WORK_DIR"
    export AGY_QA_CONTEXT_FILE="$CONTEXT_FILE"
    set +e
    if [ "$NO_REMOTE_CONTROL" = "1" ]; then
        "$AGY_BIN" --model "$RESOLVED_MODEL"
    else
        "$AGY_BIN" --model "$RESOLVED_MODEL" --remote-control
    fi
    AGY_EXIT=$?
    set -e
    unset AGY_QA_CONTEXT_FILE

    if [ "$KEEP_SESSION" != "1" ] && [ -f "$CONTEXT_FILE.convid" ]; then
        QA_CONV_ID=$(tr -d '\r\n' < "$CONTEXT_FILE.convid" 2>/dev/null || true)
        if [ -n "$QA_CONV_ID" ]; then
            sleep 0.6 2>/dev/null || sleep 1
            if ! "$AGY_BIN" conversations clean --yes "$QA_CONV_ID" >/dev/null 2>&1; then
                sleep 1
                "$AGY_BIN" conversations clean --yes "$QA_CONV_ID" >/dev/null 2>&1 || true
            fi
        fi
    fi
    rm -f "$CONTEXT_FILE" "$CONTEXT_FILE.loaded" "$CONTEXT_FILE.convid"
    if [ "$AGY_EXIT" -ne 0 ]; then
        printf '\n[agy exited with code %s]\nPress Enter to close...' "$AGY_EXIT"
        read -r _ || true
    fi
    exit "$AGY_EXIT"
fi

# ==============================================================================
# Generate Self-Cleaning POSIX Launcher Script
# ==============================================================================
OS_NAME=$(uname -s 2>/dev/null || printf 'Linux')
LAUNCHER_EXT="sh"
if [ "$OS_NAME" = "Darwin" ]; then
    LAUNCHER_EXT="command"
fi
LAUNCHER_FILE="$SCRATCH_DIR/launch-qa-$STAMP.$LAUNCHER_EXT"

Q_WORK_DIR=$(sh_single_quote "$WORK_DIR")
Q_CTX=$(sh_single_quote "$CONTEXT_FILE")
Q_AGY=$(sh_single_quote "$AGY_BIN")
Q_MODEL=$(sh_single_quote "$RESOLVED_MODEL")

cat > "$LAUNCHER_FILE" <<EOF
#!/bin/sh
cd $Q_WORK_DIR || exit 1
export AGY_QA_CONTEXT_FILE=$Q_CTX
EOF

if [ "$NO_REMOTE_CONTROL" = "1" ]; then
    printf '%s --model %s\n' "$Q_AGY" "$Q_MODEL" >> "$LAUNCHER_FILE"
else
    printf '%s --model %s --remote-control\n' "$Q_AGY" "$Q_MODEL" >> "$LAUNCHER_FILE"
fi

cat >> "$LAUNCHER_FILE" <<EOF
AGY_EXIT=\$?
unset AGY_QA_CONTEXT_FILE
EOF

if [ "$KEEP_SESSION" != "1" ]; then
    cat >> "$LAUNCHER_FILE" <<EOF
if [ -f "$CONTEXT_FILE.convid" ]; then
    QA_CONV_ID=\$(tr -d '\\r\\n' < "$CONTEXT_FILE.convid" 2>/dev/null || true)
    if [ -n "\$QA_CONV_ID" ]; then
        sleep 0.6 2>/dev/null || sleep 1
        if ! $Q_AGY conversations clean --yes "\$QA_CONV_ID" >/dev/null 2>&1; then
            sleep 1
            $Q_AGY conversations clean --yes "\$QA_CONV_ID" >/dev/null 2>&1 || true
        fi
    fi
fi
EOF
fi

cat >> "$LAUNCHER_FILE" <<EOF
rm -f $Q_CTX "$CONTEXT_FILE.loaded" "$CONTEXT_FILE.convid" "\$0"
if [ "\$AGY_EXIT" -ne 0 ]; then
    printf '\\n[agy exited with code %s]\\nPress Enter to close...' "\$AGY_EXIT"
    read -r _ || true
fi
exit "\$AGY_EXIT"
EOF

chmod +x "$LAUNCHER_FILE" 2>/dev/null || true

# ==============================================================================
# Detect Terminal & Launch (tmux / zellij / kitty / wezterm / WSL / macOS / Linux)
# ==============================================================================
detect_terminal_mode() {
    if [ -n "${TMUX:-}" ] && command -v tmux >/dev/null 2>&1; then
        if [ "$NEW_WINDOW" = "1" ]; then printf 'tmux-new-window'; else printf 'tmux-split-pane'; fi
        return
    fi
    if [ -n "${ZELLIJ:-}" ] && command -v zellij >/dev/null 2>&1; then
        printf 'zellij-split-pane'
        return
    fi
    if [ -n "${WEZTERM_PANE:-}" ] && command -v wezterm >/dev/null 2>&1 && [ "$NEW_WINDOW" != "1" ]; then
        printf 'wezterm-split-pane'
        return
    fi
    if [ -n "${KITTY_WINDOW_ID:-}" ] && command -v kitty >/dev/null 2>&1 && [ "$NEW_WINDOW" != "1" ]; then
        printf 'kitty-split-pane'
        return
    fi
    # WSL running inside Windows Terminal
    if [ -n "${WT_SESSION:-}" ] && command -v wt.exe >/dev/null 2>&1; then
        if [ "$NEW_WINDOW" = "1" ]; then printf 'wsl-wt-new-window'; else printf 'wsl-wt-split-pane'; fi
        return
    fi
    if [ "$OS_NAME" = "Darwin" ]; then
        if [ "${TERM_PROGRAM:-}" = "iTerm.app" ] && command -v osascript >/dev/null 2>&1; then
            if [ "$NEW_WINDOW" = "1" ]; then printf 'macos-iterm2-window'; else printf 'macos-iterm2-split'; fi
            return
        fi
        printf 'macos-terminal-app'
        return
    fi
    for term in gnome-terminal konsole xfce4-terminal alacritty ghostty kitty wezterm foot tilix x-terminal-emulator xterm; do
        if command -v "$term" >/dev/null 2>&1; then
            printf 'linux-%s' "$term"
            return
        fi
    done
    printf 'unsupported-headless'
}

TERMINAL_MODE=$(detect_terminal_mode)

if [ "$DRY_RUN" = "1" ]; then
    rm -f "$LAUNCHER_FILE" "$CONTEXT_FILE"
    printf '{"dryRun":true,"os":"%s","terminalMode":"%s","model":"%s","remoteControl":%s,"autoCleanOnExit":%s,"workDir":"%s","transcriptPath":"%s","promptChars":%s,"libRunner":"%s"}\n' \
        "$OS_NAME" \
        "$TERMINAL_MODE" \
        "$RESOLVED_MODEL" \
        "$([ "$NO_REMOTE_CONTROL" = "1" ] && printf 'false' || printf 'true')" \
        "$([ "$KEEP_SESSION" = "1" ] && printf 'false' || printf 'true')" \
        "$WORK_DIR" \
        "$TRANSCRIPT_PATH" \
        "${PROMPT_CHARS:-0}" \
        "$LIB_RUNNER"
    exit 0
fi

Q_LAUNCHER=$(sh_single_quote "$LAUNCHER_FILE")
LAUNCH_OK="0"

case "$TERMINAL_MODE" in
    tmux-split-pane)
        tmux split-window -h -c "$WORK_DIR" "sh $Q_LAUNCHER" && LAUNCH_OK="1"
        ;;
    tmux-new-window)
        tmux new-window -c "$WORK_DIR" -n "QA Fork" "sh $Q_LAUNCHER" && LAUNCH_OK="1"
        ;;
    zellij-split-pane)
        zellij run --direction right --cwd "$WORK_DIR" --close-on-exit -- sh "$LAUNCHER_FILE" && LAUNCH_OK="1"
        ;;
    wezterm-split-pane)
        wezterm cli split-pane --right --cwd "$WORK_DIR" -- sh "$LAUNCHER_FILE" >/dev/null 2>&1 && LAUNCH_OK="1"
        ;;
    kitty-split-pane)
        kitty @ launch --type=window --cwd="$WORK_DIR" sh "$LAUNCHER_FILE" >/dev/null 2>&1 && LAUNCH_OK="1"
        ;;
    wsl-wt-split-pane)
        wt.exe -w 0 split-pane -V --title "QA Fork" wsl.exe --cd "$WORK_DIR" sh "$LAUNCHER_FILE" >/dev/null 2>&1 && LAUNCH_OK="1"
        ;;
    wsl-wt-new-window)
        wt.exe -w new new-tab --title "QA Fork" wsl.exe --cd "$WORK_DIR" sh "$LAUNCHER_FILE" >/dev/null 2>&1 && LAUNCH_OK="1"
        ;;
    macos-iterm2-split)
        AS_CMD=$(applescript_escape "sh $Q_LAUNCHER")
        if osascript -e "tell application \"iTerm2\" to tell current session of current window to split vertically with default profile command \"$AS_CMD\"" >/dev/null 2>&1; then
            LAUNCH_OK="1"
        else
            TERMINAL_MODE="macos-terminal-app"
            open -a Terminal "$LAUNCHER_FILE" >/dev/null 2>&1 && LAUNCH_OK="1"
        fi
        ;;
    macos-iterm2-window)
        AS_CMD=$(applescript_escape "sh $Q_LAUNCHER")
        if osascript -e "tell application \"iTerm2\" to create window with default profile command \"$AS_CMD\"" >/dev/null 2>&1; then
            LAUNCH_OK="1"
        else
            TERMINAL_MODE="macos-terminal-app"
            open -a Terminal "$LAUNCHER_FILE" >/dev/null 2>&1 && LAUNCH_OK="1"
        fi
        ;;
    macos-terminal-app)
        open -a Terminal "$LAUNCHER_FILE" >/dev/null 2>&1 && LAUNCH_OK="1"
        ;;
    linux-gnome-terminal)
        nohup gnome-terminal --working-directory="$WORK_DIR" -- sh "$LAUNCHER_FILE" >/dev/null 2>&1 &
        LAUNCH_OK="1"
        ;;
    linux-konsole)
        nohup konsole --workdir "$WORK_DIR" -e sh "$LAUNCHER_FILE" >/dev/null 2>&1 &
        LAUNCH_OK="1"
        ;;
    linux-xfce4-terminal)
        nohup xfce4-terminal --working-directory="$WORK_DIR" -e "sh $Q_LAUNCHER" >/dev/null 2>&1 &
        LAUNCH_OK="1"
        ;;
    linux-alacritty)
        nohup alacritty --working-directory "$WORK_DIR" -e sh "$LAUNCHER_FILE" >/dev/null 2>&1 &
        LAUNCH_OK="1"
        ;;
    linux-ghostty)
        nohup ghostty --working-directory="$WORK_DIR" -e sh "$LAUNCHER_FILE" >/dev/null 2>&1 &
        LAUNCH_OK="1"
        ;;
    linux-kitty)
        nohup kitty --directory "$WORK_DIR" sh "$LAUNCHER_FILE" >/dev/null 2>&1 &
        LAUNCH_OK="1"
        ;;
    linux-wezterm)
        nohup wezterm start --cwd "$WORK_DIR" -- sh "$LAUNCHER_FILE" >/dev/null 2>&1 &
        LAUNCH_OK="1"
        ;;
    linux-foot)
        nohup foot -D "$WORK_DIR" sh "$LAUNCHER_FILE" >/dev/null 2>&1 &
        LAUNCH_OK="1"
        ;;
    linux-tilix)
        nohup tilix -w "$WORK_DIR" -e "sh $Q_LAUNCHER" >/dev/null 2>&1 &
        LAUNCH_OK="1"
        ;;
    linux-x-terminal-emulator)
        nohup x-terminal-emulator -e sh "$LAUNCHER_FILE" >/dev/null 2>&1 &
        LAUNCH_OK="1"
        ;;
    linux-xterm)
        nohup xterm -e sh "$LAUNCHER_FILE" >/dev/null 2>&1 &
        LAUNCH_OK="1"
        ;;
    *)
        LAUNCH_OK="0"
        ;;
esac

if [ "$IS_HOOK_MODE" = "1" ]; then
    if [ "$LAUNCH_OK" = "1" ]; then
        RC_INFO=$([ "$NO_REMOTE_CONTROL" = "1" ] && printf 'Remote Control OFF' || printf 'Remote Control ON (open the URL in the side pane on your phone)')
        CLEAN_INFO=$([ "$KEEP_SESSION" = "1" ] && printf '--keep enabled (session retained on exit)' || printf 'type /exit in the side pane to auto-delete the temp session and close')
        MSG="Opened side Q&A companion with zero main-model tokens (model: $RESOLVED_MODEL | terminal: $TERMINAL_MODE | $RC_INFO | $CLEAN_INFO). Main session untouched."
    else
        MSG="No supported GUI terminal or multiplexer detected (tmux / iTerm2 / Terminal / gnome-terminal). Run manually in another terminal: sh $LAUNCHER_FILE"
    fi
    run_lib terminate-json "$MSG"
    exit 0
fi

printf '{"dryRun":false,"os":"%s","terminalMode":"%s","launched":%s,"model":"%s","launcherFile":"%s","contextFile":"%s"}\n' \
    "$OS_NAME" \
    "$TERMINAL_MODE" \
    "$([ "$LAUNCH_OK" = "1" ] && printf 'true' || printf 'false')" \
    "$RESOLVED_MODEL" \
    "$LAUNCHER_FILE" \
    "$CONTEXT_FILE"
