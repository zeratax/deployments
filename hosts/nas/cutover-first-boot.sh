# shellcheck shell=bash
# nas-cutover-first-boot: run by hand, as root, after the first boot of NixOS (installer
# RUNBOOK, "First boot"). Safe to re-run. Packaged by cutover.nix, which sets the NAS_* facts.
#
#   nas-cutover-first-boot [--wait MINUTES]   docker clean-up and start, then verify; on PASS the
#                                              rescue installer stops being the preferred entry
#   nas-cutover-first-boot --finalize          once all is well: drop the rescue entry and the
#                                              staged files
#
# Docker: `docker rm -f` the containers dropped with the migration, then `docker start` exactly
# the containers that were Up in UGOS's pre-kexec picture and are not running now (expected:
# Traefik and nas-watchdog, both `unless-stopped`). No compose: Compose 5 would create missing
# services under the directory's project name, may recreate networks over a different config
# hash, pulls missing images and prompts on a TTY. Jona's own stacks (firefly, agent-bridge) are
# listed, never started here; dockerd may start them by their restart policy, as on UGOS.
# Verified: pools mounted and stock, roots/libraries fixed, every staged smbpasswd account in
# passdb, every share over SMB as jonaa (and personal_folder as ingo), no share refused by
# nas-smb-guard, Paperless/consume's ACL and an SMB write and delete there, docker on the old
# data-root, every container that was up on UGOS up again and none unhealthy, the tailscale
# container, `upsc ups0`, jonaa's user manager and units (none shadowed from
# ~/.config/systemd/user), the backup/scrub timers, the ::155 address on lan0, the ESP's free
# space, and a test push. Until a run ends with PASS, every reboot boots the rescue installer
# (LoaderEntryPreferred, set by the installer's 05); a PASS drops that preference.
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
loader_guid=4a67b082-0a4c-41cf-b6c7-440b29bb8c4f
efivar() { # <name>: value of a systemd-boot (LoaderEntry*) EFI variable, empty if unset
	local f=/sys/firmware/efi/efivars/$1-$loader_guid
	[[ -r $f ]] || return 0
	# 4 bytes of attributes, then UTF-16LE; entry ids are ASCII, so dropping the NULs decodes it.
	tail -c +5 "$f" | tr -d '\0'
}
# The rescue installer as LoaderEntryPreferred (05) or LoaderEntryDefault: names of the variables
# that still point at it.
rescue_vars() {
	local v
	for v in LoaderEntryPreferred LoaderEntryDefault; do
		if [[ $(efivar "$v") == "$NAS_RESCUE_ENTRY" ]]; then printf '%s\n' "$v"; fi
	done
}
drop_rescue_preference() {
	local v f
	while read -r v; do
		f=/sys/firmware/efi/efivars/$v-$loader_guid
		chattr -i "$f" 2>/dev/null || true
		if rm -f -- "$f"; then
			pass "$v no longer names the rescue installer: reboots boot NixOS (loader.conf's newest generation)"
		else
			fail "could not clear $v"
		fi
	done < <(rescue_vars)
}

if ((finalize)); then
	info "finalize: the rescue entry and the staged files go, the installer is no longer preferred"
	drop_rescue_preference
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
	info "after the burn-in: drop security-watch's DRY_RUN=1 (user-services.nix)"
	finish
	exit
