#!/usr/bin/env bash
#
# Install / verify dotfiles.
#
# Idempotent by design. For every tracked item:
#   missing            -> install it
#   identical to repo  -> report OK, touch nothing
#   differs from repo  -> report WHY and leave it alone unless --force
#
# The old version renamed whatever was there to <name>_old and copied over the
# top on every run. That silently accumulated 83 ~/.config/nvim_old.N
# directories and gave no way to tell an intentional local edit from drift.
#
# A manifest at ~/.local/share/dev-setup/manifest records the hash of each item
# as installed, which is what lets us distinguish:
#   REPO-NEWER  you still have exactly what this repo last installed, and the
#               repo has since moved on -- safe to update
#   LOCAL-EDIT  the file matches neither the repo nor what we installed, so
#               someone changed it by hand -- never clobbered without --force
#
# Written for bash 3.2 (macOS system bash).

set -uo pipefail

parent_path=$( cd "$(dirname "${BASH_SOURCE[0]}")" ; pwd -P )
REPO=$( cd "$parent_path/.." ; pwd -P )

DOTS="$REPO/dots"
BIN_SRC="$REPO/custom_setup_bin"
BIN_DEST="$HOME/.local/custom_setup_bin"
STATE_DIR="$HOME/.local/share/dev-setup"
MANIFEST="$STATE_DIR/manifest"

FORCE=0
CHECK=0
ONLY=""
LLM=""   # "" = keep this machine's current choice, 1 = enable, 0 = disable
LLM_MARKER="$HOME/.config/dev-setup/llm"

# generated/runtime files that live alongside config but are not config
EXCLUDES=( '.DS_Store' 'lazy-lock.json' 'tags' '.luarc.json' 'test.sh' )

usage() {
    cat <<USAGE
usage: setup-dots.sh [--check] [--force] [--only P] [--llm | --no-llm]

  (no flags)  install anything missing, update anything unchanged since our
              last install; report anything edited by hand
  --check     report only; change nothing
  --force     also overwrite hand-edited items (one timestamped backup is kept)
  --only P    restrict to items whose name contains P (repeatable-safe substring)
  --llm       enable LLM features on this machine (remembered for later runs)
  --no-llm    disable them again (your API key file is kept)

Hand-edited items are never overwritten without --force. Combine --force with
--only to apply one item at a time, e.g.
  ./scripts/setup-dots.sh --force --only .tmux.conf
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --force) FORCE=1 ;;
        --check|--dry-run) CHECK=1 ;;
        --only) shift; ONLY="${1:-}" ;;
        --llm) LLM=1 ;;
        --no-llm) LLM=0 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

[ -d "$DOTS" ] || { echo "no dots/ directory at $DOTS" >&2; exit 1; }
mkdir -p "$STATE_DIR"
touch "$MANIFEST"

# ── hashing ──────────────────────────────────────────────────────────────────
# Directories hash as the hash of their sorted per-file hashes, so a tree can
# be compared as a single value. Generated files are excluded or every nvim
# comparison would report a spurious difference from lazy-lock.json.
hash_path() {
    local p="$1"
    if [ -d "$p" ]; then
        local find_args=()
        local e
        for e in "${EXCLUDES[@]}"; do
            find_args+=( -not -name "$e" )
        done
        ( cd "$p" 2>/dev/null && \
          find . -type f "${find_args[@]}" -print 2>/dev/null \
            | LC_ALL=C sort \
            | while IFS= read -r f; do shasum -a 256 "$f" 2>/dev/null; done \
            | shasum -a 256 | cut -d' ' -f1 )
    elif [ -e "$p" ]; then
        shasum -a 256 "$p" 2>/dev/null | cut -d' ' -f1
    else
        echo ""
    fi
}

manifest_get() {
    awk -F'\t' -v k="$1" '$1==k {print $2; exit}' "$MANIFEST"
}

manifest_set() {
    local key="$1" val="$2" tmp
    tmp=$(mktemp)
    awk -F'\t' -v k="$key" '$1!=k' "$MANIFEST" > "$tmp" 2>/dev/null
    printf '%s\t%s\n' "$key" "$val" >> "$tmp"
    LC_ALL=C sort -o "$MANIFEST" "$tmp"
    rm -f "$tmp"
}

