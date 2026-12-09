#!/bin/sh
# Copyright (c) 2026 Eduard Siboshvili
#
# SPDX-License-Identifier: BSD-2-Clause

# Upper-only namespace checks, including filesystems without native whiteouts.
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
t=$(mktemp -d "$parent/unionfs-readonly.XXXXXXXX")
finish()
{
	rc=$?
	trap - EXIT HUP INT TERM
	if [ "$rc" -ne 0 ]; then
		echo "FAIL: retained mounts and files: $t" >&2
		exit "$rc"
	fi

	echo "PASS: read-only upper-only checks, unchanged upper and ordinary unmount; kept $t"
}

trap finish EXIT
trap 'exit 1' HUP INT TERM
echo "Work directory: $t"
cc -std=c11 -Wall -Wextra -Werror -O2 "$script_dir/usage_check.c" -o "$t/usage_check"
mkdir "$t/lower" "$t/upper"
if [ "$kind" = tmpfs ]; then
	mount -t tmpfs -o size=64m tmpfs "$t/upper"
fi

mkdir "$t/upper/upper-empty"
printf 'original\n' > "$t/upper/append"
printf 'permissions-original\n' > "$t/upper/permissions"
printf 'upper-only\n' > "$t/upper/upper-only"
chmod 0600 "$t/upper/permissions"
chown 1:1 "$t/upper/permissions"
sh "$script_dir/manifest.sh" "$t/upper" > "$t/upper-before"
mount -t unionfs -o ro,below "$t/lower" "$t/upper"
"$t/usage_check" readonly "$t/upper"
umount "$t/upper"
sh "$script_dir/manifest.sh" "$t/upper" > "$t/upper-after"
cmp "$t/upper-before" "$t/upper-after"
if [ "$kind" = tmpfs ]; then
	umount "$t/upper"
fi
