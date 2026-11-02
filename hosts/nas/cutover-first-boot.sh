# shellcheck shell=bash
# nas-cutover-first-boot: run by hand, as root, after the first boot of NixOS (installer
# RUNBOOK, "First boot"). Safe to re-run. Packaged by cutover.nix, which sets the NAS_* facts.
#
#   nas-cutover-first-boot [--wait MINUTES]   docker clean-up and start, then verify
#   nas-cutover-first-boot --finalize          once all is well: drop the rescue entry and the
#                                              staged files, stop defaulting to the installer
#
# Docker: `docker rm -f` the containers dropped with the migration, then
# `docker compose up -d --no-recreate` in every managed stack (Traefik and nas-watchdog exited
# during UGOS's last shutdown; --no-recreate because Compose 5 may compute a different config
# hash than UGOS's Compose 2.26 and would RECREATE the container otherwise). Jona's own stacks
# (firefly, agent-bridge) are listed and left alone.
# Verified: pools mounted and stock, roots/libraries fixed, the smbpasswd import, every share
# over SMB as jonaa (and personal_folder as ingo), no share refused by nas-smb-guard, docker on
# the old data-root, every container that was up on UGOS up again and none unhealthy, the
# tailscale container, `upsc ups0`, jonaa's user manager and units (none shadowed from
# ~/.config/systemd/user), the backup/scrub timers, the ::155 address on lan0, and a test push.
# Ends with "RESULT: PASS|FAIL"; the log is under /var/log/nas-cutover/.
set -euo pipefail
shopt -s nullglob

finalize=0 wait_min=10
while (($#)); do
	case $1 in
	--finalize) finalize=1 ;;
	--wait)
		[[ ${2:-} =~ ^[0-9]+$ ]] || {
			echo "--wait needs minutes" >&2
			exit 2
		}
		wait_min=$2
		shift
		;;
	*)
		echo "usage: nas-cutover-first-boot [--wait MINUTES] | --finalize" >&2
		exit 2
		;;
	esac
	shift
done
((EUID == 0)) || {
	echo "run as root" >&2
	exit 1
}

