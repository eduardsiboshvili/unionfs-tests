#!/bin/sh
# Copyright (c) 2026 Eduard Siboshvili
#
# SPDX-License-Identifier: BSD-2-Clause

# Full native regression plan. No force cleanup or failure retry is added.
set -eu
usage()
{
	echo "Usage: sh test.sh run full SERVER_JAIL SERVER_ROOT CLIENT_JAIL CLIENT_ROOT [--plan] [--depths '2 3 4 5 6 7 8'] [--parent /var/tmp] [--zfs-parent DATASET] [--kernel-build PATH] [--stress-rounds 20] [--alias-rounds 20] [--overlap-rounds 10] [--cut-rounds 1]" >&2
	exit 2
}

[ "${1-}" = --run ] && [ "$#" -ge 5 ] || usage
shift
server_jail=$1
server_root=$2
client_jail=$3
client_root=$4
shift 4
root=$(
	CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P
)
plan=0
depths='2 3 4 5 6 7 8'
parent=/var/tmp
zfs_parent=
kernel_build=
stress_rounds=20
alias_rounds=20
overlap_rounds=10
cut_rounds=1
while [ "$#" -gt 0 ]; do
	case "$1" in
		--plan)
			plan=1
			shift
			;;
		--depths | --parent | --zfs-parent | --kernel-build | --stress-rounds | --alias-rounds | --overlap-rounds | --cut-rounds)
			[ "$#" -ge 2 ] || usage
			case "$1" in
				--depths)
					depths=$2
					;;
				--parent)
					parent=$2
					;;
				--zfs-parent)
					zfs_parent=$2
					;;
				--kernel-build)
					kernel_build=$2
					;;
				--stress-rounds)
					stress_rounds=$2
					;;
				--alias-rounds)
					alias_rounds=$2
					;;
				--overlap-rounds)
					overlap_rounds=$2
					;;
				--cut-rounds)
					cut_rounds=$2
					;;
			esac

			shift 2
			;;
		*)
			usage
			;;
	esac
done

[ -n "$depths" ] || usage
seen=
for depth in $depths; do
	case "$depth" in
		[2-8])
			;;
		*)
			usage
			;;
	esac

	case " $seen " in
		*" $depth "*)
			echo 'Duplicate depth' >&2
			exit 2
			;;
	esac

	seen="$seen $depth"
done

for value in "$stress_rounds" "$alias_rounds" "$overlap_rounds" "$cut_rounds"; do
	case "$value" in
		'' | *[!0-9]* | 0*)
			usage
			;;
	esac

	[ "$value" -le 1000 ] || usage
done

[ "$server_jail" != "$client_jail" ] || {
	echo 'Two distinct jail names are required' >&2
	exit 2
}
seq=0
passed=0
unsupported=0
not_run=0
phase=preflight
work=
finished=0
print_command()
{
	printf 'COMMAND:'
	for argument in "$@"; do
		printf ' <%s>' "$argument"
	done

	printf '\n'
}

record_environment()
{
	uname -a > "$work/uname.txt"
	freebsd-version -kru > "$work/freebsd-version.txt"
	kldstat -v > "$work/kldstat.txt"
	jls -n > "$work/jails.before.txt"
	sysctl debug.witness.watch debug.witness.trace debug.witness.kdb debug.witness.output_channel > "$work/witness.txt"
	sysctl vfs.recursive_forced_unmount > "$work/recursive-unmount.txt"
	dmesg > "$work/dmesg.before.txt"
	cp "$work/dmesg.before.txt" "$work/dmesg.last"
	mount -p | sort > "$work/mounts.baseline"
}

finish()
{
	rc=$?
	trap - EXIT HUP INT TERM
	if [ -n "$work" ]; then
		dmesg > "$work/dmesg.after.txt" 2>&1 || :
		mount -p > "$work/mounts.after.txt" 2>&1 || :
		jls -n > "$work/jails.after.txt" 2>&1 || :
		if [ "$finished" != 1 ]; then
			echo "STOPPED: phase=$phase exit=$rc; logs=$work; passed=$passed unsupported=$unsupported not-run=$not_run" >&2
		fi
	fi

	exit "$rc"
}

