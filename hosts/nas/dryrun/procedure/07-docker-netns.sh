#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR disable=SC2015
# 07 docker in a network namespace (OPTIONAL). Mounts the overlays read-write (COW only) at
# /volume1, /home and /volume2, then starts nixpkgs' dockerd on the UGOS data-root
# /volume2/@docker inside a network namespace that has nothing but loopback, to see whether
# docker >= 29 accepts the docker 26.1 data-root and whether the containers come up. Nothing
# can leave the namespace, so tailscale/ddns/arr cannot reach the internet.
#
# First every container's hostconfig.json is audited. Refused: privileged; CapAdd SYS_ADMIN,
# SYS_RAWIO or ALL (SYS_MODULE only for tailscale); devices other than /dev/dri and
# /dev/net/tun; binds of /, /dev, /sys or /proc or anything below them (the two devices
# aside); and any block-device cgroup rule ("b ..."), which with docker's default CAP_MKNOD
# lets a container make device nodes for the host's disks. Character-device rules are not
# audited: today only immich-machine-learning has one ("c 189:*", USB). Each of those reaches
# the host's disks or kernel past the namespace and the read-only flags. With refused
# containers the step stops, unless --skip-refused: then their restart policy is set to "no"
# in the COW copy, so dockerd leaves them stopped.
#
# The watch unit dryrun-docker-watch (bound to dryrun-dockerd) checks the COW fill and free
# RAM every 15 s for as long as dockerd runs, --keep-running included, and stops dockerd
# before either runs out.
#
# Usage: dryrun-07-docker-netns [--minutes N] [--keep-running] [--skip-refused]
#        dryrun-07-docker-netns --audit-only <containers dir>    (the audit alone)
# (pass/warn/fail always return 0, so `cond && pass || fail` is a safe if/else: SC2015 off.)
# shellcheck source=lib.sh
. "${BASH_SOURCE[0]%/*}/lib.sh"

unit=dryrun-dockerd
watch_unit=dryrun-docker-watch
abort_file=$DR_RUN/07-docker-abort

