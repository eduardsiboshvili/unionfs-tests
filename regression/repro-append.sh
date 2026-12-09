#!/bin/sh
# Copyright (c) 2026 Eduard Siboshvili
#
# SPDX-License-Identifier: BSD-2-Clause

# Copy-up through a stock nullfs file mount must preserve the alias lock.
set -eu
if [ "${1-}" != --run ]; then
	echo "Usage: sh $0 --run [temporary-directory-parent]" >&2
	exit 2
fi

[ "$(uname -s)" = FreeBSD ] && [ "$(id -u)" = 0 ] || {
	echo 'Run as root on FreeBSD.' >&2
	exit 2
}
t=$(mktemp -d "${2:-/var/tmp}/repro-append.XXXXXXXX")
echo "Work directory: $t"
finish()
{
	rc=$?
	trap - EXIT HUP INT TERM
	if [ "$rc" -ne 0 ]; then
		echo "FAIL: retained mounts and files: $t" >&2
	fi

	exit "$rc"
}

trap finish EXIT
trap 'exit 1' HUP INT TERM
mkdir "$t/lower" "$t/upper" "$t/upper-view" "$t/targets"
mount -t nullfs "$t/upper" "$t/upper-view"
mount -t unionfs -o below "$t/lower" "$t/upper"
printf 'original\n' > "$t/lower/file"
touch "$t/targets/file"
mount -t nullfs "$t/upper/file" "$t/targets/file"
test ! -e "$t/upper-view/file"
printf 'original\n' > "$t/original"
cmp "$t/original" "$t/targets/file"
test ! -e "$t/upper-view/file"
echo 'PASS: mount and read preserve deferred copy-up'
printf 'changed\n' >> "$t/targets/file"
printf 'original\nchanged\n' > "$t/changed"
cmp "$t/changed" "$t/targets/file"
cmp "$t/changed" "$t/upper-view/file"
cmp "$t/original" "$t/lower/file"
echo 'PASS: append through stock nullfs, physical upper and unchanged lower'
umount "$t/targets/file"
umount "$t/upper"
umount "$t/upper-view"
cmp "$t/changed" "$t/upper/file"
cmp "$t/original" "$t/lower/file"
echo 'PASS: ordinary unmount and data after unmount'
echo "Kept test files: $t"
