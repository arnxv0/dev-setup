#!/usr/bin/env bash
#
# Install the tmux plugins ~/.tmux.conf declares (resurrect, continuum) via TPM,
# without needing tmux open or prefix+I. run.sh calls this after setup-dots.sh,
# because TPM reads its plugin list from ~/.tmux.conf.
#
# Runs TPM against a PRIVATE, temporary tmux server. TPM's installer asks
# "the" tmux server for its settings; run from inside tmux, that is your
# running server, which was started with whatever ~/.tmux.conf said at the
# time -- on a machine upgrading from an older setup, a config without TPM --
# so the install failed even after ~/.tmux.conf had been replaced. A server
# on its own socket starts fresh from the current file, and it never touches
# your sessions. It has no sessions of its own, so it exits by itself.
#
# Written for bash 3.2 (macOS system bash).

set -uo pipefail

REPO=$( cd "$(dirname "${BASH_SOURCE[0]}")/.." ; pwd -P )
TPM_INSTALL="$HOME/.tmux/plugins/tpm/bin/install_plugins"
CONF="$HOME/.tmux.conf"

if [ ! -x "$TPM_INSTALL" ]; then
    echo "TPM is not installed (expected $TPM_INSTALL) -- run ./run.sh first." >&2
    exit 1
fi

# The only reason TPM finds nothing to install: ~/.tmux.conf does not load it.
# That happens when setup left an existing ~/.tmux.conf alone (UNTRACKED or
# LOCAL-EDIT). Say which file and how to take the repo's, rather than
# suggesting prefix+I -- which does nothing in a config without TPM.
if [ ! -f "$CONF" ] || ! grep -q "tmux-plugins/tpm" "$CONF"; then
    me="${REPO/#$HOME/~}"
    echo "tmux plugins NOT installed: ~/.tmux.conf does not load TPM." >&2
    echo "It is not this repo's version -- setup leaves a file it did not write" >&2
    echo "alone. To take the repo's (your current one is backed up), then retry:" >&2
    echo "  $me/scripts/setup-dots.sh --force --only '~/.tmux.conf'" >&2
    echo "  $me/scripts/install-tmux-plugins.sh" >&2
    exit 1
fi

# mktemp under /tmp, not $TMPDIR: a tmux socket path has a ~104-byte limit and
# macOS's per-user $TMPDIR alone is about 50.
sockdir=$(mktemp -d /tmp/tpm-install.XXXXXX) || exit 1
out=$(env -u TMUX TMUX_TMPDIR="$sockdir" "$TPM_INSTALL" 2>&1)
rc=$?
rm -rf "${sockdir:?}"

if [ "$rc" -eq 0 ]; then
    echo "tmux plugins installed."
    exit 0
fi
echo "tmux plugin install FAILED:" >&2
printf '%s\n' "$out" | tail -5 | sed 's/^/  /' >&2
echo "Retry with: ${REPO/#$HOME/~}/scripts/install-tmux-plugins.sh" >&2
exit 1
