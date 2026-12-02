#!/usr/bin/env bash

set -uo pipefail

# --llm / --no-llm as passed to run.sh; otherwise follow this machine's
# remembered choice (the marker setup-dots.sh writes).
LLM=0
[ -e "$HOME/.config/dev-setup/llm" ] && LLM=1
for a in "$@"; do
    case "$a" in
        --llm) LLM=1 ;;
        --no-llm) LLM=0 ;;
    esac
done

# Homebrew is a hard prerequisite: every tool below comes from it. Exiting 0
# here used to report success while installing nothing, after which run.sh
# cheerfully deployed configs referencing nvim/tmux/fzf that did not exist.
if ! command -v brew &> /dev/null; then
    # Apple Silicon and Intel install to different prefixes; pick up either if
    # brew is present but not yet on PATH (common on a fresh machine).
    for p in /opt/homebrew/bin/brew /usr/local/bin/brew; do
        if [ -x "$p" ]; then
            eval "$("$p" shellenv)"
            break
        fi
    done
fi

if ! command -v brew &> /dev/null; then
    cat >&2 <<'MSG'
Homebrew is required and was not found.

Install it, then re-run ./run.sh:
  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"

Afterwards make sure brew is on PATH (the installer prints the exact line;
on Apple Silicon it is: eval "$(/opt/homebrew/bin/brew shellenv)").
MSG
    exit 1
fi
echo "Homebrew found: $(command -v brew)"

echo "Installing dependencies..."

# Every install goes through try(), so a failed `brew install` is remembered
# and the script exits non-zero at the end. Previously a failure scrolled past
# and the last line still read "All dependencies are installed!", exit 0 --
# which made run.sh's "stop if dependencies failed" check unreachable.
# (A counter and a string rather than an array: bash 3.2 with set -u treats
# an empty array as unbound.)
N_FAILED=0
FAILED=""
try() {
    if ! "$@"; then
        N_FAILED=$((N_FAILED+1))
        FAILED="$FAILED
  - $*"
        return 1
    fi
}

# ── lazygit ──────────────────────────────────────────────────────────────────
if ! command -v lazygit &> /dev/null; then
    try brew install lazygit \
        && echo "lazygit installed."
else
    echo "lazygit already installed."
fi

# ── Neovim (ensure 0.12+) ─────────────────────────────────────────────────────
if ! command -v nvim &> /dev/null; then
    try brew install neovim \
        && echo "Neovim installed."
else
    echo "Neovim found — upgrading to ensure 0.12+..."
    brew upgrade neovim 2>/dev/null || echo "Neovim is already at the latest version."
fi

# ── tmux ─────────────────────────────────────────────────────────────────────
if ! command -v tmux &> /dev/null; then
    try brew install tmux \
        && echo "tmux installed."
else
    echo "tmux already installed."
fi

# ── git ──────────────────────────────────────────────────────────────────────
if ! command -v git &> /dev/null; then
    try brew install git \
        && echo "git installed."
else
    echo "git already installed."
fi

# ── ripgrep ──────────────────────────────────────────────────────────────────
if ! command -v rg &> /dev/null; then
    try brew install ripgrep \
        && echo "ripgrep installed."
else
    echo "ripgrep already installed."
fi

# ── fzf ──────────────────────────────────────────────────────────────────────
if ! command -v fzf &> /dev/null; then
    try brew install fzf \
        && echo "fzf installed."
else
    echo "fzf already installed."
fi

# ── Node.js (npm) ────────────────────────────────────────────────────────────
# Mason installs the Python and JS/TS language servers (pyright,
# typescript-language-server, prettier, tailwind, astro) with npm -- pyright is
# an npm package too. Without node every one of them failed on a fresh laptop.
# Any node already on PATH counts, nvm's included, so this never fights a
# version manager.
if ! command -v npm &> /dev/null; then
    try brew install node \
        && echo "Node.js installed."
else
    echo "Node.js already installed ($(command -v node))."
fi

# ── tree-sitter CLI (required by nvim-treesitter main branch to compile parsers)
# NOTE: the `tree-sitter` formula is library-only; the CLI is `tree-sitter-cli`.
if ! command -v tree-sitter &> /dev/null; then
    try brew install tree-sitter-cli \
        && echo "tree-sitter CLI installed."
else
    echo "tree-sitter CLI already installed."
fi

# ── Hack Nerd Font ────────────────────────────────────────────────────────────
# Used by Ghostty and Neovim (web-devicons, lualine icons, etc.)
# Installed by hand (downloaded .ttf files) counts too: `brew install` refuses
# to overwrite fonts it did not put there, and that refusal would stop run.sh.
if ! brew list --cask font-hack-nerd-font &> /dev/null \
   && ! ls "$HOME/Library/Fonts" /Library/Fonts 2>/dev/null | grep -q '^HackNerdFont'; then
    try brew install --cask font-hack-nerd-font \
        && echo "font-hack-nerd-font installed."
else
    echo "font-hack-nerd-font already installed."
fi

# ── Ghostty terminal emulator ─────────────────────────────────────────────────
# Installed from ghostty.org's .dmg counts too. Homebrew does not know about
# that copy, and `brew install --cask ghostty` then fails with "It seems there
# is already an App at '/Applications/Ghostty.app'" -- which, now that a failed
# install stops run.sh, would block the dotfiles over an app that is present.
if ! brew list --cask ghostty &> /dev/null \
   && [ ! -d /Applications/Ghostty.app ] && [ ! -d "$HOME/Applications/Ghostty.app" ]; then
    try brew install --cask ghostty \
        && echo "Ghostty installed."
else
    echo "Ghostty already installed."
fi

# ── Ollama (opt-in: local LLM for nvim AI completion when offline) ──────────
# Only with --llm. Models are NOT pulled here -- they are tens of GB. nvim
# uses whatever MINUET_LOCAL_MODEL names (default qwen3.8-coder:latest); pull
# it with `ollama pull <model>` if it is missing. --no-llm never uninstalls.
if [ "$LLM" -eq 1 ]; then
    if ! command -v ollama &> /dev/null; then
        try brew install ollama \
            && echo "Ollama installed. Start it with: brew services start ollama"
    else
        echo "Ollama already installed."
    fi
else
    echo "Ollama skipped (LLM features off; enable with ./run.sh --llm)."
fi

# ── TPM (tmux plugin manager) ─────────────────────────────────────────────────
# Needed by tmux-resurrect / tmux-continuum, which capture session state.
if [ ! -d "$HOME/.tmux/plugins/tpm" ]; then
    try git clone --depth 1 https://github.com/tmux-plugins/tpm "$HOME/.tmux/plugins/tpm" \
        && echo "TPM installed."
else
    echo "TPM already installed."
fi

# The plugins themselves (resurrect, continuum) are installed by run.sh AFTER
# setup-dots.sh: TPM reads the plugin list out of ~/.tmux.conf, which on a
# fresh machine does not exist yet at this point. Running it here failed with
# "FATAL: Tmux Plugin Manager not configured in tmux.conf" -- silenced by
# >/dev/null -- so the 15-minute auto-snapshot never ran on a new laptop.

echo ""
if [ "$N_FAILED" -gt 0 ]; then
    echo "$N_FAILED install(s) FAILED:$FAILED" >&2
    exit 1
fi
echo "All dependencies are installed!"
