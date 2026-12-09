#!/bin/sh
# Copyright (c) 2026 Eduard Siboshvili
#
# SPDX-License-Identifier: BSD-2-Clause

set -eu
[ "${1-}" = --run ] || {
	echo "Usage: sh $0 --run [native|tmpfs]" >&2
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
t=$(mktemp -d /var/tmp/unionfs-inherited.XXXXXXXX)
mounts=
finish()
{
	rc=$?
	trap - EXIT HUP INT TERM
	if [ "$rc" -ne 0 ]; then
		echo "FAIL: retained mounts and files: $t" >&2
		exit "$rc"
	fi

	for point in $mounts; do
		umount "$point" || {
			echo "FAIL: retained mounts and files: $t" >&2
			exit 1
		}
	done

	echo "PASS: ordinary unmount; kept files: $t"
}

trap finish EXIT
trap 'exit 1' HUP INT TERM
cc -std=c11 -Wall -Wextra -Werror -O2 "$script_dir/inherited_io.c" -o "$t/inherited_io"
mkdir "$t/upper" "$t/lower" "$t/view" "$t/aliases"
if [ "$kind" = tmpfs ]; then
	mount -t tmpfs -o size=64m tmpfs "$t/upper"
	mounts="$t/upper"
fi

printf 'original\n' > "$t/upper/existing"
printf 'original\n' > "$t/lower/cow-direct"
printf 'original\n' > "$t/lower/cow-alias"
"$t/inherited_io" "$t/upper/existing" "$t/upper/existing" existing
mount -t nullfs "$t/upper" "$t/view"
mounts="$t/view $mounts"
mount -t unionfs -o below "$t/lower" "$t/upper"
mounts="$t/upper $mounts"
mount -t nullfs "$t/upper" "$t/aliases"
mounts="$t/aliases $mounts"
"$t/inherited_io" "$t/upper/existing" "$t/view/existing" existing
"$t/inherited_io" "$t/aliases/existing" "$t/view/existing" existing
for route in direct alias; do
	if [ "$route" = direct ]; then
		path="$t/upper/cow-direct"
	else
		path="$t/aliases/cow-alias"
	fi

	test ! -e "$t/view/cow-$route"
	"$t/inherited_io" "$path" "$t/view/cow-$route" copyup
	printf 'original\n' > "$t/expected-lower"
	cmp "$t/expected-lower" "$t/lower/cow-$route"
	printf 'original\nchanged\n' > "$t/expected-upper"
	cmp "$t/expected-upper" "$t/view/cow-$route"
done
