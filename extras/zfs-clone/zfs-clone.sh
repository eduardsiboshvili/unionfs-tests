#!/bin/sh
# Copyright (c) 2026 Eduard Siboshvili
#
# SPDX-License-Identifier: BSD-2-Clause

set -eu

if [ "${1-}" != --run ] || [ -z "${2-}" ]; then
	echo "Usage: sh $0 --run EXISTING_PARENT_DATASET [temporary-directory]" >&2
	echo 'Creates and removes only a uniquely named test child of that dataset.' >&2
	exit 2
fi

[ "$(uname -s)" = FreeBSD ] || exit 77
[ "$(id -u)" = 0 ] || exit 77
parent=$2
case "$parent" in
	-* | *[@#%]* | *[[:space:]]*)
		echo 'Expected a filesystem dataset name' >&2
		exit 2
		;;
esac

[ "$(zfs list -H -o type "$parent")" = filesystem ] || exit 2
work=$(mktemp -d "${3:-/var/tmp}/zfs-file-cow.XXXXXXXX")
work=$(
	CDPATH= cd -- "$work" && pwd -P
)
case "$work" in
	*[[:space:]]*)
		echo 'No whitespace in parent path' >&2
		exit 2
		;;
esac

lab="$parent/nullfs-cow-${work##*/}"
base="$lab/base"
snapshot="$base@baseline"
clone_a="$lab/clone-a"
clone_b="$lab/clone-b"
have_lab=0
have_base=0
have_snapshot=0
have_a=0
have_b=0
mount_a=0
mount_b=0
mount_c=0

cleanup()
{
	rc=$?
	trap - EXIT HUP INT TERM
	set +e
	failed=0
	if [ "$mount_c" = 1 ]; then
		umount "$work/target-c" || failed=1
	fi

	if [ "$mount_b" = 1 ]; then
		umount "$work/target-b" || failed=1
	fi

	if [ "$mount_a" = 1 ]; then
		umount "$work/target-a" || failed=1
	fi

	# Never destroy datasets while a test nullfs mount failed to detach.
	# No recursive, forced, or parent-dataset destruction is used.
	if [ "$failed" = 0 ]; then
		if [ "$have_b" = 1 ]; then
			zfs destroy "$clone_b" || failed=1
		fi

		if [ "$have_a" = 1 ]; then
			zfs destroy "$clone_a" || failed=1
		fi
	fi

	if [ "$failed" = 0 ] && [ "$have_snapshot" = 1 ]; then
		zfs destroy "$snapshot" || failed=1
	fi

	if [ "$failed" = 0 ] && [ "$have_base" = 1 ]; then
		zfs destroy "$base" || failed=1
	fi

	if [ "$failed" = 0 ] && [ "$have_lab" = 1 ]; then
		zfs destroy "$lab" || failed=1
	fi

	if [ "$failed" = 0 ] && [ "$rc" = 0 ]; then
		rm -rf "$work"
		echo 'PASS: file mounts and temporary ZFS datasets removed'
	else
		echo "Test directory: $work; test dataset: $lab" >&2
		echo 'Inspect the remaining objects; the parent dataset was not destroyed.' >&2
		rc=1
	fi

	exit "$rc"
}

trap cleanup EXIT
trap 'exit 1' HUP INT TERM

mkdir "$work/base" "$work/clone-a" "$work/clone-b"
printf 'covered!\n' > "$work/target-a"
printf 'covered!\n' > "$work/target-b"
printf 'covered!\n' > "$work/target-c"
echo "Temporary ZFS test dataset: $lab"
zfs create -o canmount=off -o mountpoint=none "$lab"
have_lab=1
zfs create -o canmount=noauto -o mountpoint="$work/base" \
	-o readonly=off -o atime=off -o snapdir=visible \
	-o sharenfs=off -o sharesmb=off "$base"
have_base=1
zfs mount "$base"
printf 'original\n' > "$work/base/cow-test.conf"
printf 'untouched dataset file\n' > "$work/base/other-file"
zfs snapshot "$snapshot"
have_snapshot=1
zfs clone -o canmount=noauto -o mountpoint="$work/clone-a" \
	-o readonly=off -o sharenfs=off -o sharesmb=off "$snapshot" "$clone_a"
have_a=1
zfs clone -o canmount=noauto -o mountpoint="$work/clone-b" \
	-o readonly=off -o sharenfs=off -o sharesmb=off "$snapshot" "$clone_b"
have_b=1
zfs mount "$clone_a"
zfs mount "$clone_b"
[ "$(zfs get -H -o value origin "$clone_a")" = "$snapshot" ]
[ "$(zfs get -H -o value origin "$clone_b")" = "$snapshot" ]
cmp "$work/base/other-file" "$work/clone-a/other-file"
cmp "$work/base/other-file" "$work/clone-b/other-file"
echo 'PASS: two writable dataset clones with the expected snapshot origin'

mount -t nullfs "$work/clone-a/cow-test.conf" "$work/target-a"
mount_a=1
mount -t nullfs "$work/clone-b/cow-test.conf" "$work/target-b"
mount_b=1
mount -t nullfs "$work/target-a" "$work/target-c"
mount_c=1
printf 'changed-a\n' >> "$work/target-c"
printf 'original\nchanged-a\n' > "$work/expected"
cmp "$work/expected" "$work/target-a"
cmp "$work/expected" "$work/clone-a/cow-test.conf"
printf 'original\n' > "$work/expected"
cmp "$work/expected" "$work/base/cow-test.conf"
cmp "$work/expected" "$work/target-b"
cmp "$work/expected" "$work/base/.zfs/snapshot/baseline/cow-test.conf"
echo 'PASS: writing one mounted clone file preserves base, snapshot, and sibling clone'

printf 'changed-b\n' >> "$work/target-b"
printf 'original\nchanged-b\n' > "$work/expected"
cmp "$work/expected" "$work/clone-b/cow-test.conf"
printf 'original\nchanged-a\n' > "$work/expected"
cmp "$work/expected" "$work/target-a"
echo 'PASS: sibling clone writes are independent'

printf 'base-after-snapshot\n' >> "$work/base/cow-test.conf"
printf 'original\nbase-after-snapshot\n' > "$work/expected"
cmp "$work/expected" "$work/base/cow-test.conf"
printf 'original\nchanged-a\n' > "$work/expected"
cmp "$work/expected" "$work/target-a"
printf 'original\nchanged-b\n' > "$work/expected"
cmp "$work/expected" "$work/target-b"
echo 'PASS: later base changes do not appear in either clone'

if (
	printf 'forbidden\n' >> "$work/base/.zfs/snapshot/baseline/cow-test.conf"
) \
	2> "$work/snapshot-write-error"; then
	echo 'FAIL: snapshot accepted a write' >&2
	exit 1
fi

printf 'original\n' > "$work/expected"
cmp "$work/expected" "$work/base/.zfs/snapshot/baseline/cow-test.conf"
echo 'PASS: snapshot remains read-only'

if zfs destroy "$snapshot" > "$work/snapshot-destroy-output" 2>&1; then
	have_snapshot=0
	echo 'FAIL: origin snapshot was destroyed while clones depend on it' >&2
	exit 1
fi

echo 'PASS: dependent clones prevent origin snapshot destruction'

echo 'Dataset space accounting (not a per-file allocation measurement):'
zfs get -p -o name,property,value used,referenced,written "$base" "$clone_a" "$clone_b"
echo 'All six ZFS functional checks passed. Inspect console/dmesg for WITNESS diagnostics.'
