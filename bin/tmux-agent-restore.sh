#!/usr/bin/env bash
#
# tmux-agent-restore.sh — survive a reboot (e.g. GPU driver upgrade) without
# losing your tmux-based agent sessions.
#
# tmux processes die on reboot, but the agent CLIs persist their conversations
# on disk:
#   - claude:        ~/.claude/projects/<cwd-slug>/<session-id>.jsonl
#   - cursor-agent:  ~/.cursor/chats/<md5(cwd)>/<chat-id>/
#
# To GUARANTEE the exact same conversation comes back, snapshot captures each
# pane's session/chat id (from the running process's args, else the newest
# on-disk conversation for that cwd) and restore resumes it explicitly:
#   claude --resume <id>   /   cursor-agent --resume <id>
# If no id can be determined it falls back to `claude --continue` /
# `cursor-agent resume` (latest conversation for that cwd).
#
# So the plan is: SNAPSHOT the live tmux layout (sessions/windows/panes + each
# pane's cwd and which agent runs in it) BEFORE the reboot, then RESTORE it
# AFTER the reboot — recreating the layout and relaunching each agent in its
# original directory so the chat picks up where it left off.
#
# Usage:
#   ./tmux-agent-restore.sh snapshot        # run BEFORE reboot (tmux still up)
#   ./tmux-agent-restore.sh show            # preview what restore will do
#   ./tmux-agent-restore.sh restore         # run AFTER reboot
#   ./tmux-agent-restore.sh restore --print # print the plan only, launch nothing
#   ./tmux-agent-restore.sh reboot          # snapshot, then `sudo reboot`
#   ./tmux-agent-restore.sh install         # auto-restore once per boot (systemd --user)
#   ./tmux-agent-restore.sh uninstall       # remove the systemd --user service
#
# Snapshot file: ~/.tmux-agent-restore/snapshot.tsv  (override with $SNAPFILE)

set -uo pipefail

SNAPDIR="${SNAPDIR:-$HOME/.tmux-agent-restore}"
SNAPFILE="${SNAPFILE:-$SNAPDIR/snapshot.tsv}"
TAB=$'\t'

die() { echo "ERROR: $*" >&2; exit 1; }

# ---- detect which agent (if any) runs in a pane, by scanning its process tree ----
_descendants() {               # echo all descendant PIDs of $1
  local p=$1 c
  for c in $(pgrep -P "$p" 2>/dev/null); do
    echo "$c"; _descendants "$c"
  done
}
# Find the agent process pid inside a pane's tree. Echo "<pid> <agent>" or nothing.
pane_agent_pid() {             # $1 = pane_pid
  local p args
  for p in "$1" $(_descendants "$1"); do
    args=$(ps -o args= -p "$p" 2>/dev/null) || continue
    if   grep -q 'cursor-agent'                <<<"$args"; then echo "$p cursor-agent"; return; fi
    if   grep -qE '(^|/)claude([[:space:]]|$)' <<<"$args"; then echo "$p claude";       return; fi
  done
}

# Resolve the exact session/chat id for an agent so restore is deterministic.
# Priority: (1) the id already on the process command line, else (2) the newest
# on-disk conversation for that cwd. Echoes the id, or nothing if unknown.
UUID_RE='[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
agent_session_id() {           # $1 = agent_pid  $2 = agent  $3 = cwd
  local id slug h
  # (1) id passed on the command line (e.g. `--resume <id>` / `--resume=<id>`)
  id=$(ps -o args= -p "$1" 2>/dev/null | grep -oE "$UUID_RE" | head -1)
  if [ -n "$id" ]; then echo "$id"; return; fi
  # (2) newest conversation on disk for this cwd
  case "$2" in
    claude)
      slug=$(printf '%s' "$3" | sed 's#[/.]#-#g')
      ls -t "$HOME/.claude/projects/$slug"/*.jsonl 2>/dev/null | head -1 \
        | xargs -r basename 2>/dev/null | sed 's/\.jsonl$//'
      ;;
    cursor-agent)
      h=$(printf '%s' "$3" | md5sum | cut -d' ' -f1)
      ls -dt "$HOME/.cursor/chats/$h"/*/ 2>/dev/null | head -1 \
        | xargs -r basename 2>/dev/null
      ;;
  esac
}

