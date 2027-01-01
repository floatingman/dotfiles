#!/usr/bin/env bash
# Simple theme toggle using new theme system
# Usage: toggle-theme.sh [light|dark|toggle]

THEME_STATE="${XDG_CACHE_HOME:-$HOME/.cache}/i3/current-theme"
# Prefer the active i3 include even when Kitty is on a different palette.
active=$(awk '$1=="include" && $2 ~ /\/(dark-)?themes\// {print $2; exit}' "$HOME/.config/i3/config")
case "${active##*/}" in
    gruvbox-*) pair=gruvbox;;
    nord-*) pair=nord;;
    github-*) pair=github;;
    *) case "$(readlink "$HOME/.config/kitty/current-theme.conf")" in
        */gruvbox-*.conf) pair=gruvbox;;
        */nord-*.conf) pair=nord;;
        *) pair=github;;
    esac;;
esac

get_current() {
    case "$active" in
        */dark-themes/*) echo dark;;
        */themes/*light*|*/themes/*latte) echo light;;
        *) cat "$THEME_STATE" 2>/dev/null || echo dark;;
    esac
}

# Determine target theme
case "${1:-toggle}" in
    light)
        target="light"
        ;;
    dark)
        target="dark"
        ;;
    toggle)
        current=$(get_current)
        if [[ "$current" == "light" ]]; then
            target="dark"
        else
            target="light"
        fi
        ;;
    *)
        echo "Usage: $0 [light|dark|toggle]"
        exit 1
        ;;
esac

# Use new theme switcher
~/.local/bin/theme "$pair" "$target" || exit 1

# The shared switcher reloads Kitty and pauses automatic changes.
mkdir -p "$(dirname "$THEME_STATE")"
echo "$target" > "$THEME_STATE"

# Notify
if command -v notify-send &> /dev/null; then
    notify-send "Theme" "Switched to $target theme
Wezterm: Ctrl+Shift+R"
fi
