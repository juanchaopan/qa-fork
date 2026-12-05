#!/bin/sh
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
FORK_SCRIPT="$SCRIPT_DIR/fork-qa.sh"
UNINSTALL="0"
KEY="M-Q"

while [ "$#" -gt 0 ]; do
    case "$1" in
        --uninstall) UNINSTALL="1"; shift ;;
        --key) KEY="${2:-M-Q}"; shift 2 ;;
        *) shift ;;
    esac
done

TMUX_CONF="$HOME/.tmux.conf"
MARK_START="# >>> antigravity-qa-fork >>>"
MARK_END="# <<< antigravity-qa-fork <<<"

remove_tmux_block() {
    if [ -f "$TMUX_CONF" ] && grep -qF "$MARK_START" "$TMUX_CONF" 2>/dev/null; then
        TMP_CONF=$(mktemp "${TMPDIR:-/tmp}/tmux_conf.XXXXXX")
        awk -v s="$MARK_START" -v e="$MARK_END" '
            $0 == s { skip = 1; next }
            $0 == e { skip = 0; next }
            !skip { print }
        ' "$TMUX_CONF" > "$TMP_CONF"
        mv "$TMP_CONF" "$TMUX_CONF"
        if [ -n "${TMUX:-}" ] && command -v tmux >/dev/null 2>&1; then
            tmux source-file "$TMUX_CONF" >/dev/null 2>&1 || true
        fi
        return 0
    fi
    return 1
}

if [ "$UNINSTALL" = "1" ]; then
    if remove_tmux_block; then
        printf 'UNINSTALLED: Removed Antigravity QA tmux binding from %s.\n' "$TMUX_CONF"
    else
        printf 'NOT_INSTALLED: No Antigravity QA block found in %s. If you added a manual binding in iTerm2/WezTerm/Kitty/Ghostty, remove it from that terminal config.\n' "$TMUX_CONF"
    fi
    exit 0
fi

INSTALLED_TMUX="0"
if command -v tmux >/dev/null 2>&1; then
    remove_tmux_block || true
    {
        printf '\n%s\n' "$MARK_START"
        printf '# Unified cross-platform hotkey: Alt+Shift+Q (no prefix) + prefix+Q fallback\n'
        printf 'bind-key -n %s split-window -h -c "#{pane_current_path}" "sh '\''%s'\'' --inline-from-latest"\n' "$KEY" "$FORK_SCRIPT"
        printf 'bind-key Q split-window -h -c "#{pane_current_path}" "sh '\''%s'\'' --inline-from-latest"\n' "$FORK_SCRIPT"
        printf '%s\n' "$MARK_END"
    } >> "$TMUX_CONF"
    if [ -n "${TMUX:-}" ]; then
        tmux source-file "$TMUX_CONF" >/dev/null 2>&1 || true
    fi
    INSTALLED_TMUX="1"
fi

if [ "$INSTALLED_TMUX" = "1" ]; then
    printf 'INSTALLED (tmux): Bound Alt+Shift+Q (%s, no prefix) and prefix+Q in %s.\n' "$KEY" "$TMUX_CONF"
else
    printf 'tmux not found. Add the unified Alt+Shift+Q hotkey to your terminal config:\n'
fi

cat <<EOF

Other terminals (unified Alt+Shift+Q / macOS Option+Shift+Q zero-trace hotkey):
- WezTerm (~/.wezterm.lua):
  { key = 'Q', mods = 'ALT|SHIFT', action = wezterm.action.SplitHorizontal { domain = 'CurrentPaneDomain', args = { 'sh', '$FORK_SCRIPT', '--inline-from-latest' } } }
- Kitty (~/.config/kitty/kitty.conf):
  map alt+shift+q launch --type=window --cwd=current sh "$FORK_SCRIPT" --inline-from-latest
- Ghostty (~/.config/ghostty/config):
  keybind = alt+shift+q=new_split:right
- macOS iTerm2 (Settings -> Keys -> Key Bindings -> + -> Option+Shift+Q -> Split Vertically with Default Profile / Run Command):
  sh "$FORK_SCRIPT" --inline-from-latest
  (Tip: enable "Left Option Key: Esc+" in iTerm2 Profile -> Keys so Option+Shift+Q does not type special characters.)
EOF