# ---- the command that brings an agent back, pinned to its id when known ----
resume_cmd() {                 # $1 = agent  $2 = session id (optional)
  case "$1" in
    claude)       [ -n "${2:-}" ] && echo "claude --resume $2"       || echo 'claude --continue' ;;
    cursor-agent) [ -n "${2:-}" ] && echo "cursor-agent --resume $2" || echo 'cursor-agent resume' ;;
    *)            echo '' ;;
  esac
}

# =====================================================================
cmd_snapshot() {
  tmux has-session 2>/dev/null || die "no tmux server running — nothing to snapshot."
  mkdir -p "$SNAPDIR"
  : > "$SNAPFILE"

  # Sessions
  while IFS= read -r sess; do
    printf 'S\t%s\n' "$sess" >> "$SNAPFILE"
  done < <(tmux list-sessions -F '#{session_name}')

  # Windows (name + saved layout string so geometry is restored)
  while IFS="$TAB" read -r sess widx wname wlayout; do
    printf 'W\t%s\t%s\t%s\t%s\n' "$sess" "$widx" "$wname" "$wlayout" >> "$SNAPFILE"
  done < <(tmux list-windows -a -F "#{session_name}${TAB}#{window_index}${TAB}#{window_name}${TAB}#{window_layout}")

  # Panes (cwd + detected agent + exact session id so resume is deterministic)
  local sess widx pidx cwd ppid info apid agent sid
  while IFS="$TAB" read -r sess widx pidx cwd ppid; do
    info=$(pane_agent_pid "$ppid"); apid=${info% *}; agent=${info#* }
    [ -z "$info" ] && agent=none
    sid=""
    [ "$agent" != none ] && sid=$(agent_session_id "$apid" "$agent" "$cwd")
    printf 'P\t%s\t%s\t%s\t%s\t%s\t%s\n' "$sess" "$widx" "$pidx" "$cwd" "$agent" "$sid" >> "$SNAPFILE"
  done < <(tmux list-panes -a -F "#{session_name}${TAB}#{window_index}${TAB}#{pane_index}${TAB}#{pane_current_path}${TAB}#{pane_pid}")

  echo "Snapshot written to $SNAPFILE"
  cmd_show
}

# =====================================================================
cmd_show() {
  [ -f "$SNAPFILE" ] || die "no snapshot at $SNAPFILE (run 'snapshot' first)."
  echo "---- restore plan ($SNAPFILE) ----"
  local sess widx wname pidx cwd agent sid
  while IFS="$TAB" read -r sess; do
    echo "session: $sess"
    while IFS="$TAB" read -r _ _ widx wname _; do
      echo "  window $widx [$wname]"
      awk -F"$TAB" -v s="$sess" -v w="$widx" '$1=="P"&&$2==s&&$3==w{print $4"\t"$5"\t"$6"\t"$7}' "$SNAPFILE" \
        | sort -n | while IFS="$TAB" read -r pidx cwd agent sid; do
            if [ "$agent" != none ]; then
              printf "    pane %s  cwd=%s  agent=%s%s  -> %s\n" "$pidx" "$cwd" "$agent" \
                "$([ -n "$sid" ] && echo " id=$sid")" "$(resume_cmd "$agent" "$sid")"
            else
              printf "    pane %s  cwd=%s  agent=none\n" "$pidx" "$cwd"
            fi
          done
    done < <(awk -F"$TAB" -v s="$sess" '$1=="W"&&$2==s' "$SNAPFILE")
  done < <(awk -F"$TAB" '$1=="S"{print $2}' "$SNAPFILE")
}

# =====================================================================
cmd_restore() {
  [ -f "$SNAPFILE" ] || die "no snapshot at $SNAPFILE (run 'snapshot' before the reboot)."
  local print_only=0; [ "${1:-}" = "--print" ] && print_only=1
  command -v tmux >/dev/null || die "tmux not installed."

  # run or print a tmux command
  T() { if [ "$print_only" = 1 ]; then echo "tmux $*"; else tmux "$@"; fi; }
  # send a shell line to a pane
  SEND() {  # $1=target  $2=line
    if [ "$print_only" = 1 ]; then echo "tmux send-keys -t '$1' '$2' Enter"
    else tmux send-keys -t "$1" "$2" C-m; fi
  }

  local type a b c

  # Helper: cwd of a window's first pane (pane_index smallest) for new-window -c.
  first_cwd() {  # $1=sess $2=win  -> cwd of the lowest-indexed pane
    awk -F"$TAB" -v s="$1" -v w="$2" \
      '$1=="P"&&$2==s&&$3==w{print $4"\t"$5}' "$SNAPFILE" | sort -n | head -1 | cut -f2
  }

  # Create sessions & windows. First window of a session -> new-session; the rest
  # -> new-window. (Skip a session that already exists on the live server.)
  local -A made=() launched=()
  while IFS="$TAB" read -r type a b c _; do
    [ "$type" = W ] || continue
    local sess="$a" widx="$b" wname="$c"
    local cwd; cwd=$(first_cwd "$sess" "$widx"); cwd="${cwd:-$HOME}"
    if [ "$print_only" = 0 ] && tmux has-session -t "=$sess" 2>/dev/null && [ -z "${made[$sess]:-}" ]; then
      echo "note: session '$sess' already exists — adding windows to it." >&2
      made[$sess]=1
    fi
    if [ -z "${made[$sess]:-}" ]; then
      T new-session -d -s "$sess" -n "$wname" -c "$cwd"; made[$sess]=1
    else
      T new-window -d -t "$sess:" -n "$wname" -c "$cwd"
    fi
  done < <(awk -F"$TAB" '$1=="W"' "$SNAPFILE")

  # For each window: create the extra panes, apply the saved layout, then launch.
  local wlist; wlist=$(awk -F"$TAB" '$1=="W"{print $2"\t"$3"\t"$5}' "$SNAPFILE")
  while IFS="$TAB" read -r sess widx wlayout; do
    # panes for this window, in order
    mapfile -t panes < <(awk -F"$TAB" -v s="$sess" -v w="$widx" \
        '$1=="P"&&$2==s&&$3==w{print $4"\t"$5"\t"$6"\t"$7}' "$SNAPFILE" | sort -n)
    local npanes=${#panes[@]}; [ "$npanes" -eq 0 ] && continue
    # window target: find a stable ref by name+index is awkward across base-index
    # differences, so target by "session:window_index" and fall back to :name.
    local wt="$sess:$widx"
    if [ "$print_only" = 0 ] && ! tmux list-panes -t "$wt" >/dev/null 2>&1; then
      wt="$sess:"  # last created window in that session
    fi
    # split to create the remaining panes
    local i
    for ((i=1; i<npanes; i++)); do
      local pcwd; pcwd=$(cut -f2 <<<"${panes[$i]}"); pcwd="${pcwd:-$HOME}"
      T split-window -t "$wt" -c "$pcwd"
      T select-layout -t "$wt" tiled >/dev/null 2>&1 || true
    done
    # restore exact geometry
    [ -n "$wlayout" ] && T select-layout -t "$wt" "$wlayout" >/dev/null 2>&1 || true
    # launch agents / cd in each pane, matched by creation order
    mapfile -t pane_ids < <( [ "$print_only" = 1 ] && seq 0 $((npanes-1)) || tmux list-panes -t "$wt" -F '#{pane_id}' )
    for ((i=0; i<npanes && i<${#pane_ids[@]}; i++)); do
      local pcwd agent sid cmd target cdcmd
      pcwd=$(cut -f2 <<<"${panes[$i]}"); pcwd="${pcwd:-$HOME}"
      agent=$(cut -f3 <<<"${panes[$i]}")
      sid=$(cut -f4 <<<"${panes[$i]}")
      cmd=$(resume_cmd "$agent" "$sid")
      target="${pane_ids[$i]}"
      # Wait for the pane's cwd to exist before using it: dirs on network/FUSE
      # mounts (e.g. gcsfuse) may not be mounted yet right after a reboot.
      cdcmd="until cd '$pcwd' 2>/dev/null; do echo \"waiting for $pcwd ...\"; sleep 2; done"
      if [ -z "$cmd" ]; then
        SEND "$target" "cd '$pcwd' 2>/dev/null || cd ~"
      elif [ -n "$sid" ] && { [ -n "${launched[$sid]:-}" ] || pgrep -f "$sid" >/dev/null 2>&1; }; then
        # This exact chat/session is already running (another pane or a process
        # that survived) — resuming it twice => SQLite "database busy". Skip.
        SEND "$target" "$cdcmd   # skip auto-resume: $agent $sid already running"
      else
        [ -n "$sid" ] && launched[$sid]=1
        SEND "$target" "$cdcmd && $cmd"
      fi
    done
  done <<< "$wlist"

  if [ "$print_only" = 0 ]; then
    echo "Restored. Attach with:  tmux attach"
    tmux list-sessions 2>/dev/null
  fi
}

# =====================================================================
# Snapshot then reboot, in one step.
cmd_reboot() {
  cmd_snapshot
  echo
  read -r -p "Snapshot saved. Reboot now? [y/N] " ans
  case "$ans" in
    y|Y|yes|YES) echo "Rebooting…"; exec sudo reboot ;;
    *) echo "Aborted — snapshot is kept; reboot yourself when ready, then run: $0 restore" ;;
  esac
}

# =====================================================================
# Called by the systemd user service: restore at most once per boot.
# Uses the kernel boot_id so logging in repeatedly won't re-restore.
cmd_autorestore() {
  [ -f "$SNAPFILE" ] || { echo "autorestore: no snapshot, nothing to do."; exit 0; }
  local boot_id marker
  boot_id=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || echo unknown)
  marker="$SNAPDIR/last-restored-boot"
  if [ -f "$marker" ] && [ "$(cat "$marker" 2>/dev/null)" = "$boot_id" ]; then
    echo "autorestore: already restored for this boot ($boot_id) — skipping."
    exit 0
  fi
  # don't clobber a session set the user may have already started this boot
  cmd_restore
  echo "$boot_id" > "$marker"
}

# =====================================================================
# Install a systemd --user service that runs `autorestore` on login/boot.
SERVICE_NAME="tmux-agent-restore.service"
cmd_install() {
  command -v systemctl >/dev/null || die "systemctl not found — no systemd user instance available."
  local self unit_dir unit
  self=$(readlink -f "$0")
  unit_dir="$HOME/.config/systemd/user"
  unit="$unit_dir/$SERVICE_NAME"
  mkdir -p "$unit_dir"
  cat > "$unit" <<EOF
[Unit]
Description=Restore tmux agent sessions after reboot
After=default.target

[Service]
Type=oneshot
Environment=SNAPDIR=$SNAPDIR
Environment=SNAPFILE=$SNAPFILE
ExecStart=$self autorestore

[Install]
WantedBy=default.target
EOF
  systemctl --user daemon-reload
  systemctl --user enable "$SERVICE_NAME" >/dev/null 2>&1 || true
  echo "Installed $unit"
  echo
  echo "It runs once per boot when your user session starts."
  echo "For it to also run when you are NOT logged in at boot (e.g. headless),"
  echo "enable lingering once:   sudo loginctl enable-linger $USER"
  echo
  echo "Workflow now:  $0 reboot     # (snapshots, reboots; auto-restores on next login)"
}

cmd_uninstall() {
  command -v systemctl >/dev/null || die "systemctl not found."
  systemctl --user disable "$SERVICE_NAME" >/dev/null 2>&1 || true
  rm -f "$HOME/.config/systemd/user/$SERVICE_NAME"
  systemctl --user daemon-reload
  echo "Removed $SERVICE_NAME."
}

case "${1:-}" in
  snapshot)    cmd_snapshot ;;
  show)        cmd_show ;;
  restore)     shift; cmd_restore "$@" ;;
  reboot)      cmd_reboot ;;
  autorestore) cmd_autorestore ;;
  install)     cmd_install ;;
  uninstall)   cmd_uninstall ;;
  *) sed -n '2,33p' "$0"; exit 1 ;;
esac