fi
if [[ -n $(rescue_vars) ]]; then
	info "until this run passes, every reboot boots the rescue installer (LoaderEntryPreferred)"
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
imported=/var/lib/nas-cutover/smbpasswd.imported
if [[ -e $imported ]]; then
	pass "UGOS smbpasswd imported ($(systemctl show -p Result --value nas-cutover-smbpasswd.service) at this boot, or before)"
	while IFS=: read -r user _; do
		[[ -n $user && $user != \#* ]] || continue
		if pdbedit -L -u "$user" >/dev/null 2>&1; then pass "Samba account $user (from UGOS) is in passdb"; else fail "Samba account $user from UGOS's smbpasswd is not in passdb"; fi
	done <"$imported"
elif [[ -e /var/lib/nas-cutover/smbpasswd ]]; then
	fail "the staged smbpasswd is still waiting for its import (journalctl -b -u nas-cutover-smbpasswd)"
else
	warn "no staged smbpasswd at all: SMB passwords must be set with smbpasswd -a"
fi
smb_auth() { # <user> <share> [smbclient command]: run it as <user>, authenticating with its NT hash
	local user=$1 share=$2 cmd=${3:-ls} hash auth rc=0
	hash=$(pdbedit -L -w -u "$user" 2>/dev/null | cut -d: -f4)
	[[ $hash =~ ^[0-9A-F]{32}$ ]] || return 2
	auth=$(mktemp)
	printf 'username = %s\npassword = %s\n' "$user" "$hash" >"$auth"
	timeout 60 smbclient "//127.0.0.1/$share" --authentication-file="$auth" --pw-nt-hash -c "$cmd" >/dev/null 2>&1 || rc=$?
	rm -f "$auth"
	return "$rc"
}
smbd=0
if systemctl is-active --quiet samba-smbd.service; then
	smbd=1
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
	guard=$(journalctl -q -b -t nas-smb-guard --since "$since" --no-pager 2>/dev/null || true)
	refused=$(grep -c refused <<<"$guard" || true)
	if ((refused == 0)); then pass "nas-smb-guard refused nothing"; else fail "nas-smb-guard refused $refused connections (journalctl -b -t nas-smb-guard)"; fi
else
	fail "smbd is not running (systemctl status samba-smbd)"
fi
# Paperless runs as root and chowns consume to 0:0 at every start: SMB writes through the ACL the
# installer's 04 set (checked again after the containers below, when Paperless has started).
check_consume() {
	local acl rc=0
	[[ -d $NAS_CONSUME_DIR ]] || {
		warn "no $NAS_CONSUME_DIR"
		return 0
	}
	acl=$(getfacl -p "$NAS_CONSUME_DIR" 2>/dev/null || true)
	if grep -qx 'group:admin:rwx' <<<"$acl" && grep -qx 'default:group:admin:rwx' <<<"$acl" && ! grep -q '^mask::r-' <<<"$acl"; then
		pass "$NAS_CONSUME_DIR: group admin rwx through the ACL, default too"
	else
		fail "$NAS_CONSUME_DIR ACL: $(tr '\n' ' ' <<<"$acl")"
	fi
	((smbd)) || return 0
	# Empty, and deleted in the same session: nothing for Paperless's consumer to pick up. Paths, no
	# `cd`: smbclient -c returns the last command's status only.
	: >/tmp/nas-cutover-consume-test
	smb_auth jonaa Paperless 'put /tmp/nas-cutover-consume-test consume/.nas-cutover-test.tmp; del consume/.nas-cutover-test.tmp' || rc=$?
	rm -f /tmp/nas-cutover-consume-test
	if ((rc == 0)); then pass "SMB as jonaa: wrote and deleted a file in Paperless/consume"; else fail "SMB as jonaa cannot write and delete in Paperless/consume (rc $rc)"; fi
}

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
	manual=" "
	for d in "${NAS_MANUAL_STACKS[@]}"; do
		info "left to Jona (dockerd may start it by its restart policy, as on UGOS): $d"
		while read -r c; do manual+="$c "; done < <(docker ps -a --filter "label=com.docker.compose.project.working_dir=$d" --format '{{.Names}}' 2>/dev/null || true)
	done
	# UGOS's picture: the launcher wrote it next to itself; 05 moved the tree into the records dir.
	before=$({ find "$NAS_RECORDS_DIR/installer" "$NAS_TREE_DIR" -maxdepth 1 -name 'pre-kexec-*-docker.txt' -printf '%f\t%p\n' 2>/dev/null || true; } | sort | tail -1 | cut -f2)
	was_up=()
	if [[ -n $before ]]; then
		while IFS=$'\t' read -r cname status _; do
			[[ $status == Up* ]] || continue
			[[ " ${NAS_DROPPED[*]} " == *" $cname "* || $manual == *" $cname "* ]] && continue
			was_up+=("$cname")
		done < <(sed -n '/^## docker ps/,/^## /{/^## /d;p}' "$before")
		info "up on UGOS before the kexec ($(basename "$before")): ${was_up[*]:-none}"
		for c in "${was_up[@]}"; do
			running=$(docker container inspect -f '{{.State.Running}}' "$c" 2>/dev/null || echo missing)
			case $running in
			true) ;;
			false)
				if out=$(docker start "$c" 2>&1); then pass "docker start $c (up on UGOS, not running here): $out"; else fail "docker start $c failed: $out"; fi
				;;
			*) fail "$c was up on UGOS and does not exist here" ;;
			esac
		done
	else
		warn "no pre-kexec docker picture in $NAS_RECORDS_DIR/installer or $NAS_TREE_DIR: started nothing, compared nothing"
	fi

	# Healthchecks need a while: wait until none is starting any more (or the time is up).
	end=$(($(date +%s) + wait_min * 60))
	while (($(date +%s) < end)); do
		statuses=$(docker ps --format '{{.Status}}' 2>/dev/null || true)
		grep -q 'health: starting' <<<"$statuses" || break
		sleep 10
	done
	ps=$(docker ps -a --format '{{.Names}}\t{{.Status}}' | sort)
	unhealthy=$(awk -F'\t' '$2 ~ /\(unhealthy\)/ {print $1}' <<<"$ps" | tr '\n' ' ')
	starting=$(awk -F'\t' '$2 ~ /health: starting/ {print $1}' <<<"$ps" | tr '\n' ' ')
	info "containers: $(grep -c $'\tUp ' <<<"$ps" || true) up of $(grep -c . <<<"$ps" || true)"
	if [[ -z ${unhealthy// /} ]]; then pass "no unhealthy container"; else fail "unhealthy: $unhealthy"; fi
	[[ -z ${starting// /} ]] || warn "still starting after $wait_min min: $starting"
	if [[ -n $before ]]; then
		missing=()
		for c in "${was_up[@]}"; do
			grep -q "^$c"$'\tUp ' <<<"$ps" || missing+=("$c")
		done
		if ((${#missing[@]} == 0)); then
			pass "every container that was up on UGOS is up again ($(basename "$before"))"
		else
			fail "up on UGOS, not up now: ${missing[*]}"
		fi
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
check_consume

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

addrs=$(ip -6 -o addr show dev lan0 scope global 2>/dev/null || true)
if grep -qF "$NAS_IPV6_SUFFIX/" <<<"$addrs"; then
	pass "lan0 has its $NAS_IPV6_SUFFIX address: $(awk '{print $4}' <<<"$addrs" | tr '\n' ' ')"
else
	fail "no global IPv6 address ending in $NAS_IPV6_SUFFIX on lan0 (the Fritz!Box pinhole needs it)"
fi

# ---- boot -------------------------------------------------------------------------------------
if [[ -e $NAS_ESP/loader/entries/$NAS_RESCUE_ENTRY ]]; then
	info "the rescue entry is still on the ESP: nas-cutover-first-boot --finalize removes it"
	# Every NixOS generation needs room for its kernel and initrd next to the rescue's ~660 MiB.
	free=$(($(stat -f -c '%a * %S' "$NAS_ESP") >> 20))
	if ((free < 150)); then warn "the ESP has only $free MiB free: --finalize before the next nixos-rebuild"; else pass "ESP: $free MiB free"; fi
fi

# ---- a push, last: it says the run got this far ----------------------------------------------
if "$NAS_NOTIFY" "NAS: first NixOS boot" "nas-cutover-first-boot ran at $(date '+%F %T'): ${#fails[@]} failures, ${#warns[@]} warnings"; then
	pass "test push sent: check the phone"
else
	warn "nas-notify exited with status $?"
fi

# ---- only a run that passes ends the rescue preference ----------------------------------------
if ((${#fails[@]} == 0)); then
	drop_rescue_preference
elif [[ -n $(rescue_vars) ]]; then
	info "not passed: the rescue installer stays the preferred boot entry (every reboot boots it)"
fi
finish
