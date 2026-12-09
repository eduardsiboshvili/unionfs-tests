#!/bin/sh
# Copyright (c) 2026 Eduard Siboshvili
#
# SPDX-License-Identifier: BSD-2-Clause

# Native FreeBSD regression stress for the unionfs-only patch series.
set -eu
# Keep diagnostics independent of per-workload stdout/stderr redirections.
exec 3>&1 4>&2
if [ "${1-}" != --run ]; then
	echo 'Usage: sh stress.sh --run [--force-unmount] [rounds=20] [temp-parent=/var/tmp]' >&2
	exit 2
fi

shift
force=0
if [ "${1-}" = --force-unmount ]; then
	force=1
	shift
fi

rounds=${1:-20}
parent=${2:-/var/tmp}
case "$rounds" in
	'' | *[!0-9]*)
		echo 'rounds must be 1..1000' >&2
		exit 2
		;;
esac

if [ "$rounds" -lt 1 ] || [ "$rounds" -gt 1000 ]; then
	exit 2
fi

if [ "$#" -gt 2 ]; then
	exit 2
fi

if [ "$(uname -s)" != FreeBSD ] || [ "$(id -u)" -ne 0 ]; then
	echo 'Run as root on FreeBSD, with the updated unionfs loaded.' >&2
	exit 2
fi

for command in cc timeout sha256 mount umount; do
	command -v "$command" > /dev/null || {
		echo "Missing command: $command" >&2
		exit 2
	}
done

here=$(
	CDPATH= cd -- "$(dirname -- "$0")" && pwd
)
work=$(mktemp -d "$parent/unionfs-clean-stress.XXXXXX")
union_path=
tmpfs_path=
worker_pid=
passed=0
uncertain=0
unmount_failed=0
step=setup

bounded()
{
	if timeout -k 5 60 "$@"; then
		return 0
	else
		result=$?
		case "$result" in
			124 | 137)
				uncertain=1
				;;
		esac

		if [ "$1" = umount ]; then
			unmount_failed=1
			# Snapshot the first failure before cleanup can retry or change the state.
			mount -p > "$work/unmount-mounts.log" 2>&1 || :
			sysctl vfs.unionfs_ndeferred > "$work/unmount-deferred.log" 2>&1 || :
			diagnostic_path=${union_path:-$tmpfs_path}
			if [ -n "$diagnostic_path" ]; then
				timeout -k 2 10 fstat -f "$diagnostic_path" > "$work/unmount-fstat.log" 2>&1 || :
			fi

			dmesg > "$work/unmount-dmesg.log" 2>&1 || :
		fi

		echo "FAIL: $step (status $result); see logs in $work" >&4
		return "$result"
	fi

}

# Handle failures after the command redirection has been unwound.  Do not
# depend on errexit/trap behavior inside a redirected shell function.
logged()
{
	log_path=$1
	shift
	if bounded "$@" >> "$log_path" 2>&1; then
		return 0
	else
		log_status=$?
		echo "Workload log: $log_path" >&4
		exit "$log_status"
	fi

}

cleanup()
{
	status=$?
	exec 1>&3 2>&4
	trap - EXIT HUP INT TERM
	if [ -n "$worker_pid" ]; then
		: > "$work/stop"
		if wait "$worker_pid"; then
			:
		else
			result=$?
			case "$result" in
				124 | 137)
					uncertain=1
					;;
			esac

			status=1
		fi

		worker_pid=
	fi

	if [ "$uncertain" -eq 1 ]; then
		echo "Timed-out command may still be in the kernel; retained mounts and $work" >&2
		exit 1
	fi

	if [ "$unmount_failed" -eq 1 ]; then
		echo "First unmount failure retained without retry: $work (step: $step)" >&2
		exit 1
	fi

	if [ "$status" -ne 0 ] || [ "$passed" -ne 1 ]; then
		echo "Stopped during: $step (exit status $status)" >&2
		echo "Retained mounts and test files for diagnosis: $work" >&2
		exit 1
	fi

	# Never detach a backing filesystem while the union mount may remain.
	if [ -n "$union_path" ]; then
		if ! bounded umount "$union_path"; then
			echo "Unionfs unmount failed; retained $work" >&2
			exit 1
		fi
	fi

	if [ -n "$tmpfs_path" ]; then
		if ! bounded umount "$tmpfs_path"; then
			echo "Tmpfs unmount failed; retained $work" >&2
			exit 1
		fi
	fi

	# Keep data and logs even on success; there is no recursive deletion.
	echo "Kept test files and logs: $work"
	exit "$status"
}

trap cleanup EXIT
trap 'exit 1' HUP INT TERM

echo "Work directory: $work"
step=compile
cc -std=c11 -O2 -Wall -Wextra -Werror -pthread "$here/stress_io.c" -o "$work/stress_io"
runner=$work/stress_io
mkdir "$work/lower" "$work/native-upper" "$work/tmpfs-upper"
printf 'seed\n' > "$work/lower/append"
"$runner" seed "$work/lower/held"
ln "$work/lower/held" "$work/lower/held-link"
r=0
while [ "$r" -lt "$rounds" ]; do
	mkdir "$work/lower/round-$r"
	slot=0
	while [ "$slot" -lt 16 ]; do
		name=$(printf 'a-%02d' "$slot")
		"$runner" seed "$work/lower/round-$r/$name"
		slot=$((slot + 1))
	done

	r=$((r + 1))
done

find -s "$work/lower" -type f -exec sha256 {} + > "$work/lower-before.sha256"