# One line per refused container: "<container dir name> <name> (<image>): <reasons>".
audit() { # <containers dir>
	local d cfg
	for d in "$1"/*/; do
		d=${d%/}
		[[ -r $d/hostconfig.json ]] || continue
		cfg=/dev/null
		[[ -r $d/config.v2.json ]] && cfg=$d/config.v2.json
		jq -rn --arg id "${d##*/}" --slurpfile h "$d/hostconfig.json" --slurpfile c "$cfg" '
			def norm: ascii_upcase | sub("^CAP_"; "");
			def dev_ok: . == "/dev/net/tun" or . == "/dev/dri" or startswith("/dev/dri/");
			def under($root): . == $root or startswith($root + "/");
			def bind_bad: (sub("/+$"; "") | if . == "" then "/" else . end) as $p
				| $p == "/" or ($p | under("/sys")) or ($p | under("/proc"))
				  or (($p | under("/dev")) and ($p | dev_ok | not));
			$h[0] as $h | ($c[0] // {}) as $c
			| ($c.Config.Image // "?") as $image
			| ($image | test("tailscale")) as $tailscale
			| [ (if $h.Privileged == true then "privileged" else empty end),
			    (($h.CapAdd // [])[] | norm | select(IN("SYS_ADMIN", "SYS_RAWIO", "ALL")) | "cap-add " + .),
			    (($h.CapAdd // [])[] | norm | select(. == "SYS_MODULE" and ($tailscale | not))
			      | "cap-add SYS_MODULE (tailscale only)"),
			    (($h.Devices // [])[] | .PathOnHost // "?" | select(dev_ok | not) | "device " + .),
			    (($h.DeviceCgroupRules // [])[] | select(test("^\\s*b")) | "device-cgroup-rule " + .),
			    (($h.Binds // [])[] | split(":")[0] | select(startswith("/")) | select(bind_bad) | "bind " + .),
			    (($h.Mounts // [])[] | select(.Type == "bind") | .Source // "?" | select(bind_bad) | "bind " + .)
			  ] as $why
			| select($why | length > 0)
			| "\($id) \(($c.Name // "?") | ltrimstr("/")) (\($image)): \($why | join("; "))"' ||
			echo "${d##*/} ? (?): unreadable hostconfig.json"
	done
}

cow_pct() { # <n>: how full pool <n>'s COW is; 100 if the snapshot is invalid or gone
	{ dmsetup status "$(ov_name "$1")" 2>/dev/null || true; } |
		awk '{ if (split($4, a, "/") == 2 && a[2] > 0) { printf "%d\n", a[1] * 100 / a[2]; ok = 1 } }
			END { if (!ok) print 100 }'
}
usage_line() { # "<pool1 %> <pool2 %> <COW tmpfs %> <MemAvailable MiB>"
	printf '%s %s %s %s\n' "$(cow_pct 1)" "$(cow_pct 2)" \
		"$(df --output=pcent "$DR_COW_DIR" | tail -1 | tr -dc 0-9)" \
		"$(awk '/MemAvailable/ {print int($2 / 1024)}' /proc/meminfo)"
}
over_limit() { # <p1> <p2> <tmpfs> <avail>: prints why, if anything is over the limit
	if (($1 >= DR_COW_ABORT_PCT || $2 >= DR_COW_ABORT_PCT || $3 >= DR_COW_ABORT_PCT)); then
		echo "COW pool1 $1%, pool2 $2%, COW tmpfs $3% (limit ${DR_COW_ABORT_PCT}%)"
	elif (($4 < DR_MEM_ABORT_MIB)); then
		echo "MemAvailable $4 MiB < ${DR_MEM_ABORT_MIB} MiB"
	fi
}

case ${1:-} in
--watch) # internal: the body of dryrun-docker-watch
	dr_init 07-docker-watch
	n=0
	while systemctl is-active --quiet "$unit"; do
		read -r p1 p2 tmp avail < <(usage_line)
		why=$(over_limit "$p1" "$p2" "$tmp" "$avail")
		if [[ -n $why ]]; then
			echo "$why" >"$abort_file"
			kmsg "07 watch: stopping dockerd: $why"
			systemctl stop --no-block "$unit"
			die "stopping dockerd: $why"
		fi
		if ((n % 4 == 0)); then info "COW pool1 ${p1}%  pool2 ${p2}%  tmpfs ${tmp}%  MemAvailable ${avail} MiB"; fi
		n=$((n + 1))
		sleep 15
	done
	info "dockerd is gone; watch ends"
	exit 0
	;;
--audit-only)
	dr_init 07-docker-audit
	[[ -d ${2:-} ]] || die "usage: $0 --audit-only <containers dir>"
	refused=$(audit "$2")
	while read -r line; do [[ -n $line ]] && info "refused: $line"; done <<<"$refused"
	pass "audited $(find "$2" -mindepth 1 -maxdepth 1 -type d | wc -l) containers, $(grep -c . <<<"$refused" || true) refused"
	exit 0
	;;
esac

dr_init 07-docker-netns
require_pass 05-mount-verify
dr_guard
assert_no_background # it unmounts the overlay mounts the inventory reads
for n in 1 2; do
	if rescan_pending "$n"; then die "pool$n has a qgroup rescan pending; a rw mount would resume it (run 05b?)"; fi
done

minutes=$DR_DOCKER_MINUTES keep=0 skip_refused=0
while (($#)); do
	case $1 in
	--minutes)
		[[ ${2:-} =~ ^[0-9]+$ ]] || die "--minutes needs a number"
		minutes=$2
		shift
		;;
	--keep-running) keep=1 ;;
	--skip-refused) skip_refused=1 ;;
	*) die "unknown argument $1" ;;
	esac
	shift
done

ns=dryrun-docker
run_dir=$DR_RUN/docker
sock=unix://$run_dir/docker.sock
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

# --- refuse containers that could reach past the namespace and the read-only flags -------
cdir=$DR_DOCKER_DATA_ROOT/containers
[[ -d $cdir ]] || die "$cdir not found: is $DR_DOCKER_DATA_ROOT the docker data-root?"
total=$(find "$cdir" -mindepth 1 -maxdepth 1 -type d | wc -l)
refused=$(audit "$cdir")
if [[ -z $refused ]]; then
	pass "none of the $total containers is privileged, adds SYS_ADMIN/SYS_RAWIO/ALL, maps other devices or binds /, /dev, /sys, /proc"
elif ((skip_refused)); then
	while read -r id rest; do
		f=$cdir/$id/hostconfig.json
		if ! systemctl is-active --quiet "$unit"; then
			jq '.RestartPolicy = {"Name": "no", "MaximumRetryCount": 0}' "$f" >"$f.dryrun" && mv "$f.dryrun" "$f"
		fi
		[[ $(jq -r '.RestartPolicy.Name' "$f") == no ]] && warn "kept stopped (restart policy set to no on the COW): $rest" ||
			die "could not disable the restart policy of $id"
	done <<<"$refused"
else
	fail "containers that could reach past the namespace (re-run with --skip-refused to keep them stopped):"
	printf '%s\n' "$refused" | sed 's/^/      ! /' >&2
	die "not starting docker"
fi

# --- an empty network namespace ------------------------------------------------------------
[[ -e /run/netns/$ns ]] || run ip netns add "$ns"
ip -n "$ns" link set lo up
links=$(ip -n "$ns" -o link show | awk -F': ' '{print $2}' | tr '\n' ' ')
[[ $links == "lo " ]] && pass "netns $ns has only loopback" || die "netns $ns has links: $links"
if ip netns exec "$ns" ping -c1 -W1 "$DR_GATEWAY" >/dev/null 2>&1; then die "netns $ns can reach $DR_GATEWAY"; fi
pass "netns $ns cannot reach the LAN"

# --- dockerd, then its watch ---------------------------------------------------------------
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
read -r p1 p2 tmp avail < <(usage_line)
why=$(over_limit "$p1" "$p2" "$tmp" "$avail")
[[ -z $why ]] || die "not starting docker: $why already"
rm -f "$abort_file"
if ! systemctl is-active --quiet "$unit"; then
	systemctl reset-failed "$unit" "$watch_unit" 2>/dev/null || true
	run systemd-run --unit="$unit" --description="dry run: dockerd in netns $ns" \
		-p NetworkNamespacePath="/run/netns/$ns" -p Delegate=yes -p KillMode=mixed -p TimeoutStopSec=120 \
		-p Environment="PATH=$PATH" \
		"$(command -v dockerd)" --config-file "$run_dir/daemon.json"
fi
if ! systemctl is-active --quiet "$watch_unit"; then
	# BindsTo: the watch lives exactly as long as dockerd, also after this script has exited.
	if ! run systemd-run --unit="$watch_unit" --description="dry run: COW/RAM watch of $unit" \
		-p BindsTo="$unit.service" -p After="$unit.service" \
		"$(command -v dryrun-07-docker-netns)" --watch; then
		run systemctl stop "$unit" || true
		die "could not start the COW/RAM watch, so dockerd was stopped again"
	fi
fi
pass "dryrun-docker-watch runs for as long as dockerd does (log: $DR_RUN/07-docker-watch.log)"
for _ in $(seq 60); do dk info >/dev/null 2>&1 && break || sleep 2; done
dk info >"$DR_RUN/07-docker-info.txt" 2>&1 || die "dockerd did not come up: journalctl -u $unit"
pass "dockerd $(dk version --format '{{.Server.Version}}') accepted $DR_DOCKER_DATA_ROOT" \
	"(driver $(dk info --format '{{.Driver}}'), $(dk info --format '{{.Containers}}') containers, $(dk info --format '{{.Images}}') images)"

# --- let the containers come up; the watch decides about aborting --------------------------
end=$(($(date +%s) + minutes * 60))
while (($(date +%s) < end)) && [[ ! -e $abort_file ]] && systemctl is-active --quiet "$unit"; do
	read -r p1 p2 tmp avail < <(usage_line)
	info "COW pool1 ${p1}%  pool2 ${p2}%  tmpfs ${tmp}%  MemAvailable ${avail} MiB  running $(dk ps -q 2>/dev/null | wc -l)/$(dk ps -aq 2>/dev/null | wc -l)"
	sleep 15
done

if systemctl is-active --quiet "$unit"; then
	dk ps -a --format '{{.Names}}\t{{.Status}}\t{{.Image}}' | sort >"$DR_RUN/07-docker-ps.txt" || true
	sed 's/^/      /' "$DR_RUN/07-docker-ps.txt" >&2
	total=$(wc -l <"$DR_RUN/07-docker-ps.txt")
	up=$(grep -c $'\tUp ' "$DR_RUN/07-docker-ps.txt" || true)
	healthy=$(grep -c '(healthy)' "$DR_RUN/07-docker-ps.txt" || true)
	unhealthy=$(grep -c '(unhealthy)' "$DR_RUN/07-docker-ps.txt" || true)
	restarting=$(grep -c $'\tRestarting' "$DR_RUN/07-docker-ps.txt" || true)
	info "containers: $total total, $up up ($healthy healthy, $unhealthy unhealthy), $restarting restarting"
	info "(no network in the namespace: VPN, tailscale, ddns and anything that needs DNS are expected to fail)"
fi

if [[ -e $abort_file ]]; then
	fail "the watch stopped dockerd: $(cat "$abort_file")"
	keep=0
elif ! systemctl is-active --quiet "$unit"; then
	fail "dockerd is no longer running: journalctl -u $unit"
	keep=0
fi
if [[ $keep == 1 ]]; then
	info "dockerd keeps running (docker -H $sock ...), watched by $watch_unit; 09 stops both"
else
	run systemctl stop "$unit" || true
	pass "dockerd stopped (and with it the watch)"
fi
assert_no_writes
