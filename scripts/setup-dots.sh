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
DIFF=""
LLM=""   # "" = keep this machine's current choice, 1 = enable, 0 = disable
LLM_MARKER="$HOME/.config/dev-setup/llm"

# generated/runtime files that live alongside config but are not config
EXCLUDES=( '.DS_Store' 'lazy-lock.json' 'tags' '.luarc.json' 'test.sh' )

# ── colour ───────────────────────────────────────────────────────────────────
# Only on a terminal, so logs and pipes stay plain; NO_COLOR (no-color.org)
# and TERM=dumb turn it off. Statuses are coloured by what they ask of you:
#   green  nothing to do        cyan  setup changed something
#   yellow an update is waiting red   needs your decision
# The copyable command lines stay uncoloured so pasting never drags escapes.
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-}" != dumb ]; then
    C_RST=$'\033[0m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'
    C_GRN=$'\033[32m'; C_CYN=$'\033[36m'; C_YLW=$'\033[33m'; C_RED=$'\033[1;31m'
else
    C_RST=''; C_BOLD=''; C_DIM=''; C_GRN=''; C_CYN=''; C_YLW=''; C_RED=''
fi

# Print a status word padded to the status column, in its colour. Padding is
# applied to the bare word first, so escape codes never skew the alignment.
pst() {
    local c
    case "$1" in
        OK|ENABLED)                         c="$C_GRN" ;;
        INSTALLED|UPDATED|NEW)              c="$C_CYN" ;;
        REPO-NEWER|HOMEBREW-STUB|DISABLE|DISABLED|PINS) c="$C_YLW" ;;
        LOCAL-EDIT|UNTRACKED)               c="$C_RED" ;;
        SKIPPED)                            c="$C_DIM" ;;
        *)                                  c='' ;;
    esac
    printf '  %s%-10s%s' "$c" "$1" "$C_RST"
}
section() { printf '%s%s%s\n' "$C_BOLD" "$1" "$C_RST"; }

usage() {
    cat <<USAGE
usage: setup-dots.sh [--check] [--force] [--only P] [--llm | --no-llm]

  (no flags)  install anything missing, update anything unchanged since our
              last install; report anything edited by hand
  --check     report only; change nothing
  --force     also overwrite hand-edited items (one timestamped backup is kept)
  --only P    restrict to items whose name contains P (repeatable-safe substring)
  --diff I    show item I as yours vs the repo's, coloured and paged
              (I is the name setup prints, e.g. '~/.tmux.conf' or 'bin/fcs')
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
        --diff) shift; DIFF="${1:-}"
                [ -n "$DIFF" ] || { echo "--diff needs an item, e.g. --diff '~/.tmux.conf'" >&2; exit 2; } ;;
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
    local label="$3" kind="$4"
    local me="${SELF/#$HOME/~}"
    case "$kind" in
        apply)
            printf '      %sapply now:%s      %s --only %s\n' "$C_DIM" "$C_RST" "$me" "'$label'" ;;
        decide)
            printf '      %ssee difference:%s %s --diff %s\n' "$C_DIM" "$C_RST" "$me" "'$label'"
            printf '      %suse repo copy:%s  %s --force --only %s\n' "$C_DIM" "$C_RST" "$me" "'$label'"
            printf '      %skeep yours:%s     nothing to do\n' "$C_DIM" "$C_RST" ;;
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
            pst 'NEW'; printf ' %s\n' "$label"
        else
            install_item "$src" "$dest"
            manifest_set "$label" "$hs"
            pst 'INSTALLED'; printf ' %s\n' "$label"
        fi
        n_new=$((n_new+1)); return
    fi

    if [ "$hs" = "$hd" ]; then
        # already correct; record the hash if we had not tracked it before
        [ -n "$hm" ] || manifest_set "$label" "$hs"
        pst 'OK'; printf ' %s\n' "$label"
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
        pst 'UPDATED'; printf ' %s  (was %s; backup: %s)\n' "$label" "$why" "${b#$HOME/}"
        n_updated=$((n_updated+1)); return
    fi

    case "$why" in
        REPO-NEWER)
            pst "$why"; printf ' %s  -- unchanged since our last install; a plain run updates it\n' "$label"
            print_fix_cmds "$src" "$dest" "$label" apply
            n_drift=$((n_drift+1)) ;;
        HOMEBREW-STUB)
            pst "$why"; printf ' %s  -- only Homebrew'"'"'s shellenv line; ours runs it too, safe to replace\n' "$label"
            print_fix_cmds "$src" "$dest" "$label" apply
            n_drift=$((n_drift+1)) ;;
        UNTRACKED)
            pst "$why"; printf ' %s  -- differs, never tracked; compare before applying\n' "$label"
            print_fix_cmds "$src" "$dest" "$label" decide
            n_untracked=$((n_untracked+1)) ;;
        *)
            pst "$why"; printf ' %s  -- edited outside the repo; NOT touched\n' "$label"
            print_fix_cmds "$src" "$dest" "$label" decide
            n_blocked=$((n_blocked+1)) ;;
    esac
}

