#!/bin/sh
# Copyright (c) 2026 Eduard Siboshvili
#
# SPDX-License-Identifier: BSD-2-Clause

# Deliberately stack repeated mounts on the same paths, with a shared lower.
set -eu
usage()
{
	echo "Usage: sh $0 --run [layers:2..8] [rounds:1..1000] [cache|nocache] [parent]" >&2
	echo 'Use a disposable FreeBSD VM with the patched kernel and WITNESS.' >&2
	exit 2
}

[ "${1-}" = --run ] || usage
[ "$#" -le 5 ] || usage
layers=${2:-3}
rounds=${3:-10}
cache=${4:-cache}
case "$layers" in
	[2-8])
		;;
	*)
		usage
		;;
esac

case "$rounds" in
	'' | *[!0-9]* | 0*)
		usage
		;;
esac

[ "$rounds" -le 1000 ] || usage
case "$cache" in
	cache | nocache)
		;;
	*)
		usage
		;;
esac

[ "$(uname -s)" = FreeBSD ] || {
	echo 'FreeBSD required' >&2
	exit 77
}
[ "$(id -u)" = 0 ] || {
	echo 'root required' >&2
	exit 77
}
parent=$(
	CDPATH='' cd -- "${5:-/var/tmp}" && pwd -P
)
case "$parent" in
	*[[:space:]]*)
		echo 'Parent path must have no whitespace' >&2
		exit 2
		;;
esac

work=$(mktemp -d "$parent/unionfs-overlap.XXXXXXXX")
mounts=
cleanup()
{
	rc=$?
	trap - EXIT HUP INT TERM
	set +e
	failed=0
	for point in $mounts; do
		echo "CLEANUP UNMOUNT: $point"
		if ! umount "$point"; then
			failed=1
			break
		fi
	done

	if [ "$rc" = 0 ] && [ "$failed" = 0 ]; then
		rm -rf "$work"
	else
		echo "Retained for diagnosis: $work" >&2
		rc=1
	fi

	exit "$rc"
}

trap cleanup EXIT
trap 'exit 1' HUP INT TERM

pop_mount()
{
	# All paths are generated beneath a parent without whitespace.
	# shellcheck disable=SC2086
	set -- $mounts
	[ "$#" -gt 0 ]
	point=$1
	shift
	echo "UNMOUNT: $point"
	umount "$point"
	mounts="$*"
}

echo "OVERLAP: layers=$layers rounds=$rounds nullfs=$cache work=$work"
round=1
while [ "$round" -le "$rounds" ]; do
	[ -z "$mounts" ]
	r="$work/round$round"
	mkdir -p "$r/base" "$r/upper" "$r/target" "$r/raw"
	printf 'original\n' > "$r/base/file"
	printf 'original\n' > "$r/original"
	printf 'original\n' > "$r/expected"
	printf 'covered!\n' > "$r/covered"
	echo "ROUND: $round/$rounds; raw storage alias"
	mount -t nullfs "$r/upper" "$r/raw"
	mounts="$r/raw"
	layer=1
	while [ "$layer" -le "$layers" ]; do
		echo "STAGE: round $round layer $layer mount unionfs over the same upper path"
		mount -t unionfs -o below "$r/base" "$r/upper"
		mounts="$r/upper $mounts"
		target="$r/target/file$layer"
		printf 'covered!\n' > "$target"
		echo "STAGE: round $round layer $layer mount nullfs at $target"
		if [ "$cache" = nocache ]; then
			mount -t nullfs -o nocache "$r/upper/file" "$target"
		else
			mount -t nullfs "$r/upper/file" "$target"
		fi

		mounts="$target $mounts"
		echo "CHECK: round $round layer $layer read before write"
		cmp "$r/expected" "$target"
		echo "STAGE: round $round layer $layer write through visible unionfs"
		printf 'step-%s\n' "$layer" >> "$r/upper/file"
		printf 'step-%s\n' "$layer" >> "$r/expected"
		cmp "$r/expected" "$target"
		cmp "$r/expected" "$r/raw/file"
		cmp "$r/original" "$r/base/file"
		layer=$((layer + 1))
	done

	layer=$layers
	while [ "$layer" -ge 1 ]; do
		echo "STAGE: round $round remove file alias and unionfs layer $layer"
		pop_mount
		pop_mount
		cmp "$r/expected" "$r/upper/file"
		cmp "$r/covered" "$r/target/file$layer"
		if [ "$layer" -gt 1 ]; then
			cmp "$r/expected" "$r/target/file$((layer - 1))"
		fi

		cmp "$r/expected" "$r/raw/file"
		cmp "$r/original" "$r/base/file"
		layer=$((layer - 1))
	done

	pop_mount
	[ -z "$mounts" ]

	# A separate case: distinct upper/lower paths name the same inode/lock.
	h="$r/shared-lock"
	mkdir -p "$h/lower" "$h/upper" "$h/target"
	printf 'original\n' > "$h/lower/file"
	ln "$h/lower/file" "$h/upper/file"
	printf 'covered!\n' > "$h/target/file"
	echo "STAGE: round $round upper/lower hardlinks with one physical lock"
	mount -t unionfs -o below "$h/lower" "$h/upper"
	mounts="$h/upper"
	mount -t nullfs "$h/upper/file" "$h/target/file"
	mounts="$h/target/file $mounts"
	cmp "$r/original" "$h/target/file"
	pop_mount
	pop_mount
	[ -z "$mounts" ]
	cmp "$r/covered" "$h/target/file"
	cmp "$r/original" "$h/lower/file"
	cmp "$r/original" "$h/upper/file"
	echo "PASS: overlap round $round/$rounds, data and complete reverse unmount"
	round=$((round + 1))
done

echo "PASS: $rounds overlap rounds; inspect console/dmesg for WITNESS"
