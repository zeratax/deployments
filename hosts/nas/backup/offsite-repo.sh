# The Hetzner offsite repo: connection and credentials, and what the nightly direct upload is
# doing. One definition for offsite-copy.sh, offsite-direct.sh and offsite-prune.sh (scripts.nix
# puts this file in front of each); the callers set RESTIC_BIN.
#
# restic runs sftp.command without a shell, so `ssh` has to be on PATH (openssh in scripts.nix).
# accept-new pins the Storage Box host key in root's known_hosts on the first contact; that file
# did not survive the reinstall, see CUTOVER-NOTES-services.md.
DIR=/volume2/docker/restic; KEY="$DIR/backup.key"
H="u628131-sub2@u628131.your-storagebox.de"
SFTPCMD="ssh -F /dev/null -p 23 -i $DIR/hetzner_ed25519 -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=30 -o ServerAliveCountMax=3 $H -s sftp"
DEST="sftp:$H:restic-offsite"
R(){ "$RESTIC_BIN" -r "$DEST" -o sftp.command="$SFTPCMD" -o sftp.connections=4 --password-file "$KEY" "$@"; }

# The direct upload of the irreplaceable set (offsite-direct.sh) keeps its state in DIRECT_STATE:
# "running <since>", "complete <when>" or "incomplete <when> <trees>". A tree whose upload broke
# off leaves packs in the repo that no snapshot references yet. Its next attempt reuses them, a
# prune deletes them, so nothing may prune this repo unless the last run finished every tree.
DIRECT_UNIT=restic-offsite-irreplaceable.service
DIRECT_STATE="$DIR/offsite-direct.state"
# Prints "running", "complete" or "incomplete (<why>)". Running: the unit in any state but
# inactive/failed (Type=oneshot sits in "activating" for the whole run, retry sleeps included, when
# no restic process exists), or a direct `restic backup --tag offsite-direct ...` started by hand.
# shellcheck disable=SC2329 # for offsite-copy.sh and offsite-prune.sh, not offsite-direct.sh
direct_status(){
  case "$(systemctl is-active "$DIRECT_UNIT" 2>/dev/null)" in
    active|activating|reloading|deactivating) echo running; return ;;
  esac
  if pgrep -f 'restic .*--tag[ =][^ ]*offsite-direct' >/dev/null 2>&1; then echo running; return; fi
  local state=""
  read -r state 2>/dev/null <"$DIRECT_STATE"
  case "$state" in
    complete*) echo complete ;;
    "") echo "incomplete (no direct run has finished yet)" ;;
    running*) echo "incomplete (a run stopped before the end: $state)" ;;
    *) echo "incomplete ($state)" ;;
  esac
}