# ── --diff: one item, yours vs the repo's ───────────────────────────────────
# Both sides are copied into a scratch dir as yours/ and repo/, minus
# $EXCLUDES, and handed to `git diff --no-index`: colour, a pager, files only
# on one side shown as added/removed, and headers that say which side is which
# (a/yours/... vs b/repo/...). `-` lines are yours, `+` lines are the repo's --
# i.e. what taking the repo's copy would change.
if [ -n "$DIFF" ]; then
    case "$DIFF" in
        '~/.config/'*) dsrc="$DOTS/.config/${DIFF#\~/.config/}"; ddst="$HOME/.config/${DIFF#\~/.config/}" ;;
        '~/'*)         dsrc="$DOTS/${DIFF#\~/}";                 ddst="$HOME/${DIFF#\~/}" ;;
        'bin/'*)       dsrc="$BIN_SRC/${DIFF#bin/}";             ddst="$BIN_DEST/${DIFF#bin/}" ;;
        *) echo "unknown item: $DIFF  (use the name setup prints, e.g. '~/.tmux.conf')" >&2; exit 2 ;;
    esac
    [ -e "$dsrc" ] || { echo "not in the repo: $DIFF" >&2; exit 2; }
    [ -e "$ddst" ] || { echo "not installed yet: $DIFF -- nothing to compare" >&2; exit 2; }
    scratch=$(mktemp -d) || exit 1
    name=$(basename "$dsrc")
    mkdir -p "$scratch/yours" "$scratch/repo"
    cp -R "$ddst" "$scratch/yours/$name"
    cp -R "$dsrc" "$scratch/repo/$name"
    for e in "${EXCLUDES[@]}"; do
        find "$scratch" -name "$e" -type f -delete 2>/dev/null
    done
    printf '%s- yours (%s)%s   %s+ repo (%s)%s\n' \
        "$C_RED" "${ddst/#$HOME/~}" "$C_RST" "$C_GRN" "${dsrc/#$HOME/~}" "$C_RST"
    ( cd "$scratch" && git -c core.quotepath=off diff --no-index --color=auto -- yours repo )
    rc=$?
    rm -rf "${scratch:?}"
    # git exits 1 when there are differences; that is the point, not an error
    [ "$rc" -le 1 ] && exit 0
    exit "$rc"
fi

section "dev-setup: dotfiles"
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

# ── plugin pins ──────────────────────────────────────────────────────────────
# A machine's own lazy-lock.json is deliberately never overwritten, so plugin
# updates made there survive. The flip side: a machine whose lockfile came
# from somewhere else -- e.g. an install from before the lockfile was tracked
# -- keeps those pins, and `:Lazy restore` restores to them, not to ours. So
# say when they differ, and how to adopt the repo's.
check_plugin_pins() {
    local mine="$HOME/.config/nvim/lazy-lock.json" repo="$DOTS/.config/nvim/lazy-lock.json" n
    [ -f "$mine" ] && [ -f "$repo" ] || return 0
    cmp -s "$mine" "$repo" && return 0
    # Compare commits only for plugins both files list: a plugin that is off
    # on this machine (minuet-ai without --llm) is simply absent from its
    # lockfile, and that is not drift. lazy writes one plugin per line.
    n=$(awk -F'"' '
        /"commit"/ { for (i = 1; i < NF; i++) if ($i == "commit") c = $(i + 2)
                     if (FNR == NR) pin[$2] = c
                     else if (($2 in pin) && pin[$2] != c) d++ }
        END { print d + 0 }' "$repo" "$mine")
    [ "$n" -eq 0 ] && return 0
    pst 'PINS'; printf ' nvim plugin versions  -- %s differ from the repo'"'"'s lazy-lock.json\n' "$n"
    printf '      %suse repo pins:%s  cp %s %s && nvim --headless "+Lazy! restore" +qa\n' \
        "$C_DIM" "$C_RST" "${repo/#$HOME/~}" "${mine/#$HOME/~}"
    printf '      %skeep yours:%s     nothing to do\n' "$C_DIM" "$C_RST"
}
if [ -z "$ONLY" ] || case "~/.config/nvim" in *"$ONLY"*) true ;; *) false ;; esac; then
    check_plugin_pins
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
        pst 'OK'; printf ' %s\n' '~/.zshrc hook'
        n_ok=$((n_ok+1))
        return
    fi
    if [ "$CHECK" -eq 1 ]; then
        pst 'NEW'; printf ' %s\n' '~/.zshrc hook'
        n_new=$((n_new+1))
        return
    fi
    {
        printf '\n%s\n' "$marker"
        printf '%s\n' '[ -f "$HOME/.dev-setup.zsh" ] && source "$HOME/.dev-setup.zsh"'
        printf '%s\n' '# <<< dev-setup <<<'
    } >> "$rc"
    pst 'INSTALLED'; printf ' %s\n' '~/.zshrc hook'
    n_new=$((n_new+1))
}

