#!/bin/sh
# Copyright (c) 2026 Eduard Siboshvili
#
# SPDX-License-Identifier: BSD-2-Clause

# The host mounts unionfs; an existing jail only performs ordinary file I/O.
set -eu
[ "${1-}" = --run ] && [ "$#" = 4 ] || {
	echo "Usage: sh $0 --run native|tmpfs JAIL_NAME JAIL_ROOT" >&2
	exit 2
}
kind=$2
jail_name=$3
case "$kind" in
	native | tmpfs)
		;;
	*)
		exit 2
		;;
esac

[ "$(uname -s)" = FreeBSD ] && [ "$(id -u)" = 0 ] || {
	echo 'FreeBSD host root required' >&2
	exit 2
}
script_dir=$(
	CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P
)
jail_root=$(realpath "$4")
[ "$jail_root" != / ] || {
	echo 'A separate jail root is required' >&2
	exit 2
}
case "$jail_root" in
	*[[:space:]]*)
		echo 'Jail root must have no whitespace' >&2
		exit 2
		;;
esac

reported=$(jls -j "$jail_name" -n path)
case "$reported" in
	path=*)
		actual_root=${reported#path=}
		;;
	*)
		echo 'Cannot identify jail root' >&2
		exit 2
		;;
esac

[ "$(realpath "$actual_root")" = "$jail_root" ] || {
	echo 'Jail name and supplied root do not match' >&2
	exit 2
}
[ "$(jexec "$jail_name" /usr/bin/id -u)" = 0 ] || {
	echo 'jexec must run as jail root' >&2
	exit 2
}
t=$(mktemp -d /var/tmp/unionfs-jail-host.XXXXXXXX)
jwork=$(mktemp -d "$jail_root/tmp/unionfs-jail.XXXXXXXX")
inside=${jwork#"$jail_root"}
merged="$jwork/merged"
results="$jwork/results"
tmpfs_mounted=0
stage=setup
echo "BEGIN: $stage"
finish()
{
	rc=$?
	trap - EXIT HUP INT TERM
	if [ "$rc" = 77 ]; then
		echo "UNSUPPORTED: full namespace suite not run; kept files: $t" >&2
		exit 77
	fi

	if [ "$rc" -ne 0 ]; then
		echo "FAIL: stage=$stage status=$rc; retained mounts and files: $t $jwork" >&2
		exit "$rc"
	fi

	echo "PASS: jail workload, ordinary unmount and unchanged lower; kept $t $jwork"
}

trap finish EXIT
trap 'exit 1' HUP INT TERM
echo "Host work directory: $t"
echo "Jail work directory: $inside (host: $jwork)"
mkdir "$t/lower" "$merged" "$results"
cp "$script_dir/workload.sh" "$jwork/workload.sh"
if [ "$kind" = tmpfs ]; then
	mount -t tmpfs -o size=64m tmpfs "$merged"
	tmpfs_mounted=1
fi

stage=whiteout-preflight
echo "BEGIN: $stage"
cc -std=c11 -Wall -Wextra -Werror -O2 "$script_dir/usage_check.c" -o "$t/usage_check"
if "$t/usage_check" whiteout "$merged"; then
	:
else
	rc=$?
	if [ "$rc" = 77 ] && [ "$tmpfs_mounted" = 1 ]; then
		umount "$merged"
	fi

	exit "$rc"
fi

cp "$t/usage_check" "$jwork/usage_check"
chmod 0755 "$jwork/usage_check"
sh "$script_dir/fixtures.sh" "$t/lower" "$merged"
manifest_lower()
{
	sh "$script_dir/manifest.sh" "$t/lower"
}

manifest_lower > "$t/lower-before"
run_in_jail()
{
	jexec "$jail_name" /bin/sh "$inside/workload.sh" "$1" "$inside/merged" "$inside/results" "$inside/usage_check"
}

stage=jail-workload
echo "BEGIN: $stage"
mount -t unionfs -o below "$t/lower" "$merged"
run_in_jail exercise
stage=first-unmount
echo "BEGIN: $stage"
umount "$merged"
printf 'original\nchanged\n' > "$t/expected-append"
cmp "$t/expected-append" "$merged/append"
manifest_lower > "$t/lower-after"
cmp "$t/lower-before" "$t/lower-after"
echo 'PASS: host verifies physical upper and unchanged lower after jail writes'
stage=jail-remount
echo "BEGIN: $stage"
mount -t unionfs -o below "$t/lower" "$merged"
run_in_jail verify
umount "$merged"
stage=jail-readonly
echo "BEGIN: $stage"
mount -t unionfs -o ro,below "$t/lower" "$merged"
run_in_jail readonly
umount "$merged"
manifest_lower > "$t/lower-final"
cmp "$t/lower-before" "$t/lower-final"
stage=tmpfs-unmount
echo "BEGIN: $stage"
if [ "$tmpfs_mounted" = 1 ]; then
	umount "$merged"
fi

stage=complete
echo "BEGIN: $stage"