BACKUP_ROOT=""
backup_of() {
    local dest="$1"
    if [ -z "$BACKUP_ROOT" ]; then
        BACKUP_ROOT="$STATE_DIR/backup-$(date +%Y%m%d-%H%M%S)"
        mkdir -p "$BACKUP_ROOT"
    fi
    local rel="${dest#$HOME/}"
    mkdir -p "$BACKUP_ROOT/$(dirname "$rel")"
    cp -R "$dest" "$BACKUP_ROOT/$rel"
    echo "$BACKUP_ROOT/$rel"
}

# Is $1 one of $EXCLUDES (generated/runtime files that are not config)?
is_excluded() {
    local base e
    base=$(basename "$1")
    for e in "${EXCLUDES[@]}"; do
        [ "$base" = "$e" ] && return 0
    done
    return 1
}

# Make $dest match $src, writing ONLY the files whose contents differ.
#
# The old version replaced a directory wholesale (rm -rf, then cp -R). That
# re-stamped every file's mtime, so updating two files in ~/.config/nvim made
# a running nvim announce "Config Change Detected" for all of them and reload
# -- and it needed a stash dance to keep lazy-lock.json alive across the rm.
#
# Per file now:
#   in src, identical in dest   untouched (mtime and all)
#   in src, missing/different   copied
#   only in dest                removed, unless it is in $EXCLUDES (lazy-lock,
#                               helptags, ...): those belong to the machine
# A src file in $EXCLUDES is copied only when dest has none, so a new machine
# gets the repo's lazy-lock.json but an existing one keeps its own.
install_item() {
    local src="$1" dest="$2"
    mkdir -p "$(dirname "$dest")"

    if [ ! -d "$src" ]; then
        if [ -d "$dest" ]; then
            rm -rf "$dest"
        elif [ -f "$dest" ] && cmp -s "$src" "$dest"; then
            return 0
        fi
        cp "$src" "$dest"
        return
    fi

    if [ -e "$dest" ] && [ ! -d "$dest" ]; then
        rm -f "$dest"
    fi
    mkdir -p "$dest"

    local rel
    while IFS= read -r rel; do
        [ -n "$rel" ] || continue
        rel="${rel#./}"
        if [ -e "$dest/$rel" ] && is_excluded "$rel"; then
            continue
        fi
        if [ -f "$dest/$rel" ] && cmp -s "$src/$rel" "$dest/$rel"; then
            continue
        fi
        [ -d "$dest/$rel" ] && rm -rf "$dest/$rel"
        mkdir -p "$(dirname "$dest/$rel")"
        cp "$src/$rel" "$dest/$rel"
    done < <(cd "$src" && find . -type f)

    while IFS= read -r rel; do
        [ -n "$rel" ] || continue
        rel="${rel#./}"
        [ -e "$src/$rel" ] && continue
        is_excluded "$rel" && continue
        rm -f "$dest/$rel"
    done < <(cd "$dest" && find . -type f)

    # directories emptied by the removals above (never $dest itself)
    find "$dest" -mindepth 1 -type d -empty -delete 2>/dev/null
}

# Under an item that needs a decision, print the exact commands -- real paths,
# ready to copy -- rather than a template to fill in. Paths use ~ so they read
# naturally; unquoted ~ still expands when pasted. The --only argument is the
# item's label in single quotes, which always selects exactly that item.
SELF="$REPO/scripts/setup-dots.sh"
print_fix_cmds() {
    local src="$1" dest="$2" label="$3" kind="$4"
    local d="${dest/#$HOME/~}" s="${src/#$HOME/~}" me="${SELF/#$HOME/~}"
    local diffcmd="diff" e
    if [ -d "$src" ]; then
        # skip what setup itself ignores (lazy-lock.json, ...): otherwise the
        # comparison is noise about files that are never installed or judged
        diffcmd="diff -ru"
        for e in "${EXCLUDES[@]}"; do diffcmd="$diffcmd -x '$e'"; done
    fi
    case "$kind" in
        apply)
            printf '      apply now:      %s --only %s\n' "$me" "'$label'" ;;
        decide)
            printf '      see difference: %s %s %s\n' "$diffcmd" "$d" "$s"
            printf '      use repo copy:  %s --force --only %s\n' "$me" "'$label'"
            printf '      keep yours:     nothing to do\n' ;;
    esac
}

n_new=0; n_ok=0; n_updated=0; n_drift=0; n_blocked=0; n_untracked=0; n_skipped=0

