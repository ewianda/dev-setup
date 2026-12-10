#!/usr/bin/env bash
#
# bootstrap.sh — set up this dev environment from the files in this repo.
#
# Usage:
#   ./bootstrap.sh              # run the default set of installers (idempotent)
#   ./bootstrap.sh bashrc git   # run only the named step(s)
#   ./bootstrap.sh --list       # list available steps
#
# Steps are idempotent: anything already installed/configured is skipped,
# and existing dotfiles are backed up (never clobbered) before being replaced.

set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_DT="$(date +%Y%m%d-%H%M)"

# ---------------------------------------------------------------- helpers ----
have_cmd() { command -v "$1" >/dev/null 2>&1; }
log()      { echo ">> $*"; }

# back up a path (file/dir) before we overwrite it
backup() {
    local f
    for f in "$@"; do
        [ -e "$f" ] && mv -v "$f" "${f}-backup-${BACKUP_DT}"
    done
}

# ---------------------------------------------------------------- installers --
install_apt_base() {
    have_cmd apt-get || { log "apt-get not found; skipping base packages."; return; }
    log "Installing base packages..."
    sudo apt-get update -yqq
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -yqq --no-install-recommends \
        build-essential curl git tmux shellcheck libncurses-dev python3-dev python3-pip
}

install_golang() {
    if have_cmd go; then log "Go already installed."; return; fi
    log "Installing Go..."
    local goroot="$HOME/.go" ver="1.23.2" tmp
    tmp="$(mktemp -d)"
    mkdir -p "$goroot"
    curl -fsSL -o "$tmp/go.tar.gz" "https://go.dev/dl/go${ver}.linux-amd64.tar.gz"
    tar -C "$goroot" --strip-components=1 -xzf "$tmp/go.tar.gz"
    rm -rf "$tmp"
    "$goroot/bin/go" install github.com/bazelbuild/buildtools/buildifier@latest || true
}

install_fzf() {
    if have_cmd fzf || [ -d "$HOME/.fzf" ]; then log "fzf already installed."; return; fi
    log "Installing fzf..."
    git clone --depth 1 https://github.com/junegunn/fzf.git "$HOME/.fzf"
    "$HOME/.fzf/install" --all
}

install_node() {
    if have_cmd node; then log "Node.js already installed."; return; fi
    log "Installing Node.js..."
    curl -fsSL https://install-node.vercel.app/lts | sudo bash -s -- -y
    sudo npm install --global yarn
}

install_bashrc() {
    log "Installing ~/.bashrc..."
    backup "$HOME/.bashrc"
    cp "$REPO_DIR/bashrc" "$HOME/.bashrc"
}

install_gitconfig() {
    log "Installing git config..."
    mkdir -p "$HOME/.config/git"
    backup "$HOME/.config/git/config"
    cp "$REPO_DIR/gitconfig" "$HOME/.config/git/config"
    git config --global core.excludesFile "$HOME/.gitignore"
}

install_vim_config() {
    log "Installing vim config..."
    local vim_dir="$HOME/.config/vim"
    mkdir -p "$vim_dir"/{backup,plugged,undo,autoload}
    backup "$HOME/.vim"
    ln -sfn "$vim_dir" "$HOME/.vim"
    cp "$REPO_DIR/.vimrc" "$vim_dir/vimrc"
    curl -fsSL https://raw.githubusercontent.com/junegunn/vim-plug/master/plug.vim \
        -o "$vim_dir/autoload/plug.vim"
    vim -c 'PlugInstall|qa' || true
    vim +'CocInstall -sync coc-json coc-html coc-pyright coc-sh coc-go' +qall || true
}

# Install the tmux agent-session snapshot/restore tool so it survives reboots.
install_agent_tools() {
    log "Installing tmux-agent-restore tool..."
    install -Dm755 "$REPO_DIR/bin/tmux-agent-restore.sh" "$HOME/tmux-agent-restore.sh"
    log "  -> $HOME/tmux-agent-restore.sh (aliases: agent-snap/agent-show/agent-restore/agent-reboot)"
}

# ---------------------------------------------------------------- dispatch ----
# Steps run by default, in order.
DEFAULT_STEPS=(apt_base bashrc gitconfig golang fzf vim_config agent_tools)
# All known steps (for --list / validation).
ALL_STEPS=(apt_base golang git fzf node bashrc gitconfig vim_config agent_tools)

run_step() {
    local fn="install_$1"
    if declare -F "$fn" >/dev/null; then "$fn"; else log "unknown step: $1"; return 1; fi
}

main() {
    case "${1:-}" in
        --list|-l) printf '%s\n' "${ALL_STEPS[@]}"; return 0 ;;
        -h|--help) sed -n '2,12p' "${BASH_SOURCE[0]}"; return 0 ;;
    esac

    log "dev-setup bootstrap (repo: $REPO_DIR)"
    local steps=("${DEFAULT_STEPS[@]}")
    [ "$#" -gt 0 ] && steps=("$@")
    for s in "${steps[@]}"; do run_step "$s"; done
    log "Done. Open a new shell or run: source ~/.bashrc"
}

main "$@"
