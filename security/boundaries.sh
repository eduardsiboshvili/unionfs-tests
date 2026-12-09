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
t=$(mktemp -d "$parent/unionfs-bound.XXXXXXXX")
jail_name="ufs-bound-$$"
jail_active=0
stage=setup
finish()
{
	rc=$?
	trap - EXIT HUP INT TERM
	if [ "$rc" -ne 0 ]; then
		echo "FAIL: stage=$stage status=$rc; retained jail=$jail_name active=$jail_active mounts/files=$t" >&2
		exit "$rc"
	fi

	echo "PASS: 12 chroot/jail route/identity cases, unchanged lower, ordinary unmount; kept $t"
}

trap finish EXIT
trap 'exit 1' HUP INT TERM
echo "Work directory: $t; dedicated minimal jail=$jail_name; upper=$kind"
cc -std=c11 -Wall -Wextra -Werror -O2 "$script_dir/security_io.c" -o "$t/security_io"
mkdir "$t/lower" "$t/upper" "$t/lower/jr" "$t/lower/ordinary"
mkdir "$t/lower/jr/cache" "$t/lower/jr/nocache" "$t/lower/jr/chain2" "$t/lower/jr/chain3"
printf 'inside\n' > "$t/lower/jr/inside"
printf 'controlled published fixture\n' > "$t/lower/outside"
chmod 0755 "$t/lower" "$t/lower/jr" "$t/lower/ordinary"
sh "$script_dir/manifest.sh" "$t/lower" > "$t/lower.before"
if [ "$kind" = tmpfs ]; then
	mount -t tmpfs -o size=64m tmpfs "$t/upper"
fi

mkdir "$t/upper/jr" "$t/upper/ordinary"
chmod 0755 "$t/upper" "$t/upper/jr" "$t/upper/ordinary"
mount -t unionfs -o below "$t/lower" "$t/upper"
mount -t nullfs "$t/upper" "$t/lower/jr/cache"
mount -t nullfs -o nocache "$t/upper" "$t/lower/jr/nocache"
mount -t nullfs -o nocache "$t/lower/jr/cache" "$t/lower/jr/chain2"
mount -t nullfs "$t/lower/jr/chain2" "$t/lower/jr/chain3"
# No base is required: the already running helper attaches in a forked
# child, then uses syscalls without exec or an external directory FD.
jail -c name="$jail_name" path="$t/lower/jr" host.hostname="$jail_name" persist
jail_active=1
jid=$(jls -j "$jail_name" -n jid)
jid=${jid#jid=}
for route in cache nocache chain3; do
	for identity in root nobody; do
		case "$identity" in
			root)
				u=0
				g=0
				;;
			nobody)
				u=$uid
				g=$gid
				;;
		esac

		stage="chroot/$route/$identity"
		echo "BEGIN: $stage"
		"$t/security_io" boundary chroot "$t/lower/jr" "/$route" "$u" "$g"
		stage="jail/$route/$identity"
		echo "BEGIN: $stage"
		"$t/security_io" boundary jail "$jid" "/$route" "$u" "$g"
	done
done

stage=ordinary-unmount
jail -r "$jail_name"
jail_active=0
umount "$t/lower/jr/chain3"
umount "$t/lower/jr/chain2"
umount "$t/lower/jr/nocache"
umount "$t/lower/jr/cache"
umount "$t/upper"
if [ "$kind" = tmpfs ]; then
	umount "$t/upper"
fi

sh "$script_dir/manifest.sh" "$t/lower" > "$t/lower.after"
cmp "$t/lower.before" "$t/lower.after"
