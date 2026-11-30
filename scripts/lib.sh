#!/usr/bin/env bash
# Shared helpers for the demo scripts.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Re-exec the current script as root. In this WSL2 environment there is no
# passwordless sudo, so fall back to `wsl.exe -u root`. On a normal Linux box
# with passwordless sudo, that path is used instead.
require_root() {
    if [ "$(id -u)" -eq 0 ]; then
        return 0
    fi

    local script="$1"
    shift

    if command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
        exec sudo -E bash "$script" "$@"
    fi

    if command -v wsl.exe >/dev/null 2>&1 && [ -n "${WSL_DISTRO_NAME:-}" ]; then
        local quoted
        quoted="$(printf '%q ' "$script" "$@")"
        exec wsl.exe -d "$WSL_DISTRO_NAME" -u root -- bash -lc \
            "cd $(printf '%q' "$ROOT_DIR") && $quoted"
    fi

    echo "This script needs root. Re-run it with sudo." >&2
    exit 1
}

# Wait until a file contains a pattern, or fail.
wait_for_pattern() {
    local file="$1"
    local pattern="$2"
    local timeout="${3:-10}"
    local i
    for ((i = 0; i < timeout * 10; i++)); do
        if grep -q -- "$pattern" "$file" 2>/dev/null; then
            return 0
        fi
        sleep 0.1
    done
    return 1
}