# Called only for the two explicitly supplied, validated test jails.
restart_one()
{
	name=$1
	base=$2
	if reported=$(jls -j "$name" -n path 2> /dev/null); then
		case "$reported" in
			path=*)
				actual=${reported#path=}
				;;
			*)
				return 2
				;;
		esac

		[ "$(realpath "$actual")" = "$base" ] || {
			echo 'Jail root changed; refusing restart' >&2
			return 2
		}
		jail -r "$name" || return
	fi

	jail -c name="$name" path="$base" host.hostname="$name" persist || return
	jexec "$name" /usr/bin/id || return
	jexec -U nobody "$name" /usr/bin/id
}

snapshot_kernel()
{
	if dmesg > "$work/dmesg.current"; then
		if ! cmp -s "$work/dmesg.last" "$work/dmesg.current"; then
			cp "$work/dmesg.current" "$prefix.dmesg.txt"
			cp "$work/dmesg.current" "$work/dmesg.last"
		fi
	fi

}

step()
{
	label=$1
	shift
	seq=$((seq + 1))
	if [ "$plan" = 1 ]; then
		printf '%05d %s ' "$seq" "$label"
		print_command "$@"
		return
	fi

	prefix=$(printf '%s/%05d-%s' "$work" "$seq" "$label")
	phase="$seq/$label"
	printf '\nBEGIN %s\n' "$phase"
	print_command "$@" | tee "$prefix.command.txt"
	# Preserve the runner's real status independently of tee's exit status.
	if (
		if "$@"; then
			result=0
		else
			result=$?
		fi

		printf '%s\n' "$result" > "$prefix.status"
	) 2>&1 | tee "$prefix.log"; then
		:
	else
		echo "FAIL: log output failed: $prefix.log" >&2
		exit 1
	fi

	[ -r "$prefix.status" ] || {
		echo 'FAIL: runner did not record completion status' >&2
		exit 1
	}
	result=$(cat "$prefix.status")
	snapshot_kernel
	# Before continuing after PASS or UNSUPPORTED, check no mounts leaked.
	if [ "$result" = 0 ] || [ "$result" = 77 ]; then
		mount -p | sort > "$work/mounts.current"
		if ! cmp -s "$work/mounts.baseline" "$work/mounts.current"; then
			diff -u "$work/mounts.baseline" "$work/mounts.current" > "$prefix.mount-diff.txt" || :
			printf '%s\tFAIL-MOUNTS\t%s\t%s\n' "$seq" "$result" "$prefix.log" >> "$work/summary.tsv"
			echo "FAIL: mount inventory changed; inspect $prefix.mount-diff.txt" >&2
			exit 1
		fi
	fi

	case "$result" in
		0)
			status=PASS
			passed=$((passed + 1))
			;;
		77)
			status=UNSUPPORTED
			unsupported=$((unsupported + 1))
			;;
		*)
			printf '%s\tFAIL\t%s\t%s\n' "$seq" "$result" "$prefix.log" >> "$work/summary.tsv"
			echo "FAIL: $phase exit=$result; stopped, see $prefix.log" >&2
			exit "$result"
			;;
	esac

	printf '%s\t%s\t%s\t%s\n' "$seq" "$status" "$result" "$prefix.log" >> "$work/summary.tsv"
	echo "END $phase: $status"
}

run_test()
{
	full_test_name=$1
	shift
	step "$full_test_name" sh "$root/test.sh" run "$full_test_name" "$@"
}

missing()
{
	label=$1
	shift
	if [ "$plan" = 1 ]; then
		printf 'CONDITIONAL %s: %s\n' "$label" "$*"
		return
	fi

	not_run=$((not_run + 1))
	printf -- '-\tNOT-RUN\t-\t%s: %s\n' "$label" "$*" >> "$work/summary.tsv"
	echo "NOT RUN: $label: $*"
}

unsupported_build()
{
	echo 'UNSUPPORTED: kernel has no MAC; test-policy build unavailable'
	return 77
}

