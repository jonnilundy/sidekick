#!/bin/bash
# Run a command on Sidekick inside a local Tart VM, never on this Mac itself.
#   vm-run.sh                  sync the repo and build/Sidekick.app, then run scripts/vm-test.sh in the VM
#   vm-run.sh '<command>'      sync, then run <command> in the VM's ~/sidekick folder
# VM_DIR=sidekick-<task> syncs into ~/$VM_DIR in the VM instead, so parallel worktrees do not
# overwrite each other. Default: sidekick.
# SIDEKICK_VM names the Tart VM. Default: sidekick-vm, a clone of ghcr.io/cirruslabs/macos-tahoe-base
# (user admin, auto login, passwordless sudo, Tart guest agent):
#   tart clone ghcr.io/cirruslabs/macos-tahoe-base:latest sidekick-vm
# Build on this Mac first (scripts/build-app.sh): the built build/Sidekick.app is synced in as is.
# The default command needs it. A custom command runs without that check.
# If the VM is not running, the script starts it (headless, no audio) and waits for its IP.
# On first use it puts ~/.ssh/tart-vm.pub into the VM's authorized_keys through `tart exec`.
# The command runs in the VM's logged in GUI session (launchctl asuser), as a file, so windows work.
# After the command, the VM's ~/$VM_DIR/out/ folder (if any) is copied back to build/vm-out/.
# The script exits with the exit code of the command, not of the copy back.
# Runs are serialized with the lock ~/vm-sync/.vm-gui.lock on this Mac: window tests share one VM
# screen, so parallel runs steal focus and clicks from each other. The lock covers only the VM
# command. A run waits; a lock older than 15 minutes is stale.
set -euo pipefail
REPO="$(cd "$(dirname "$0")/.." && pwd)"
DEFAULT_CMD="scripts/vm-test.sh"
CMD="${*:-$DEFAULT_CMD}"
VM_DIR="${VM_DIR:-sidekick}"
VM="${SIDEKICK_VM:-sidekick-vm}"
[[ "$VM_DIR" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "vm-run: VM_DIR must be a plain folder name" >&2; exit 1; }
if [[ "$CMD" == "$DEFAULT_CMD" && ! -d "$REPO/build/Sidekick.app" ]]; then
  echo "vm-run: no build/Sidekick.app, run scripts/build-app.sh first" >&2; exit 1
fi
command -v tart >/dev/null || { echo "vm-run: tart is not installed" >&2; exit 1; }
tart get "$VM" >/dev/null 2>&1 || { echo "vm-run: no Tart VM named $VM (see the header of this script)" >&2; exit 1; }

if ! IP=$(tart ip "$VM" --wait 5 2>/dev/null); then
  echo "vm-run: starting $VM" >&2
  mkdir -p ~/Library/Logs/tart
  nohup tart run --no-graphics --no-audio "$VM" >> ~/Library/Logs/tart/"$VM".log 2>&1 &
  IP=$(tart ip "$VM" --wait 120) || { echo "vm-run: VM did not come up in 120s" >&2; exit 1; }
fi

KEYFILE=~/.ssh/tart-vm
[[ -f "$KEYFILE" ]] || ssh-keygen -q -t ed25519 -N '' -C tart-vm -f "$KEYFILE"
PUB="$(cat "$KEYFILE.pub")"
KEY=(-o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -i "$KEYFILE")
ready=0
for _ in $(seq 1 60); do
  if ssh "${KEY[@]}" -o ConnectTimeout=3 "admin@$IP" true 2>/dev/null; then ready=1; break; fi
  tart exec "$VM" /bin/sh -c "mkdir -p ~/.ssh && chmod 700 ~/.ssh && { grep -qxF '$PUB' ~/.ssh/authorized_keys 2>/dev/null || echo '$PUB' >> ~/.ssh/authorized_keys; } && chmod 600 ~/.ssh/authorized_keys" >/dev/null 2>&1 || true
  sleep 2
done
(( ready )) || { echo "vm-run: no ssh to admin@$IP after 2 minutes" >&2; exit 1; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
printf '#!/bin/zsh -l\ncd ~/%s || exit 1\n%s\n' "$VM_DIR" "$CMD" > "$TMP/vm-cmd.sh"
chmod +x "$TMP/vm-cmd.sh"

rsync -az --delete --exclude .git --exclude .build --exclude /build/vm-out -e "ssh ${KEY[*]}" "$REPO/" "admin@$IP:$VM_DIR/"
rsync -az -e "ssh ${KEY[*]}" "$TMP/vm-cmd.sh" "admin@$IP:$VM_DIR-cmd.sh"

mkdir -p ~/vm-sync
LOCK=~/vm-sync/.vm-gui.lock
waited=0
until mkdir "$LOCK" 2>/dev/null; do
  age=$(( $(date +%s) - $(stat -f %m "$LOCK" 2>/dev/null || date +%s) ))
  if (( age > 900 )); then echo "vm-run: clearing stale lock ($(cat "$LOCK/owner" 2>/dev/null))" >&2; rm -rf "$LOCK"; continue; fi
  (( waited == 0 )) && echo "vm-run: waiting for another VM run ($(cat "$LOCK/owner" 2>/dev/null))" >&2
  waited=1; sleep 3
done
echo "$VM_DIR $(date +%H:%M:%S)" > "$LOCK/owner"
trap 'rm -rf "$LOCK" "$TMP"' EXIT

rc=0
ssh -n "${KEY[@]}" "admin@$IP" "sudo launchctl asuser \$(id -u admin) sudo -u admin ~/$VM_DIR-cmd.sh" || rc=$?
rm -rf "$LOCK"

rm -rf "$REPO/build/vm-out"
mkdir -p "$REPO/build/vm-out"
rsync -az -e "ssh ${KEY[*]}" "admin@$IP:$VM_DIR/out/" "$REPO/build/vm-out/" 2>/dev/null || echo "vm-run: could not copy build/vm-out back" >&2
exit $rc