if [ -z "$ONLY" ] || case "~/.zshrc hook" in *"$ONLY"*) true ;; *) false ;; esac; then
    section "dev-setup: shell hook"
    ensure_zshrc_hook
fi

# ── LLM features (opt-in) ───────────────────────────────────────────────────
# A marker file records the choice so a plain re-run keeps it. nvim reads the
# same marker (vim.g.llm_enabled) to decide whether to load minuet.
ensure_llm_marker() {
    local label='LLM features'
    if [ "$LLM" = 0 ]; then
        if [ ! -e "$LLM_MARKER" ]; then
            pst 'OK'; printf ' %s\n' "$label (disabled)"
            n_ok=$((n_ok+1))
        elif [ "$CHECK" -eq 1 ]; then
            pst 'DISABLE'; printf ' %s\n' "$label"
        else
            rm -f "$LLM_MARKER"
            pst 'DISABLED'; printf ' %s  (API key file kept)\n' "$label"
        fi
        return
    fi
    if [ -e "$LLM_MARKER" ]; then
        pst 'OK'; printf ' %s\n' "$label (enabled)"
        n_ok=$((n_ok+1)); return
    fi
    if [ "$LLM" != 1 ]; then
        pst 'SKIPPED'; printf ' %s  -- off; enable with --llm\n' "$label"
        return
    fi
    if [ "$CHECK" -eq 1 ]; then
        pst 'NEW'; printf ' %s\n' "$label"
        n_new=$((n_new+1)); return
    fi
    mkdir -p "$(dirname "$LLM_MARKER")"
    printf 'enabled by dev-setup on %s\n' "$(date +%Y-%m-%d)" > "$LLM_MARKER"
    pst 'ENABLED'; printf ' %s\n' "$label"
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
        pst 'OK'; printf ' %s\n' "$label"
        n_ok=$((n_ok+1)); return
    fi
    if [ "$CHECK" -eq 1 ]; then
        pst 'NEW'; printf ' %s -> %s\n' "$label" "${f/#$HOME/~}"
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
    pst 'INSTALLED'; printf ' %s -> %s\n' "$label" "${f/#$HOME/~}"
    n_new=$((n_new+1))
}

if [ -z "$ONLY" ] || case "LLM features" in *"$ONLY"*) true ;; *) false ;; esac; then
    section "dev-setup: llm"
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
        pst 'OK'; printf ' %s\n' "$label"
        n_ok=$((n_ok+1)); return
    fi
    if [ "$CHECK" -eq 1 ]; then
        pst 'NEW'; printf ' %s -> %s\n' "$label" "${target/#$HOME/~}"
        n_new=$((n_new+1)); return
    fi
    mkdir -p "$(dirname "$target")"
    printf '\n# vim-obsession session files (dev-setup)\nSession.vim\n' >> "$target"
    pst 'INSTALLED'; printf ' %s -> %s\n' "$label" "${target/#$HOME/~}"
    n_new=$((n_new+1))
}

section "dev-setup: git"
ensure_git_ignore

# ── runtime scripts on PATH ──────────────────────────────────────────────────
if [ -d "$BIN_SRC" ]; then
    section "dev-setup: bin"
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
    printf '%sNothing you edited was overwritten.%s The commands under each item\n' "$C_YLW" "$C_RST"
    echo "above are ready to copy."
    exit 3
fi
exit 0
