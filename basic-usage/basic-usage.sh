#!/bin/sh
# Copyright (c) 2026 Eduard Siboshvili
#
# SPDX-License-Identifier: BSD-2-Clause

set -eu
[ "${1-}" = --run ] && [ "$#" -le 3 ] || {
	echo "Usage: sh $0 --run [native|tmpfs] [parent]" >&2
	exit 2
}
kind=${2:-native}
case "$kind" in
	native | tmpfs)
		;;
	*)
		echo 'Expected native or tmpfs' >&2
		exit 2
		;;
esac

[ "$(uname -s)" = FreeBSD ] && [ "$(id -u)" = 0 ] || {
	echo 'FreeBSD root required' >&2
	exit 2
}
script_dir=$(
	CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P
)
parent=$(
	CDPATH='' cd -- "${3:-/var/tmp}" && pwd -P
)
case "$parent" in
	*[[:space:]]*)
		echo 'Parent must have no whitespace' >&2
		exit 2
		;;
esac

t=$(mktemp -d "$parent/unionfs-basic.XXXXXXXX")
union_mounted=0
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
		echo "FAIL: stage=$stage status=$rc; retained mounts and files: $t" >&2
		exit "$rc"
	fi

	echo "PASS: ordinary unmount and unchanged lower; kept files and logs: $t"
}

trap finish EXIT
trap 'exit 1' HUP INT TERM
echo "Work directory: $t"
mkdir "$t/lower" "$t/upper" "$t/results"
if [ "$kind" = tmpfs ]; then
	mount -t tmpfs -o size=64m tmpfs "$t/upper"
	tmpfs_mounted=1
fi

stage=whiteout-preflight
echo "BEGIN: $stage"
cc -std=c11 -Wall -Wextra -Werror -O2 "$script_dir/usage_check.c" -o "$t/usage_check"
if "$t/usage_check" whiteout "$t/upper"; then
	:
else
	rc=$?
	if [ "$rc" = 77 ] && [ "$tmpfs_mounted" = 1 ]; then
		umount "$t/upper"
		tmpfs_mounted=0
	fi

	exit "$rc"
fi

sh "$script_dir/fixtures.sh" "$t/lower" "$t/upper"
manifest_lower()
{
	sh "$script_dir/manifest.sh" "$t/lower"
}

manifest_lower > "$t/lower-before"
mount_union()
{
	mount -t unionfs -o "$1" "$t/lower" "$t/upper"
	union_mounted=1
}

unmount_union()
{
	umount "$t/upper"
	union_mounted=0
}

stage=read-only-deferred-state
echo "BEGIN: $stage"
mount_union below
# Read-only access must not create a regular upper copy.
cat "$t/upper/append" > "$t/results/initial-read"
unmount_union
[ ! -e "$t/upper/append" ] || {
	echo 'FAIL: read copied up a regular file' >&2
	exit 1
}
echo 'PASS: mount and read preserve deferred file copy-up'
stage=ordinary-workload
echo "BEGIN: $stage"
mount_union below
sh "$script_dir/workload.sh" exercise "$t/upper" "$t/results" "$t/usage_check"
stage=first-unmount
echo "BEGIN: $stage"
unmount_union
printf 'original\nchanged\n' > "$t/results/expected-append"
cmp "$t/results/expected-append" "$t/upper/append"
manifest_lower > "$t/lower-after"
cmp "$t/lower-before" "$t/lower-after"
echo 'PASS: physical upper data and unchanged lower after unmount'
stage=remount
echo "BEGIN: $stage"
mount_union below
sh "$script_dir/workload.sh" verify "$t/upper" "$t/results" "$t/usage_check"
unmount_union
stage=read-only-mount
echo "BEGIN: $stage"
mount_union ro,below
sh "$script_dir/workload.sh" readonly "$t/upper" "$t/results" "$t/usage_check"
unmount_union
echo 'PASS: read-only mount rejects namespace, content and metadata changes'
manifest_lower > "$t/lower-final"
cmp "$t/lower-before" "$t/lower-final"
stage=tmpfs-unmount
echo "BEGIN: $stage"
if [ "$tmpfs_mounted" = 1 ]; then
	umount "$t/upper"
	tmpfs_mounted=0
fi

stage=complete
echo "BEGIN: $stage"