# Data copy-up with a native upper (ZFS on the user's machine).
step='mount native upper'
bounded mount -t unionfs -o below "$work/lower" "$work/native-upper"
union_path=$work/native-upper
step='concurrent native append'
logged "$work/native-append.log" "$runner" append "$union_path" 8 256
logged "$work/native-append.log" "$runner" check-append "$union_path" 8 256
step='unmount native upper'
bounded umount "$union_path"
union_path=
logged "$work/native-append.log" "$runner" check-append "$work/native-upper" 8 256
echo 'native upper: concurrent append and post-unmount data: PASS'

# Namespace operations require a whiteout-capable upper.
step='mount tmpfs upper'
bounded mount -t tmpfs -o size=256m tmpfs "$work/tmpfs-upper"
tmpfs_path=$work/tmpfs-upper
step='mount union on tmpfs'
bounded mount -t unionfs -o below "$work/lower" "$work/tmpfs-upper"
union_path=$work/tmpfs-upper
step='reverse pathname lookup'
bounded sh -c 'cd "$1" && /bin/pwd -P' sh "$union_path/round-0" > "$work/getcwd.log"
bounded realpath "$union_path/held" > "$work/realpath.log"
printf '%s\n' "$union_path/round-0" > "$work/getcwd.expected"
printf '%s\n' "$union_path/held" > "$work/realpath.expected"
cmp "$work/getcwd.expected" "$work/getcwd.log"
cmp "$work/realpath.expected" "$work/realpath.log"
echo 'tmpfs upper: getcwd and realpath: PASS'
step='repeated lower lookups with held descriptors'
logged "$work/lower-lookup.log" "$runner" lookup "$union_path" 8 128
echo 'tmpfs upper: repeated lower lookups with held descriptors: PASS'

# Pin both hardlink names before copy-up: cache keys must keep them separate.
step='independent copy-up of lower hardlink names'
exec 8< "$union_path/held"
exec 9< "$union_path/held-link"
bounded sh -c 'printf "upper-only\n" > "$1"' sh "$union_path/held-link"
bounded cat "$union_path/held-link" > "$work/hardlink-upper.actual"
printf 'upper-only\n' > "$work/hardlink-upper.expected"
cmp "$work/hardlink-upper.expected" "$work/hardlink-upper.actual"
logged "$work/lower-lookup.log" "$runner" lookup "$union_path" 8 16
exec 8<&-
exec 9<&-
echo 'tmpfs upper: lower hardlink names have independent copy-up: PASS'

step='concurrent tmpfs append'
logged "$work/tmpfs-append.log" "$runner" append "$union_path" 8 256
logged "$work/tmpfs-append.log" "$runner" check-append "$union_path" 8 256
echo 'tmpfs upper: concurrent append: PASS'

r=0
while [ "$r" -lt "$rounds" ]; do
	step="namespace round $r: workload"
	echo "namespace round $((r + 1))/$rounds" >&3
	logged "$work/namespace.log" "$runner" namespace "$union_path/round-$r" 9 128
	# Finish deleting both names and verify that whiteouts hide every lower.
	slot=0
	while [ "$slot" -lt 16 ]; do
		suffix=$(printf '%02d' "$slot")
		step="namespace round $r: remove slot $suffix"
		bounded rm -f "$union_path/round-$r/a-$suffix" "$union_path/round-$r/b-$suffix"
		step="namespace round $r: verify removed slot $suffix"
		test ! -e "$union_path/round-$r/a-$suffix"
		test ! -e "$union_path/round-$r/b-$suffix"
		slot=$((slot + 1))
	done

	r=$((r + 1))
done

echo "tmpfs upper: concurrent rename/unlink/read ($rounds fresh rounds): PASS"

if [ "$force" -eq 1 ]; then
	step='open descriptors before forced unmount'
	timeout -k 5 60 "$runner" forced "$union_path" 8 1 "$work/ready" "$work/stop" > "$work/forced-unmount.log" 2>&1 &
	worker_pid=$!
	# Bounded readiness polling; the runner starts no opens after reporting failure.
	n=0
	while [ ! -f "$work/ready" ]; do
		if ! kill -0 "$worker_pid" 2> /dev/null; then
			echo 'Descriptor workers exited before becoming ready' >&2
			exit 1
		fi

		n=$((n + 1))
		if [ "$n" -ge 10 ]; then
			echo 'Descriptor readiness timeout' >&2
			exit 1
		fi

		sleep 1
	done

	step='forced unionfs unmount with active readers'
	logged "$work/forced-unmount.log" umount -f "$union_path"
	union_path=
	# Keep workers running briefly after umount returns to exercise held FDs.
	sleep 1
	: > "$work/stop"
	if wait "$worker_pid"; then
		:
	else
		result=$?
		case "$result" in
			124 | 137)
				uncertain=1
				;;
		esac

		exit 1
	fi

	worker_pid=
	echo 'tmpfs upper: forced unmount with held descriptors: PASS'
else
	step='unmount tmpfs union'
	bounded umount "$union_path"
	union_path=
fi

step='verify hardlink copy-up after union unmount'
test ! -e "$tmpfs_path/held"
test "$(cat "$tmpfs_path/held-link")" = upper-only
step='tmpfs append after union unmount'
logged "$work/tmpfs-append.log" "$runner" check-append "$tmpfs_path" 8 256
echo 'tmpfs upper: appended data after unionfs unmount: PASS'
step='unmount tmpfs backing'
bounded umount "$tmpfs_path"
tmpfs_path=
step='verify complete lower tree unchanged'
find -s "$work/lower" -type f -exec sha256 {} + > "$work/lower-after.sha256"
cmp "$work/lower-before.sha256" "$work/lower-after.sha256"
echo 'lower filesystem: all original file hashes unchanged: PASS'
passed=1
