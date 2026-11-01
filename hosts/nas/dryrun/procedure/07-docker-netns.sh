#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR disable=SC2015
# 07 docker in a network namespace (OPTIONAL). Mounts the overlays read-write (COW only) at
# /volume1, /home and /volume2, then starts nixpkgs' dockerd on the UGOS data-root
# /volume2/@docker inside a network namespace that has nothing but loopback, to see whether
# docker >= 29 accepts the docker 26.1 data-root and whether the containers come up. Nothing
# can leave the namespace, so tailscale/ddns/arr cannot reach the internet. The COW and free
# RAM are watched; the step stops dockerd before either runs out.
#
# Usage: dryrun-07-docker-netns [--minutes N] [--keep-running]
# (pass/warn/fail always return 0, so `cond && pass || fail` is a safe if/else: SC2015 off.)
# shellcheck source=lib.sh
. "${BASH_SOURCE[0]%/*}/lib.sh"
dr_init 07-docker-netns
require_pass 05-mount-verify
dr_guard
assert_no_background # it unmounts the overlay mounts the inventory reads
for n in 1 2; do
	if rescan_pending "$n"; then die "pool$n has a qgroup rescan pending; a rw mount would resume it (run 05b?)"; fi
done

minutes=$DR_DOCKER_MINUTES keep=0
while (($#)); do
	case $1 in
	--minutes)
		minutes=$2
		shift
		;;
	--keep-running) keep=1 ;;
	*) die "unknown argument $1" ;;
	esac
	shift
done

ns=dryrun-docker
run_dir=$DR_RUN/docker
sock=unix://$run_dir/docker.sock
unit=dryrun-dockerd
dk() { docker -H "$sock" "$@"; }

# --- UGOS mount layout, read-write on the overlays --------------------------------------
rw_opts=rw,noatime,skip_balance
mount_at() { # <n> <mountpoint> <subvol option>
	local n=$1 mp=$2 sv=$3
	assert_overlay "$n"
	mkdir -p "$mp"
	if ! mountpoint -q "$mp"; then
		run mount -t btrfs -o "$rw_opts,$sv" "$(ov_dev "$n")" "$mp" || die "mount $mp failed"
	fi
	[[ $(findmnt -n -o SOURCE "$mp" | sed 's/\[.*//') == "$(ov_dev "$n")" ]] && pass "$mp is pool$n's overlay (rw on COW)" ||
		die "$mp is not backed by $(ov_dev "$n")"
}
for n in 1 2; do
	if mountpoint -q "$(mnt_dir "$n")"; then umount "$(mnt_dir "$n")"; fi
done
mount_at 1 /volume1 subvolid=5
mount_at 1 /home subvol=/@home
mount_at 2 /volume2 subvolid=5

