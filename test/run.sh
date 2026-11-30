#!/usr/bin/env bash
#
# In-container smoke test for bootstrap.sh.
# Runs the offline-safe steps (dotfiles + agent tooling) and asserts results.
# The network-heavy steps (golang/fzf/node/vim) are exercised separately /
# manually; this keeps the test fast and deterministic.

set -uo pipefail

fail=0
check() { # check "desc" <test-command...>
    local desc="$1"; shift
    if "$@"; then echo "  ok   - $desc"; else echo "  FAIL - $desc"; fail=1; fi
}

echo "== bootstrap --list =="
./bootstrap.sh --list

echo "== run offline-safe steps =="
./bootstrap.sh bashrc gitconfig agent_tools

echo "== assertions =="
check "~/.bashrc installed"                     test -f "$HOME/.bashrc"
check "~/.bashrc has agent aliases"             grep -q 'tmux-agent-restore.sh snapshot' "$HOME/.bashrc"
check "git excludesFile configured"             test -n "$(git config --global core.excludesFile)"
check "agent script installed"                  test -f "$HOME/tmux-agent-restore.sh"
check "agent script executable"                 test -x "$HOME/tmux-agent-restore.sh"
check "agent script valid bash"                 bash -n "$HOME/tmux-agent-restore.sh"
check "agent 'show' errors cleanly w/o snap"    bash -c '! "$HOME/tmux-agent-restore.sh" show 2>/dev/null'
check "idempotent re-run"                       ./bootstrap.sh agent_tools

if [ "$fail" -eq 0 ]; then
    echo "ALL TESTS PASSED"
else
    echo "SOME TESTS FAILED"; exit 1
fi