# On a fresh Mac the Homebrew installer tells you to create ~/.zprofile holding
# just its `brew shellenv` line -- before this repo has ever run. That file is
# then UNTRACKED and would block our .zprofile, leaving the laptop with brew on
# PATH but none of our scripts. Our .zprofile runs `brew shellenv` itself, so a
# file containing nothing else (blank lines and comments aside) carries nothing
# we would lose and is safe to replace. Anything more and it is left alone.
is_homebrew_only_zprofile() {
    local f="$1" line seen=0
    [ -f "$f" ] || return 1
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line#"${line%%[![:space:]]*}"}"
        case "$line" in
            ''|'#'*) continue ;;
            'eval "$(/opt/homebrew/bin/brew shellenv)"'|'eval "$(/usr/local/bin/brew shellenv)"') seen=1 ;;
            'eval $(/opt/homebrew/bin/brew shellenv)'|'eval $(/usr/local/bin/brew shellenv)') seen=1 ;;
            *) return 1 ;;
        esac
    done < "$f"
    [ "$seen" -eq 1 ]
}

process() {
    local src="$1" dest="$2" label="$3"
    local hs hd hm
    if [ -n "$ONLY" ]; then
        case "$label" in
            *"$ONLY"*) ;;
            *) n_skipped=$((n_skipped+1)); return ;;
        esac
    fi
    hs=$(hash_path "$src")
    hd=$(hash_path "$dest")
    hm=$(manifest_get "$label")

    if [ ! -e "$dest" ]; then
        if [ "$CHECK" -eq 1 ]; then
            printf '  %-10s %s\n' 'NEW' "$label"
        else
            install_item "$src" "$dest"
            manifest_set "$label" "$hs"
            printf '  %-10s %s\n' 'INSTALLED' "$label"
        fi
        n_new=$((n_new+1)); return
    fi

    if [ "$hs" = "$hd" ]; then
        # already correct; record the hash if we had not tracked it before
        [ -n "$hm" ] || manifest_set "$label" "$hs"
        printf '  %-10s %s\n' 'OK' "$label"
        n_ok=$((n_ok+1)); return
    fi

    # differs -- decide whether it is our own stale install or a hand edit
    local why
    if [ -z "$hm" ]; then
        # We have no record of ever installing this, so we genuinely cannot
        # tell whether the difference is a hand edit or just a stale install
        # predating the manifest. Say so rather than guessing.
        why='UNTRACKED'
    elif [ "$hd" = "$hm" ]; then
        why='REPO-NEWER'
    else
        why='LOCAL-EDIT'
    fi

    local homebrew_stub=0
    if [ "$why" = 'UNTRACKED' ] && [ "$label" = '~/.zprofile' ] && is_homebrew_only_zprofile "$dest"; then
        homebrew_stub=1
        why='HOMEBREW-STUB'
    fi

    # REPO-NEWER is applied without --force: the file on disk still hashes
    # to exactly what we last installed, so nobody has edited it and there
    # is nothing of theirs to lose. Requiring --force for it meant a plain
    # ./run.sh never delivered repo updates at all. LOCAL-EDIT and UNTRACKED
    # still need --force: those may hold hand edits.
    if { [ "$FORCE" -eq 1 ] || [ "$homebrew_stub" -eq 1 ] || [ "$why" = 'REPO-NEWER' ]; } \
       && [ "$CHECK" -eq 0 ]; then
        local b
        b=$(backup_of "$dest")
        install_item "$src" "$dest"
        manifest_set "$label" "$hs"
        printf '  %-10s %s  (was %s; backup: %s)\n' 'UPDATED' "$label" "$why" "${b#$HOME/}"
        n_updated=$((n_updated+1)); return
    fi

    case "$why" in
        REPO-NEWER)
            printf '  %-10s %s  -- unchanged since our last install; a plain run updates it\n' "$why" "$label"
            print_fix_cmds "$src" "$dest" "$label" apply
            n_drift=$((n_drift+1)) ;;
        HOMEBREW-STUB)
            printf '  %-10s %s  -- only Homebrew'"'"'s shellenv line; ours runs it too, safe to replace\n' "$why" "$label"
            print_fix_cmds "$src" "$dest" "$label" apply
            n_drift=$((n_drift+1)) ;;
        UNTRACKED)
            printf '  %-10s %s  -- differs, never tracked; compare before applying\n' "$why" "$label"
            print_fix_cmds "$src" "$dest" "$label" decide
            n_untracked=$((n_untracked+1)) ;;
        *)
            printf '  %-10s %s  -- edited outside the repo; NOT touched\n' "$why" "$label"
            print_fix_cmds "$src" "$dest" "$label" decide
            n_blocked=$((n_blocked+1)) ;;
    esac
}

