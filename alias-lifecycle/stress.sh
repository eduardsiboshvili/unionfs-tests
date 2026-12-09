#!/bin/sh
# Copyright (c) 2026 Eduard Siboshvili
#
# SPDX-License-Identifier: BSD-2-Clause

set -eu

if [ "${1-}" != --run ]; then
	echo "Usage: sh $0 --run [rounds:1..1000] [parent-directory]" >&2
	echo 'Run only on a disposable FreeBSD VM with INVARIANTS and WITNESS.' >&2
	exit 2
fi

[ "$(uname -s)" = FreeBSD ] || exit 77
[ "$(id -u)" = 0 ] || exit 77
rounds=${2:-20}
case "$rounds" in
	'' | *[!0-9]*)
		exit 2
		;;
esac

[ "$rounds" -ge 1 ] && [ "$rounds" -le 1000 ] || exit 2
script_dir=$(
	CDPATH= cd -- "$(dirname -- "$0")" && pwd -P
)
work=$(mktemp -d "${3:-/var/tmp}/nullfs-stress.XXXXXXXX")
work=$(
	CDPATH= cd -- "$work" && pwd -P
)
case "$work" in
	*[[:space:]]*)
		echo 'No whitespace in parent path' >&2
		exit 2
		;;
esac

helper="$work/lifecycle_io"

cleanup()
{
	rc=$?
	trap - EXIT HUP INT TERM
	set +e
	failed=0
	if [ -x "$helper" ]; then
		for point in "$work/aliases/a" "$work/aliases/b" \
			"$work/aliases/held" "$work/aliases/map" \
			"$work/upper" "$work/upper-view"; do
			"$helper" mounted "$point"
			mount_status=$?
			if [ "$mount_status" = 0 ]; then
				umount "$point" || failed=1
			elif [ "$mount_status" != 1 ]; then
				failed=1
			fi
		done
	fi

	if [ "$failed" = 0 ] && [ "$rc" = 0 ]; then
		rm -rf "$work"
		echo 'PASS: stress mounts unmounted'
	else
		echo "Retaining test directory for diagnosis: $work" >&2
		rc=1
	fi

	exit "$rc"
}

trap cleanup EXIT
trap 'exit 1' HUP INT TERM

cc -std=c11 -Wall -Wextra -Werror -O2 "$script_dir/lifecycle_io.c" -o "$helper"
mkdir "$work/lower" "$work/upper" "$work/upper-view" "$work/aliases"
for name in a b held map; do
	printf 'covered!\n' > "$work/aliases/$name"
done

mount -t nullfs "$work/upper" "$work/upper-view"
mount -t unionfs -o below "$work/lower" "$work/upper"

seed()
{
	printf 'original\n' > "$work/lower/$1"
	# Larger fresh lower files widen the copy-up/mount race window.
	truncate -s 8388608 "$work/lower/$1"
	baseline=$(sha256 -q "$work/lower/$1")
}

unchanged_lower()
{
	[ "$(sha256 -q "$work/lower/$1")" = "$baseline" ] || {
		echo "Lower file changed: $1" >&2
		exit 1
	}
	[ -f "$work/upper-view/$1" ]
}

seed held
mount -t nullfs "$work/upper/held" "$work/aliases/held"
"$helper" held-fd "$work/aliases/held"
unchanged_lower held
printf 'original\n' > "$work/expected"
head -c 9 "$work/upper-view/held" | cmp "$work/expected" -
printf 'covered!\n' > "$work/expected"
cmp "$work/expected" "$work/aliases/held"
echo 'PASS: forced nullfs unmount with an open writable descriptor'

seed map
mount -t nullfs "$work/upper/map" "$work/aliases/map"
"$helper" held-map "$work/aliases/map"
unchanged_lower map
printf 'Original\n' > "$work/expected"
head -c 9 "$work/upper-view/map" | cmp "$work/expected" -
printf 'covered!\n' > "$work/expected"
cmp "$work/expected" "$work/aliases/map"
echo 'PASS: forced nullfs unmount with shared writable mmap'

i=1
while [ "$i" -le "$rounds" ]; do
	name="race-$i"
	seed "$name"
	"$helper" race "$work/upper/$name" "$work/aliases/a" "$work/aliases/b" 20
	unchanged_lower "$name"
	printf 'original\n' > "$work/expected"
	head -c 9 "$work/upper-view/$name" | cmp "$work/expected" -
	printf 'covered!\n' > "$work/expected"
	cmp "$work/expected" "$work/aliases/a"
	cmp "$work/expected" "$work/aliases/b"
	echo "PASS: alias churn/copy-up/forced-unmount round $i/$rounds"
	i=$((i + 1))
done

echo 'Functional stress checks passed. Inspect console/dmesg for WITNESS diagnostics.'