install -d -m 0700 /var/log/nas-cutover
LOG=/var/log/nas-cutover/first-boot-$(date +%Y%m%d-%H%M%S).log
exec > >(tee -a "$LOG") 2>&1
passes=0 warns=() fails=()
log() { printf '%s %s\n' "$(date '+%F %T')" "$*"; }
info() { log "INFO  $*"; }
pass() {
	passes=$((passes + 1))
	log "PASS  $*"
}
warn() {
	warns+=("$*")
	log "WARN  $*"
}
fail() {
	fails+=("$*")
	log "FAIL  $*"
}
finish() {
	local w result=PASS
	((${#fails[@]} == 0)) || result=FAIL
	echo "----- nas-cutover-first-boot summary -----"
	echo "passed checks: $passes, warnings: ${#warns[@]}, failures: ${#fails[@]}"
	for w in "${warns[@]}"; do echo "  WARN $w"; done
	for w in "${fails[@]}"; do echo "  FAIL $w"; done
	echo "RESULT: $result  (log: $LOG)"
	[[ $result == PASS ]]
}
efivar() { # <name>: value of a systemd-boot (LoaderEntry*) EFI variable, empty if unset
	local f=/sys/firmware/efi/efivars/$1-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f
	[[ -r $f ]] || return 0
	# 4 bytes of attributes, then UTF-16LE; entry ids are ASCII, so dropping the NULs decodes it.
	tail -c +5 "$f" | tr -d '\0'
}
# The rescue installer as LoaderEntryPreferred (05) or LoaderEntryDefault: names of the variables
# that still point at it.
rescue_vars() {
	local v
	for v in LoaderEntryPreferred LoaderEntryDefault; do
		[[ $(efivar "$v") == "$NAS_RESCUE_ENTRY" ]] && printf '%s\n' "$v"
	done
	return 0
}

if ((finalize)); then
	info "finalize: the rescue entry and the staged files go, the installer is no longer preferred"
	while read -r v; do
		f=/sys/firmware/efi/efivars/$v-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f
		chattr -i "$f" 2>/dev/null || true
		if rm -f -- "$f"; then pass "$v cleared"; else fail "could not clear $v"; fi
	done < <(rescue_vars)
	if [[ -e $NAS_ESP/loader/entries/$NAS_RESCUE_ENTRY || -d $NAS_ESP/EFI/nas-installer ]]; then
		rm -f -- "$NAS_ESP/loader/entries/$NAS_RESCUE_ENTRY"
		rm -rf -- "${NAS_ESP:?}/EFI/nas-installer"
		pass "rescue entry and its kernel/initrd removed from the ESP ($(df -h --output=avail "$NAS_ESP" | tail -1 | xargs) free now)"
	else
		pass "no rescue entry on the ESP"
	fi
	rm -f -- /var/lib/nas-cutover/smbpasswd.imported
	pass "staged smbpasswd copy removed (the hashes live in Samba's passdb)"
	info "keep $NAS_RECORDS_DIR (records, state, the installer tree) and /volume1/nixos-migration (docker-meta tar) until the burn-in is over: the rollback needs them"
	finish
	exit
fi

# ---- pools, roots, libraries ----------------------------------------------------------------
for m in /volume1 /home /volume2; do
	if ! mountpoint -q "$m"; then
		fail "$m is not mounted"
		continue
	fi
	uuid=$(findmnt -n -o UUID "$m")
	case $m in
	/volume2) want=$NAS_POOL2_UUID ;;
	*) want=$NAS_POOL1_UUID ;;
	esac
	if [[ $uuid == "$want" ]]; then pass "$m mounted (fs $uuid)"; else fail "$m is fs $uuid, expected $want"; fi
done
for d in /dev/disk/by-uuid/"$NAS_POOL1_UUID" /dev/disk/by-uuid/"$NAS_POOL2_UUID"; do
	f=$(btrfs inspect-internal dump-super "$d" 2>/dev/null | awk '$1 == "incompat_flags" {print $2}' || true)
	# Stock: without UGREEN's bit 62 (other bits may come with features the NixOS mounts use).
	if [[ $f =~ ^0x[0-9a-fA-F]+$ ]] && ((!(f & (1 << 62)))); then
		pass "$(basename "$d"): incompat_flags $f (stock, no UGACL bit)"
	else
		fail "$(basename "$d"): incompat_flags '$f'"
	fi
done
for u in nas-roots-volume1 nas-roots-volume2 nas-roots-home; do
	r=$(systemctl show -p Result --value "$u.service")
	if [[ $r == success && $(systemctl show -p ExecMainStatus --value "$u.service") == 0 ]]; then
		pass "$u ran clean"
	else
		fail "$u: result $r (journalctl -b -u $u)"
	fi
done
for p in "${NAS_ROOTS[@]}"; do
	[[ -e $p ]] || continue
	s=$(stat -c '%a %U %G' "$p")
	if [[ $s == "770 jonaa admin" ]]; then pass "$p: $s"; else fail "$p is $s, expected 770 jonaa admin"; fi
done

# ---- samba ------------------------------------------------------------------------------------
r=$(systemctl show -p Result --value nas-cutover-smbpasswd.service)
if [[ -e /var/lib/nas-cutover/smbpasswd.imported ]]; then
	pass "UGOS smbpasswd imported at this boot or before ($r)"
elif [[ -e /var/lib/nas-cutover/smbpasswd ]]; then
	fail "the staged smbpasswd is still waiting for its import (journalctl -b -u nas-cutover-smbpasswd)"
else
	warn "no staged smbpasswd at all: SMB passwords must be set with smbpasswd -a"
fi
smb_auth() { # <user> <share>: list the share as <user>, authenticating with its NT hash
	local user=$1 share=$2 hash auth rc=0
	hash=$(pdbedit -L -w -u "$user" 2>/dev/null | cut -d: -f4)
	[[ $hash =~ ^[0-9A-F]{32}$ ]] || return 2
	auth=$(mktemp)
	printf 'username = %s\npassword = %s\n' "$user" "$hash" >"$auth"
	timeout 60 smbclient "//127.0.0.1/$share" --authentication-file="$auth" --pw-nt-hash -c ls >/dev/null 2>&1 || rc=$?
	rm -f "$auth"
	return "$rc"
}
if systemctl is-active --quiet samba-smbd.service; then
	pass "smbd is running"
	since=$(date '+%F %T')
	for share in "${NAS_SHARES[@]}"; do
		user=jonaa
		[[ $share == personal_folder:* ]] && user=${share#*:} share=personal_folder
		rc=0
		smb_auth "$user" "$share" || rc=$?
		case $rc in
		0) pass "smbclient //127.0.0.1/$share as $user: listed" ;;
		2) warn "no Samba account for $user, skipped //127.0.0.1/$share" ;;
		*) fail "smbclient //127.0.0.1/$share as $user failed (rc $rc)" ;;
		esac
	done
	refused=$(journalctl -q -b -t nas-smb-guard --since "$since" --no-pager 2>/dev/null | grep -c refused || true)
	if ((refused == 0)); then pass "nas-smb-guard refused nothing"; else fail "nas-smb-guard refused $refused connections (journalctl -b -t nas-smb-guard)"; fi