if [ "$plan" != 1 ]; then
	[ "$(uname -s)" = FreeBSD ] && [ "$(id -u)" = 0 ] || {
		echo 'FreeBSD host root required' >&2
		exit 2
	}
	for command in cc tee jail jls jexec timeout sha256 sysctl; do
		command -v "$command" > /dev/null || exit 2
	done

	[ "$(sysctl -n debug.witness.watch)" = 1 ] || {
		echo 'Enable debug.witness.watch=1 before a diagnostic full run' >&2
		exit 2
	}
	parent=$(realpath "$parent")
	server_root=$(realpath "$server_root")
	client_root=$(realpath "$client_root")
	[ "$server_root" != / ] && [ "$client_root" != / ] || exit 2
	case "$server_root/" in
		"$client_root/"*)
			echo 'Jail roots must be disjoint' >&2
			exit 2
			;;
	esac

	case "$client_root/" in
		"$server_root/"*)
			echo 'Jail roots must be disjoint' >&2
			exit 2
			;;
	esac

	case "$parent/" in
		"$server_root/"* | "$client_root/"*)
			echo 'Work parent must be outside the jail roots' >&2
			exit 2
			;;
	esac

	case "$parent$server_root$client_root" in
		*[[:space:]]*)
			echo 'No whitespace in test paths' >&2
			exit 2
			;;
	esac

	for base in "$server_root" "$client_root"; do
		[ -d "$base/tmp" ] && [ -x "$base/bin/sh" ] && [ -x "$base/usr/bin/id" ] || {
			echo "Incomplete jail base: $base" >&2
			exit 2
		}
	done

	for pair in server client; do
		case "$pair" in
			server)
				name=$server_jail
				base=$server_root
				;;
			client)
				name=$client_jail
				base=$client_root
				;;
		esac

		if reported=$(jls -j "$name" -n path 2> /dev/null); then
			case "$reported" in
				path=*)
					actual=${reported#path=}
					;;
				*)
					exit 2
					;;
			esac

			[ "$(realpath "$actual")" = "$base" ] || {
				echo 'Jail name/root mismatch' >&2
				exit 2
			}
		fi
	done

	work=$(mktemp -d "$parent/unionfs-full.XXXXXXXX")
	trap finish EXIT
	trap 'exit 130' HUP INT TERM
	record_environment
	# Restarting a jail does not detach host mounts under its root. Refuse
	# to proceed over retained fixtures rather than silently force-unmounting.
	if ! awk -v a="$server_root/" -v b="$client_root/" '
  index($2,a)==1||index($2,b)==1 {print "Retained jail mount: " $2;bad=1} END {exit bad}' "$work/mounts.baseline"; then
		echo 'Resolve the printed mounts before restarting test jails' >&2
		exit 2
	fi

	printf 'step\tstatus\texit\tlog\n' > "$work/summary.tsv"
	depth_count=0
	point_sum=0
	for depth in $depths; do
		depth_count=$((depth_count + 1))
		point_sum=$((point_sum + 2 * depth + 3))
	done

	echo "Full run logs: $work; depths=$depths"
	echo "Stack cases: stacked=$((22 * depth_count)) interleaved=$((93 * depth_count)) cut=$((135 * point_sum * cut_rounds)); overlap variants=$((2 * depth_count))"
	if [ -z "$zfs_parent" ] && command -v zfs > /dev/null 2>&1; then
		candidate=$(
			df -P "$parent" | awk 'NR==2 {print $1}'
		)
		if [ "$(
			zfs list -H -o type "$candidate" 2> /dev/null || :
		)" = filesystem ]; then
			zfs_parent=$candidate
		fi
	fi

	{
		printf 'depths=%s\nparent=%s\nserver=%s %s\nclient=%s %s\n' "$depths" "$parent" "$server_jail" "$server_root" "$client_jail" "$client_root"
		printf 'stress_rounds=%s\nalias_rounds=%s\noverlap_rounds=%s\ncut_rounds=%s\nzfs_parent=%s\nkernel_build=%s\n' "$stress_rounds" "$alias_rounds" "$overlap_rounds" "$cut_rounds" "$zfs_parent" "$kernel_build"
	} > "$work/configuration.txt"
fi

