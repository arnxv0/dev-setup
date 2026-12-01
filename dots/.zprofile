# Homebrew. Apple Silicon installs to /opt/homebrew, Intel to /usr/local, and
# neither is on a fresh Mac's default PATH for the former -- without this, a new
# laptop's shells cannot find nvim, tmux or fzf even though run.sh installed
# them. This replaces the line the Homebrew installer asks you to add to
# ~/.zprofile (setup-dots.sh recognises that file and swaps it for this one).
for _brew in /opt/homebrew/bin/brew /usr/local/bin/brew; do
    if [[ -x "$_brew" ]]; then
        eval "$("$_brew" shellenv)"
        break
    fi
done
unset _brew

VIM="nvim"
alias vim="nvim"

[ -f ~/.fzf.zsh ] && source ~/.fzf.zsh

addToPath() {
    if [[ "$PATH" != *"$1"* ]]; then
        export PATH=$PATH:$1
    fi
}

addToPath $HOME/.local/custom_setup_bin

# History config and the fzf history widgets deliberately live in
# ~/.dev-setup.zsh, sourced from ~/.zshrc. macOS /etc/zshrc runs AFTER this
# file and resets HISTFILE/HISTSIZE/SAVEHIST, so setting them here has no
# effect. See dots/.dev-setup.zsh.

parse_git_branch() {
    git branch 2> /dev/null | sed -n -e 's/^\* \(.*\)/[\1]/p'
}
COLOR_DEF='%f'
COLOR_USR='%F{243}'
COLOR_DIR='%F{197}'
COLOR_GIT='%F{39}'
NEWLINE=$'\n'
setopt PROMPT_SUBST
export PROMPT='${COLOR_USR}%n@%M ${COLOR_DIR}%d ${COLOR_GIT}$(parse_git_branch)${COLOR_DEF}${NEWLINE}%% '