echo "dev-setup: dotfiles"
[ "$CHECK" -eq 1 ] && echo "(check mode -- nothing will be changed)"

# ── $HOME-level dotfiles (everything in dots/ except .config) ────────────────
for src in "$DOTS"/.* "$DOTS"/*; do
    [ -e "$src" ] || continue
    name=$(basename "$src")
    case "$name" in
        .|..|.config) continue ;;
        '*') continue ;;
    esac
    process "$src" "$HOME/$name" "~/$name"
done

# ── ~/.config entries ────────────────────────────────────────────────────────
if [ -d "$DOTS/.config" ]; then
    for src in "$DOTS"/.config/*; do
        [ -e "$src" ] || continue
        name=$(basename "$src")
        process "$src" "$HOME/.config/$name" "~/.config/$name"
    done
fi

# ── ~/.zshrc hook ────────────────────────────────────────────────────────────
# ~/.zshrc is the user's own file (PATH, env, tool init) and is NEVER replaced.
# We only ensure one guarded source line is present, because macOS /etc/zshrc
# resets HISTFILE/HISTSIZE/SAVEHIST after ~/.zprofile -- ~/.zshrc is the first
# place those values survive.
ensure_zshrc_hook() {
    local rc="$HOME/.zshrc"
    local marker='# >>> dev-setup >>>'
    if [ -f "$rc" ] && grep -qF "$marker" "$rc"; then
        printf '  %-10s %s\n' 'OK' '~/.zshrc hook'
        n_ok=$((n_ok+1))
        return
    fi
    if [ "$CHECK" -eq 1 ]; then
        printf '  %-10s %s\n' 'NEW' '~/.zshrc hook'
        n_new=$((n_new+1))
        return
    fi
    {
        printf '\n%s\n' "$marker"
        printf '%s\n' '[ -f "$HOME/.dev-setup.zsh" ] && source "$HOME/.dev-setup.zsh"'
        printf '%s\n' '# <<< dev-setup <<<'
    } >> "$rc"
    printf '  %-10s %s\n' 'INSTALLED' '~/.zshrc hook'
    n_new=$((n_new+1))
}

if [ -z "$ONLY" ] || case "~/.zshrc hook" in *"$ONLY"*) true ;; *) false ;; esac; then
    echo "dev-setup: shell hook"
    ensure_zshrc_hook
fi

# ── LLM features (opt-in) ───────────────────────────────────────────────────
# A marker file records the choice so a plain re-run keeps it. nvim reads the
# same marker (vim.g.llm_enabled) to decide whether to load minuet.
ensure_llm_marker() {
    local label='LLM features'
    if [ "$LLM" = 0 ]; then
        if [ ! -e "$LLM_MARKER" ]; then
            printf '  %-10s %s\n' 'OK' "$label (disabled)"
            n_ok=$((n_ok+1))
        elif [ "$CHECK" -eq 1 ]; then
            printf '  %-10s %s\n' 'DISABLE' "$label"
        else
            rm -f "$LLM_MARKER"
            printf '  %-10s %s  (API key file kept)\n' 'DISABLED' "$label"
        fi
        return
    fi
    if [ -e "$LLM_MARKER" ]; then
        printf '  %-10s %s\n' 'OK' "$label (enabled)"
        n_ok=$((n_ok+1)); return
    fi
    if [ "$LLM" != 1 ]; then
        printf '  %-10s %s  -- off; enable with --llm\n' 'SKIPPED' "$label"
        return
    fi
    if [ "$CHECK" -eq 1 ]; then
        printf '  %-10s %s\n' 'NEW' "$label"
        n_new=$((n_new+1)); return
    fi
    mkdir -p "$(dirname "$LLM_MARKER")"
    printf 'enabled by dev-setup on %s\n' "$(date +%Y-%m-%d)" > "$LLM_MARKER"
    printf '  %-10s %s\n' 'ENABLED' "$label"
    n_new=$((n_new+1))
}

# Sourced by ~/.dev-setup.zsh. Created once, empty, mode 600, and never
# rewritten after that: it holds real keys, so it is not tracked or compared.
ensure_secrets() {
    local label='secrets file (API keys)'
    local f="$HOME/.config/dev-setup/secrets.zsh"
    if [ -n "$ONLY" ]; then
        case "$label" in *"$ONLY"*) ;; *) return ;; esac
    fi
    if [ -e "$f" ]; then
        printf '  %-10s %s\n' 'OK' "$label"
        n_ok=$((n_ok+1)); return
    fi
    if [ "$CHECK" -eq 1 ]; then
        printf '  %-10s %s -> %s\n' 'NEW' "$label" "${f/#$HOME/~}"
        n_new=$((n_new+1)); return
    fi
    mkdir -p "$(dirname "$f")"
    ( umask 077; cat > "$f" <<'SECRETS'
# API keys -- sourced by ~/.dev-setup.zsh. Not in any repo; keep it mode 600.
# Uncomment what you have. nvim's AI completion uses Claude when
# ANTHROPIC_API_KEY is set (OpenAI otherwise), and falls back to local Ollama
# when offline or when neither is set.
# export ANTHROPIC_API_KEY=''
# export OPENAI_API_KEY=''
# export MINUET_CLOUD=openai                   # prefer OpenAI when both are set
# export MINUET_LOCAL_MODEL=qwen3.8-coder:latest
SECRETS
    )
    printf '  %-10s %s -> %s\n' 'INSTALLED' "$label" "${f/#$HOME/~}"
    n_new=$((n_new+1))
}

if [ -z "$ONLY" ] || case "LLM features" in *"$ONLY"*) true ;; *) false ;; esac; then
    echo "dev-setup: llm"
    ensure_llm_marker
    # in --check mode with --llm the marker is not written yet; ask what WOULD be
    if [ -e "$LLM_MARKER" ] || { [ "$LLM" = 1 ] && [ "$CHECK" -eq 1 ]; }; then
        ensure_secrets
    fi
fi

# ── global gitignore for Session.vim ────────────────────────────────────────
# vim-obsession writes Session.vim into each project dir so nvim can reopen its
# buffers. Without a global ignore that shows up as an untracked file in every
# repo you work in.
#
# Write to the file git ACTUALLY reads. core.excludesFile may be set by a
# system-level gitconfig (on this machine /usr/local/git/etc/gitconfig points it
# at ~/.gitignore), in which case ~/.config/git/ignore is never consulted.
ensure_git_ignore() {
    local label='global gitignore (Session.vim)'
    if [ -n "$ONLY" ]; then
        case "$label" in *"$ONLY"*) ;; *) return ;; esac
    fi
    local target
    target=$(git config --get core.excludesFile 2>/dev/null)
    if [ -n "$target" ]; then
        target="${target/#\~/$HOME}"
    else
        target="${XDG_CONFIG_HOME:-$HOME/.config}/git/ignore"
    fi

    if [ -f "$target" ] && grep -qxF 'Session.vim' "$target"; then
        printf '  %-10s %s\n' 'OK' "$label"
        n_ok=$((n_ok+1)); return
    fi
    if [ "$CHECK" -eq 1 ]; then
        printf '  %-10s %s -> %s\n' 'NEW' "$label" "${target/#$HOME/~}"
        n_new=$((n_new+1)); return
    fi
    mkdir -p "$(dirname "$target")"
    printf '\n# vim-obsession session files (dev-setup)\nSession.vim\n' >> "$target"
    printf '  %-10s %s -> %s\n' 'INSTALLED' "$label" "${target/#$HOME/~}"
    n_new=$((n_new+1))
}

echo "dev-setup: git"
ensure_git_ignore

# ── runtime scripts on PATH ──────────────────────────────────────────────────
if [ -d "$BIN_SRC" ]; then
    echo "dev-setup: bin"
    mkdir -p "$BIN_DEST"
    for src in "$BIN_SRC"/*; do
        [ -e "$src" ] || continue
        name=$(basename "$src")
        process "$src" "$BIN_DEST/$name" "bin/$name"
    done
    chmod -R +x "$BIN_DEST" 2>/dev/null
fi

echo
echo "installed=$n_new  ok=$n_ok  updated=$n_updated  repo-newer=$n_drift  untracked=$n_untracked  local-edit=$n_blocked  skipped=$n_skipped"
[ -n "$BACKUP_ROOT" ] && echo "backups: ${BACKUP_ROOT#$HOME/}"
echo "manifest: ${MANIFEST#$HOME/}"

if [ "$n_drift" -gt 0 ] || [ "$n_blocked" -gt 0 ] || [ "$n_untracked" -gt 0 ]; then
    echo
    echo "Nothing you edited was overwritten. The commands under each item above"
    echo "are ready to copy."
    exit 3
fi
exit 0
