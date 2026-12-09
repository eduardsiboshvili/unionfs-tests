#!/bin/sh
# Copyright (c) 2026 Eduard Siboshvili
#
# SPDX-License-Identifier: BSD-2-Clause

set -eu
[ "${1-}" = --run ] && [ "$#" -le 3 ] || {
	echo "Usage: sh $0 --run [tmpfs|native] [parent:/var/tmp]" >&2
	exit 2
}
kind=${2:-tmpfs}
case "$kind" in
	tmpfs | native)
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
parent=$(realpath "${3:-/var/tmp}")
uid=$(id -u nobody)
gid=$(id -g nobody)
[ "$uid" != 0 ] || exit 2
t=$(mktemp -d "$parent/unionfs-sec.XXXXXXXX")
stage=setup
finish()
{
	rc=$?
	trap - EXIT HUP INT TERM
	if [ "$rc" -ne 0 ]; then
		echo "FAIL/UNSUPPORTED: stage=$stage status=$rc; retained mounts/files: $t" >&2
		exit "$rc"
	fi

	echo "PASS: DAC and read-only routes, lower preservation, ordinary unmount; kept $t"
}

trap finish EXIT
trap 'exit 1' HUP INT TERM
echo "Work directory: $t; upper=$kind; test uid=$uid gid=$gid"
chmod 0755 "$t"
cc -std=c11 -Wall -Wextra -Werror -O2 "$script_dir/security_io.c" -o "$t/security_io"
cc -std=c11 -Wall -Wextra -Werror -O2 "$script_dir/mount_io.c" -o "$t/mount_io"
mkdir "$t/lower" "$t/upper" "$t/raw" "$t/cache" "$t/nocache" "$t/chain2" "$t/chain3"
if [ "$kind" = tmpfs ]; then
	mount -t tmpfs -o size=64m tmpfs "$t/upper"
fi

chmod 0755 "$t/lower" "$t/upper"
mkdir "$t/lower/ordinary" "$t/lower/onlydir" "$t/lower/denied"
printf 'private\n' > "$t/lower/secret"
printf 'hidden\n' > "$t/lower/denied/hidden"
printf 'outside\n' > "$t/lower/outside"
printf 'ordinary readable\n' > "$t/lower/ordinary/ok"
chmod 0600 "$t/lower/secret"
chmod 0000 "$t/lower/denied"
mkdir "$t/upper/ordinary" "$t/upper/denied" "$t/upper/sticky" "$t/upper/upper-empty"
chmod 0000 "$t/upper/denied"
chmod 1777 "$t/upper/sticky"
printf 'root-owned\n' > "$t/upper/sticky/root-file"
printf 'owned\n' > "$t/upper/owned"
chown "$uid:$gid" "$t/upper/owned"
printf 'append\n' > "$t/upper/append"
printf 'permissions\n' > "$t/upper/permissions"
printf 'upper-only\n' > "$t/upper/upper-only"
sh "$script_dir/manifest.sh" "$t/lower" > "$t/lower.before"
mount -t nullfs "$t/upper" "$t/raw"
mount -t unionfs -o below "$t/lower" "$t/upper"
aliases()
{
	mount -t nullfs "$t/upper" "$t/cache"
	mount -t nullfs -o nocache "$t/upper" "$t/nocache"
	mount -t nullfs -o nocache "$t/cache" "$t/chain2"
	mount -t nullfs "$t/chain2" "$t/chain3"
}

unmount_aliases()
{
	umount "$t/chain3"
	umount "$t/chain2"
	umount "$t/nocache"
	umount "$t/cache"
}

aliases
for route in upper cache nocache chain3; do
	stage="DAC/$route"
	echo "BEGIN: $stage"
	"$t/security_io" permissions "$t/$route" "$t/raw" "$uid" "$gid"
	"$t/security_io" capsicum "$t/$route" "$uid" "$gid"
	[ ! -e "$t/raw/secret" ] || {
		echo 'FAIL: denied write caused secret copy-up' >&2
		exit 1
	}
	[ "$(stat -f '%u' "$t/raw/owned")" = "$uid" ] || exit 1
	[ "$(stat -f '%Lp' "$t/raw/owned")" = 600 ] || exit 1
done

stage=read-only-remount
unmount_aliases
umount "$t/upper"
sh "$script_dir/manifest.sh" "$t/raw" > "$t/upper.before-ro"
mount -t unionfs -o ro,below "$t/lower" "$t/upper"
aliases
for route in upper cache nocache chain3; do
	stage="read-only/$route"
	echo "BEGIN: $stage"
	# Verify authoritative unionfs RO flags, then assert the same exact
	# mutation errnos through nullfs aliases (whose filesystem name differs).
	if [ "$route" = upper ]; then
		"$t/mount_io" readonly "$t/upper"
	else
		"$t/mount_io" readonly-alias "$t/$route"
	fi

	"$t/security_io" readonly-parent "$t/$route"
done

stage=ordinary-unmount
unmount_aliases
umount "$t/upper"
sh "$script_dir/manifest.sh" "$t/raw" > "$t/upper.after-ro"
cmp "$t/upper.before-ro" "$t/upper.after-ro"
sh "$script_dir/manifest.sh" "$t/lower" > "$t/lower.after"
cmp "$t/lower.before" "$t/lower.after"
umount "$t/raw"
if [ "$kind" = tmpfs ]; then
	umount "$t/upper"
fi