# --- refuse containers that could step out of the namespace -------------------------------
cdir=$DR_DOCKER_DATA_ROOT/containers
[[ -d $cdir ]] || die "$cdir not found: is $DR_DOCKER_DATA_ROOT the docker data-root?"
risky=$(for f in "$cdir"/*/hostconfig.json; do
	jq -r --arg f "$f" '. as $h | ($h.CapAdd // []) as $caps
	  | select($h.PidMode == "host" and ($h.Privileged or ($caps | index("SYS_ADMIN")) != null or ($caps | index("CAP_SYS_ADMIN")) != null))
	  | $f' "$f"
done)
if [[ -n $risky ]]; then
	fail "containers with pid=host plus privileged/SYS_ADMIN could leave the network namespace:"
	printf '%s\n' "$risky" | sed 's/^/      ! /' >&2
	die "not starting docker"
fi
pass "none of the $(find "$cdir" -mindepth 1 -maxdepth 1 -type d | wc -l) containers combines pid=host with privileged/SYS_ADMIN"

# --- an empty network namespace ------------------------------------------------------------
[[ -e /run/netns/$ns ]] || run ip netns add "$ns"
ip -n "$ns" link set lo up
links=$(ip -n "$ns" -o link show | awk -F': ' '{print $2}' | tr '\n' ' ')
[[ $links == "lo " ]] && pass "netns $ns has only loopback" || die "netns $ns has links: $links"
if ip netns exec "$ns" ping -c1 -W1 "$DR_GATEWAY" >/dev/null 2>&1; then die "netns $ns can reach $DR_GATEWAY"; fi
pass "netns $ns cannot reach the LAN"

# --- dockerd --------------------------------------------------------------------------------
mkdir -p "$run_dir"
cat >"$run_dir/daemon.json" <<EOF
{
  "data-root": "$DR_DOCKER_DATA_ROOT",
  "exec-root": "$run_dir/exec",
  "pidfile": "$run_dir/docker.pid",
  "hosts": ["$sock"],
  "storage-driver": "overlay2",
  "features": { "containerd-snapshotter": false },
  "iptables": false,
  "ip6tables": false,
  "live-restore": false
}
EOF
if ! systemctl is-active --quiet "$unit"; then
	systemctl reset-failed "$unit" 2>/dev/null || true
	run systemd-run --unit="$unit" --description="dry run: dockerd in netns $ns" \
		-p NetworkNamespacePath="/run/netns/$ns" -p Delegate=yes -p KillMode=mixed -p TimeoutStopSec=120 \
		-p Environment="PATH=$PATH" \
		"$(command -v dockerd)" --config-file "$run_dir/daemon.json"
fi
for _ in $(seq 60); do dk info >/dev/null 2>&1 && break || sleep 2; done
dk info >"$DR_RUN/07-docker-info.txt" 2>&1 || die "dockerd did not come up: journalctl -u $unit"
pass "dockerd $(dk version --format '{{.Server.Version}}') accepted $DR_DOCKER_DATA_ROOT" \
	"(driver $(dk info --format '{{.Driver}}'), $(dk info --format '{{.Containers}}') containers, $(dk info --format '{{.Images}}') images)"

# --- watch: COW fill and free RAM ------------------------------------------------------------
cow_pct() { dmsetup status "$(ov_name "$1")" | awk '{ split($4, a, "/"); printf "%d", a[1] * 100 / a[2] }'; }
abort=
end=$(($(date +%s) + minutes * 60))
while (($(date +%s) < end)); do
	p1=$(cow_pct 1) p2=$(cow_pct 2)
	avail=$(awk '/MemAvailable/ {print int($2 / 1024)}' /proc/meminfo)
	info "COW pool1 ${p1}%  pool2 ${p2}%  MemAvailable ${avail} MiB  running $(dk ps -q | wc -l)/$(dk ps -aq | wc -l)"
	if ((p1 >= DR_COW_ABORT_PCT || p2 >= DR_COW_ABORT_PCT)); then
		abort="COW reached ${p1}%/${p2}% (limit ${DR_COW_ABORT_PCT}%)"
	elif ((avail < DR_MEM_ABORT_MIB)); then
		abort="MemAvailable ${avail} MiB < ${DR_MEM_ABORT_MIB} MiB"
	fi
	[[ -z $abort ]] || break
	sleep 15
done

dk ps -a --format '{{.Names}}\t{{.Status}}\t{{.Image}}' | sort >"$DR_RUN/07-docker-ps.txt" || true
sed 's/^/      /' "$DR_RUN/07-docker-ps.txt" >&2
total=$(wc -l <"$DR_RUN/07-docker-ps.txt")
up=$(grep -c $'\tUp ' "$DR_RUN/07-docker-ps.txt" || true)
healthy=$(grep -c '(healthy)' "$DR_RUN/07-docker-ps.txt" || true)
unhealthy=$(grep -c '(unhealthy)' "$DR_RUN/07-docker-ps.txt" || true)
restarting=$(grep -c $'\tRestarting' "$DR_RUN/07-docker-ps.txt" || true)
info "containers: $total total, $up up ($healthy healthy, $unhealthy unhealthy), $restarting restarting"
info "(no network in the namespace: VPN, tailscale, ddns and anything that needs DNS are expected to fail)"

if [[ -n $abort ]]; then
	fail "aborted: $abort"
	keep=0
fi
if [[ $keep == 1 ]]; then
	info "dockerd keeps running (docker -H $sock ...); 09 stops it"
else
	run systemctl stop "$unit" || true
	pass "dockerd stopped"
fi
assert_no_writes
