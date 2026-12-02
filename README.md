# dev-setup

Use this to set it up 
``` bash
chmod +x run.sh
./run.sh
```

### On a new laptop

1. Install [Homebrew](https://brew.sh). If you follow its "next steps" and add
   the `brew shellenv` line to `~/.zprofile`, that's fine: setup recognises a
   `~/.zprofile` holding only that line and replaces it (with a backup) with
   the repo's, which runs `brew shellenv` itself.
2. `./run.sh` — installs the tools, then the dotfiles, then the tmux plugins
   (in that order: TPM reads its plugin list from `~/.tmux.conf`). It stops
   before touching dotfiles if any install fails.
3. Open a new terminal, then `nvim` once: plugins install at the exact commits
   in `lazy-lock.json`.

The neovim config isn't the best looking, I will refactor it later. (Also, thanks TJ!)

Inspired from [here](https://frontendmasters.github.io/dev-prod-2) and [here](https://github.com/theprimeagen/dev)

## Optional: LLM features

Off unless you ask for them:

```bash
./run.sh --llm      # enable on this machine (remembered; plain ./run.sh keeps it)
./run.sh --no-llm   # disable again (API key file is kept, Ollama not uninstalled)
```

`--llm` installs Ollama, creates `~/.config/dev-setup/secrets.zsh` (mode 600,
never overwritten, never in the repo) and turns on
[minuet-ai.nvim](https://github.com/milanglacier/minuet-ai.nvim) inline
completion in nvim. Put your keys in that file:

```zsh
export ANTHROPIC_API_KEY='...'   # preferred when set
export OPENAI_API_KEY='...'
export MINUET_CLOUD=openai       # prefer OpenAI when both are set
export MINUET_LOCAL_MODEL=qwen3.8-coder:latest
```

The backend is picked automatically and re-checked every 30s: cloud when a key
is set and the API is reachable, the local Ollama model when offline or keyless,
and paused if neither is available. The statusline shows `AI:claude`,
`AI:openai`, `AI:local`, `AI:none` or `AI:off` (`!` means pinned).

**Settings panel: `:AI` or `<leader>L`.** Set or remove API keys (saved to
`secrets.zsh`), pin a backend or leave it on auto, pick Claude/OpenAI/Ollama
models from live lists, change the Ollama host, preload the local model, and
turn suggestions on and off. Choices persist in `~/.config/dev-setup/llm.json`.
`:AI on`, `:AI off` and `:AI toggle` work without opening the panel.

| | |
|---|---|
| `Tab` | accept suggestion (otherwise next menu item / normal Tab) |
| `Alt-A` / `Alt-a` | accept suggestion / accept one line |
| `Alt-z` | accept N lines (type a count, then Enter) |
| `Alt-]` / `Alt-[` | next / previous suggestion (or request one) |
| `Alt-e` | dismiss |

Alt is the **left** Option key on a Mac (Ghostty is configured for it).
Copilot stays installed but is off while LLM features are enabled
(`:Copilot enable` for a session). `llm-history` views and deletes local
Qwen Code / Ollama conversation data.

Suggestions send the open file to the backend, so they are off in files that
hold secrets: `.env*`, keys and certificates (`id_*`, `*.pem`, `*.key`),
`secrets.*`, `*credentials*`, shell history, and anything under `~/.ssh`,
`~/.aws`, `~/.gnupg`, `~/.kube`, `~/.docker`, `~/.config/gh` or
`~/.config/dev-setup`.

## tmux session persistence

Sessions, window layouts, working directories and — critically — which Claude
Code conversation each pane was running are captured automatically and restored
**selectively**, one project at a time.

| | |
|---|---|
| `prefix + f` | fzf a project. If it's in the snapshot the session is rebuilt (windows, cwds, `nvim`, `claude --resume <id>`); otherwise you get a fresh session. |
| `prefix + o` | jump to the previous session, like nvim's `Ctrl-^` for files |
| `prefix + c` / `"` / `%` | new window / split, opened in the current pane's folder |
| `prefix + S` | snapshot now (otherwise automatic every 15 min) |
| `prefix + Ctrl-s` | tmux-resurrect save |
| `prefix + X` | close the session, snapshotting it first so it can be restored |
| `^r` / `Alt-r` | fzf this window's history / every shell's history, ever (`^x^r` also works) |

```bash
tmux-snapshot                      # capture now
tmux-restore --list                # what's saved, what's already live
tmux-restore --dry-run <session>   # show without doing
tmux-restore <session>             # rebuild one project
```

A pane whose command is only **typed and not run** keeps it. Restore a project,
press Enter in the one pane you need, and the rest still come back next time
with their command waiting — including commands the snapshot could never
reconstruct, like a leftover `npm run dev`. Two mechanisms:

- the exact prompt line is recorded per pane (`pending`), and re-typed verbatim
- a Claude pane's session id is carried forward even while it sits idle, so the
  conversation stays findable (`carried-pane` in the snapshot)

A project's own `.tmux-sessionizer` (shell code run when `prefix + f` opens
it) runs only after you approve it, and again after any change to it, so a
cloned or downloaded folder can't run code just by being picked. tmux shows a
note when one is skipped:

```bash
tmux-sessionizer --trust ~/path/to/project   # shows the file, asks, remembers
```

Restores offer `nvim -S Session.vim` only for a session file written on this
machine, never for one tracked by git or downloaded, since it can run commands.

Live sessions are never clobbered — `tmux-restore` skips anything already
running. Snapshots live in `~/.local/share/tmux-state/`, outside the repo,
since they contain absolute paths and session ids.

Claude transcripts in `~/.claude/projects/` already survive reboots on their
own; what the snapshot preserves is the *mapping* from pane to conversation,
which nothing else records and which cannot be reconstructed once the pane is
gone.

### Per-window shell history

Each tmux window gets its own history file in `~/.zsh_history.d/`, keyed on
session name + window index, with everything also mirrored to
`~/.zsh_history_all` for cross-project search.

This lives in `dots/.dev-setup.zsh`, sourced from `~/.zshrc` — **not**
`.zprofile`. macOS `/etc/zshrc` runs after `.zprofile` and resets
`HISTFILE`/`HISTSIZE`/`SAVEHIST`, so history settings placed there never take
effect.

## Re-running setup

`./run.sh` is idempotent. For each tracked item it installs what's missing,
updates what you haven't touched since the last install, reports what already
matches, and **never overwrites a hand edit without `--force`**. Every
overwrite keeps a backup.

```bash
./scripts/setup-dots.sh --check              # report only
./scripts/setup-dots.sh                      # install missing + apply repo updates
./scripts/setup-dots.sh --force --only X     # also overwrite a hand-edited item
```

A manifest at `~/.local/share/dev-setup/manifest` records the hash of each item
as installed, which is what distinguishes:

- **OK** — matches the repo
- **REPO-NEWER** — you still have exactly what was installed and the repo moved
  on; updated automatically (with a backup), since there is no edit to lose
- **LOCAL-EDIT** — matches neither; changed by hand, never touched without `--force`
- **UNTRACKED** — differs and was never recorded, so it can't be attributed
- **HOMEBREW-STUB** — `~/.zprofile` holds only Homebrew's `shellenv` line;
  replaced automatically, since the repo's `.zprofile` does the same thing

Under every item that needs a decision, setup prints the exact commands with
real paths filled in — see the difference, take the repo's copy, or apply an
update — so they can be copied straight from the output:

```
  UNTRACKED  ~/.tmux.conf  -- differs, never tracked; compare before applying
      see difference: ~/Desktop/Repos/dev-setup/scripts/setup-dots.sh --diff '~/.tmux.conf'
      use repo copy:  ~/Desktop/Repos/dev-setup/scripts/setup-dots.sh --force --only '~/.tmux.conf'
      keep yours:     nothing to do
```

`--diff` shows the item as yours vs the repo's through git's coloured, paged
diff — `-` lines are yours, `+` lines are what taking the repo's copy would put
there — and skips files setup ignores, like `lazy-lock.json`. Statuses are
coloured in a terminal (green nothing to do, cyan changed, yellow update
waiting, red needs your decision); piped output and `NO_COLOR=1` stay plain.

If tmux plugins fail to install, `scripts/install-tmux-plugins.sh` says why
and retries on its own; it works from inside tmux without touching your
sessions.

Backups go to `~/.local/share/dev-setup/backup-<timestamp>/`. `~/.zshrc` is
never replaced — setup only appends one guarded `source` line if absent.

## Plugin versions

`dots/.config/nvim/lazy-lock.json` is tracked, so a new machine installs every
plugin at the same commit as this one rather than whatever is newest that day.
Setup never overwrites a machine's own lockfile, so plugin updates you make
locally don't register as drift. To make them the version every machine gets:

```bash
cp ~/.config/nvim/lazy-lock.json dots/.config/nvim/lazy-lock.json
```

`:Lazy restore` brings plugins back to the versions in *this machine's*
lockfile. When those differ from the repo's (a machine set up before the
lockfile was tracked, say), setup prints a `PINS` line with the command that
adopts the repo's pins. Plugins that are off on a machine, such as minuet-ai
without `--llm`, don't count as a difference.

The tmux plugin manager and its plugins (resurrect, continuum) are pinned the
same way, in `scripts/tmux-plugins.lock`; `./run.sh` checks those commits out.

## Language servers

Mason installs a language server only when that language's toolchain is on
PATH, so a missing toolchain is skipped quietly instead of failing:

| Always (core) | When present |
|---|---|
| pyright, typescript-language-server, prettier, tailwind, astro (need node — `run.sh` installs it) | gopls (`go`) |
| lua-language-server, stylua, clang-format | rust-analyzer (`cargo`) |
| clangd — ships with macOS's command line tools | haskell-language-server (`ghcup`) |

Install Go, Rust or GHC later and the matching server appears the next time nvim
starts.