else
	fail "smbd is not running (systemctl status samba-smbd)"
fi

# ---- docker -----------------------------------------------------------------------------------
if systemctl is-active --quiet docker.service; then
	pass "docker is running"
	root=$(docker info --format '{{.DockerRootDir}} {{.Driver}}' 2>/dev/null || true)
	if [[ $root == "$NAS_DOCKER_ROOT overlay2" ]]; then pass "docker: $root"; else fail "docker reports '$root', expected '$NAS_DOCKER_ROOT overlay2'"; fi
	for c in "${NAS_DROPPED[@]}"; do
		if docker container inspect "$c" >/dev/null 2>&1; then
			if docker rm -f "$c" >/dev/null; then pass "dropped container $c removed"; else fail "docker rm -f $c failed"; fi
		else
			pass "dropped container $c: not there"
		fi
	done
	for d in "${NAS_STACKS[@]}"; do
		# Literal names, no glob: nullglob would not drop the missing ones.
		files=()
		for f in compose.yaml compose.yml docker-compose.yaml docker-compose.yml; do
			[[ -e $d/$f ]] && files+=("$d/$f")
		done
		if ((${#files[@]} == 0)); then
			warn "stack $d: no compose file, skipped"
			continue
		fi
		if (cd "$d" && docker compose up -d --no-recreate >/dev/null 2>&1); then
			pass "stack $d: docker compose up -d --no-recreate"
		else
			fail "stack $d: docker compose up -d --no-recreate failed (run it by hand to see why)"
		fi
	done
	for d in "${NAS_MANUAL_STACKS[@]}"; do info "left to Jona, not started: $d"; done

	# Healthchecks need a while: wait until none is starting any more (or the time is up).
	end=$(($(date +%s) + wait_min * 60))
	while (($(date +%s) < end)) && docker ps --format '{{.Status}}' | grep -q 'health: starting'; do sleep 10; done
	ps=$(docker ps -a --format '{{.Names}}\t{{.Status}}' | sort)
	unhealthy=$(awk -F'\t' '$2 ~ /\(unhealthy\)/ {print $1}' <<<"$ps" | tr '\n' ' ')
	starting=$(awk -F'\t' '$2 ~ /health: starting/ {print $1}' <<<"$ps" | tr '\n' ' ')
	info "containers: $(grep -c $'\tUp ' <<<"$ps" || true) up of $(grep -c . <<<"$ps" || true)"
	if [[ -z ${unhealthy// /} ]]; then pass "no unhealthy container"; else fail "unhealthy: $unhealthy"; fi
	[[ -z ${starting// /} ]] || warn "still starting after $wait_min min: $starting"
	# The launcher wrote it next to itself; 05 moved the tree into the records directory.
	before=$({ find "$NAS_RECORDS_DIR/installer" "$NAS_TREE_DIR" -maxdepth 1 -name 'pre-kexec-*-docker.txt' -printf '%f\t%p\n' 2>/dev/null || true; } | sort | tail -1 | cut -f2)
	if [[ -n $before ]]; then
		manual=" "
		for d in "${NAS_MANUAL_STACKS[@]}"; do
			while read -r c; do manual+="$c "; done < <(docker ps -a --filter "label=com.docker.compose.project.working_dir=$d" --format '{{.Names}}')
		done
		missing=()
		while IFS=$'\t' read -r cname status _; do
			[[ $status == Up* ]] || continue
			[[ " ${NAS_DROPPED[*]} " == *" $cname "* || $manual == *" $cname "* ]] && continue
			grep -q "^$cname"$'\tUp ' <<<"$ps" || missing+=("$cname")
		done < <(sed -n '/^## docker ps/,/^## /{/^## /d;p}' "$before")
		if ((${#missing[@]} == 0)); then
			pass "every container that was up on UGOS is up again ($(basename "$before"))"
		else
			fail "up on UGOS, not up now: ${missing[*]}"
		fi
	else
		warn "no pre-kexec docker picture in $NAS_RECORDS_DIR/installer or $NAS_TREE_DIR, cannot compare with UGOS"
	fi
	if docker container inspect tailscale >/dev/null 2>&1; then
		ts=$(docker exec tailscale tailscale status --json 2>/dev/null | jq -r '.BackendState // empty' || true)
		if [[ $ts == Running ]]; then pass "tailscale container: Running"; else fail "tailscale container: backend '${ts:-unknown}'"; fi
	else
		warn "no tailscale container"
	fi
else
	fail "docker is not running (systemctl status docker)"
fi

# ---- UPS, user units, timers, network ----------------------------------------------------------
ups=$(upsc ups0 ups.status 2>/dev/null || true)
if [[ $ups == *OL* ]]; then pass "upsc ups0: $ups"; else warn "upsc ups0: '${ups:-no answer}'"; fi

if systemctl is-active --quiet user@1000.service; then
	pass "jonaa's user manager is running (linger)"
	shadow=(/home/jonaa/.config/systemd/user/*.service /home/jonaa/.config/systemd/user/*.timer /home/jonaa/.config/systemd/user/*.target)
	if ((${#shadow[@]} == 0)); then
		pass "no unit file in ~/.config/systemd/user shadows the NixOS ones"
	else
		fail "unit files in ~/.config/systemd/user shadow the NixOS units: ${shadow[*]##*/}"
	fi
	failed=$(systemctl --user -M jonaa@ --failed --no-legend --plain 2>/dev/null | awk '{print $1}' | tr '\n' ' ' || true)
	if [[ -z ${failed// /} ]]; then pass "no failed user unit"; else warn "failed user units (journalctl --user -M jonaa@ -u <unit>): $failed"; fi
	for u in "${NAS_USER_UNITS[@]}"; do
		state=$(systemctl --user -M jonaa@ is-active "$u" 2>/dev/null || true)
		if [[ $state == active ]]; then pass "user unit $u active"; else warn "user unit $u is ${state:-unknown}"; fi
	done
else
	fail "user@1000.service is not running"
fi

for t in "${NAS_TIMERS[@]}"; do
	next=$(systemctl show -p NextElapseUSecRealtime --value "$t" 2>/dev/null || true)
	if systemctl is-active --quiet "$t" && [[ -n $next ]]; then pass "$t scheduled: $next"; else fail "$t is not scheduled"; fi
done

if ip -6 -o addr show dev lan0 scope global | grep -F "$NAS_IPV6_SUFFIX/" >/dev/null; then
	pass "lan0 has its $NAS_IPV6_SUFFIX address: $(ip -6 -o addr show dev lan0 scope global | awk '{print $4}' | tr '\n' ' ')"
else
	fail "no global IPv6 address ending in $NAS_IPV6_SUFFIX on lan0 (the Fritz!Box pinhole needs it)"
fi

# ---- boot -------------------------------------------------------------------------------------
still=$(rescue_vars | tr '\n' ' ')
if [[ -n ${still// /} ]]; then
	warn "the rescue installer is still the boot entry in $still(nas-cutover-boot-default clears it after a healthy boot)"
else
	pass "boot entry: loader.conf's preferred NixOS generation (the rescue installer is not preferred)"
fi
[[ -e $NAS_ESP/loader/entries/$NAS_RESCUE_ENTRY ]] && info "the rescue entry is still on the ESP: nas-cutover-first-boot --finalize removes it"

# ---- a push, last: it says the run got this far ----------------------------------------------
since=$(date '+%F %T')
"$NAS_NOTIFY" "NAS: first NixOS boot" "nas-cutover-first-boot ran at $since: ${#fails[@]} failures, ${#warns[@]} warnings" ||
	warn "nas-notify exited with status $?"
sleep 15
if journalctl -q -b -t nas-notify --since "$since" --no-pager 2>/dev/null | grep -q 'not sent'; then
	fail "the test push was not delivered (journalctl -t nas-notify)"
else
	pass "test push handed to Home Assistant (no delivery failure within 15 s): check the phone"
fi
finish