# Explicit policy build; no module installation and no existing policy changes.
if [ "$plan" = 1 ] || sysctl -n security.mac.version > /dev/null 2>&1; then
	if [ -n "$kernel_build" ]; then
		step build-mac sh "$root/test.sh" build mac-policy "KERNBUILDDIR=$kernel_build" clean all
	else
		step build-mac sh "$root/test.sh" build mac-policy clean all
	fi

else
	step build-mac unsupported_build
fi

step restart-server restart_one "$server_jail" "$server_root"
step restart-client restart_one "$client_jail" "$client_root"
run_test repro-append "$parent"
run_test smoke "$parent"
run_test aliases "$parent"
run_test legacy-aliases "$parent"
run_test alias-lifecycle "$alias_rounds" "$parent"
run_test stress "$stress_rounds" "$parent"
run_test stress --force-unmount "$stress_rounds" "$parent"
for kind in native tmpfs; do
	run_test writecount "$kind" "$parent"
	run_test inherited "$kind"
	run_test basic-usage "$kind" "$parent"
	run_test readonly "$kind" "$parent"
	run_test security "$kind" "$parent"
	run_test boundaries "$kind" "$parent"
	run_test ipc "$kind" all "$parent"
	run_test mac "$kind"
done

for depth in $depths; do
	for topology in lower upper mixed; do
		for operation in append direct truncate setattr parallel held-read mmap; do
			run_test stacked "$depth" "$topology" "$operation" "$parent"
		done
	done

	run_test stacked "$depth" lower upper-preserved "$parent"
	for bridges in cache nocache mixed; do
		for topology in lower upper mixed; do
			for operation in direct bridge middle append truncate setattr parallel held-read mmap cascade; do
				run_test interleaved "$depth" "$topology" "$operation" "$bridges" "$parent"
			done
		done

		run_test interleaved "$depth" lower upper-preserved "$bridges" "$parent"
	done

	for mode in cache nocache; do
		run_test overlap "$depth" "$overlap_rounds" "$mode" "$parent"
	done

	# cut-matrix exercises all mixed-bridge cases; fill cache/nocache below.
	run_test cut-matrix "$depth" "$cut_rounds" "$parent"
	round=1
	while [ "$round" -le "$cut_rounds" ]; do
		for bridges in cache nocache; do
			for topology in lower upper mixed; do
				points='a b c'
				level=1
				while [ "$level" -le "$depth" ]; do
					points="$points u$level n$level"
					level=$((level + 1))
				done

				for point in $points; do
					for mode in normal force cascade; do
						for state in idle held race mmap race-map; do
							run_test cut "$depth" "$point" "$mode" "$state" "$topology" "$bridges" "$parent"
						done
					done
				done
			done
		done

		round=$((round + 1))
	done
done

# Refresh both test jail instances again immediately before jail workloads.
step restart-server restart_one "$server_jail" "$server_root"
step restart-client restart_one "$client_jail" "$client_root"
for side in server client; do
	case "$side" in
		server)
			name=$server_jail
			base=$server_root
			;;
		client)
			name=$client_jail
			base=$client_root
			;;
	esac

	for kind in native tmpfs; do
		run_test jail-usage "$kind" "$name" "$base"
		run_test jail-file "$kind" "$name" "$base"
	done

	run_test jail-user "$name" "$base"
	run_test jail-lifecycle "$base"
done

for kind in native tmpfs; do
	run_test jail-peer "$kind" "$server_jail" "$server_root" "$client_jail" "$client_root"
	run_test jail-peer "$kind" "$client_jail" "$client_root" "$server_jail" "$server_root"
done

if [ -n "$zfs_parent" ]; then
	run_test zfs-clone "$zfs_parent" "$parent"
else
	missing zfs-clone 'no native ZFS parent detected; specify --zfs-parent DATASET'
fi

if [ "$plan" = 1 ]; then
	echo "Planned top-level steps: $seq (cut-matrix steps contain additional cases). No commands executed."
	exit 0
fi

finished=1
echo "COMPLETE: passed=$passed unsupported=$unsupported not-run=$not_run; logs=$work"
echo 'Review console/dmesg separately; userspace completion does not certify WITNESS silence.'
# No unavailable combination is counted as a pass or silently omitted.
if [ "$unsupported" -gt 0 ] || [ "$not_run" -gt 0 ]; then
	exit 77
fi
