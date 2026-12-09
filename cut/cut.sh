#!/bin/sh
# Copyright (c) 2026 Eduard Siboshvili
#
# SPDX-License-Identifier: BSD-2-Clause

set -eu
usage()
{
	echo "Usage: sh $0 --run [depth:2..8] [uN|nN|a|b|c] [normal|force|cascade] [idle|held|race|mmap|race-map] [lower|upper|mixed] [cache|nocache|mixed] [parent]" >&2
	echo 'Use the latest patched FreeBSD test VM, root, cc, INVARIANTS and WITNESS.' >&2
	exit 2
}

[ "${1-}" = --run ] || usage
[ "$#" -le 8 ] || usage
depth=${2:-3}
point=${3:-n2}
mode=${4:-cascade}
state=${5:-race-map}
topology=${6:-mixed}
bridges=${7:-mixed}
case "$depth" in
	[2-8])
		;;
	*)
		usage
		;;
esac

case "$point" in
	a | b | c)
		;;
	u[1-8] | n[1-8])
		level=${point#?}
		[ "$level" -le "$depth" ] || usage
		;;
	*)
		usage
		;;
esac

case "$mode" in
	normal | force | cascade)
		;;
	*)
		usage
		;;
esac

case "$state" in
	idle | held | race | mmap | race-map)
		;;
	*)
		usage
		;;
esac

case "$topology" in
	lower | upper | mixed)
		;;
	*)
		usage
		;;
esac

case "$bridges" in
	cache | nocache | mixed)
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
script_dir=$(
	CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P
)
parent=$(
	CDPATH='' cd -- "${8:-/var/tmp}" && pwd -P
)
case "$parent" in
	*[[:space:]]*)
		echo 'Parent path must have no whitespace' >&2
		exit 2
		;;
esac

old_recurse=$(sysctl -n vfs.recursive_forced_unmount) || {
	echo 'vfs.recursive_forced_unmount is required by this test' >&2
	exit 77
}
case "$old_recurse" in
	0 | 1)
		;;
	*)
		echo 'Unexpected recursive-unmount setting' >&2
		exit 1
		;;
esac

work=$(mktemp -d "$parent/unionfs-cut.XXXXXXXX")
helper="$work/cut_io"
mounts=

cleanup()
{
	rc=$?
	trap - EXIT HUP INT TERM
	set +e
	failed=0
	# A cascade can already have removed several registered paths.
	for path in $mounts; do
		"$helper" mounted "$path"
		present=$?
		if [ "$present" = 0 ]; then
			echo "CLEANUP UNMOUNT: $path"
			if ! umount "$path"; then
				failed=1
				break
			fi

		elif [ "$present" != 1 ]; then
			failed=1
			break
		fi
	done

	sysctl "vfs.recursive_forced_unmount=$old_recurse" || failed=1
	if [ "$rc" = 0 ] && [ "$failed" = 0 ]; then
		rm -rf "$work"
		echo 'PASS: remaining mounts removed and recursive-unmount setting restored'
	else
		echo "Retained for diagnosis: $work" >&2
		rc=1
	fi

	exit "$rc"
}

trap cleanup EXIT
trap 'exit 1' HUP INT TERM
echo "CUTCASE: depth=$depth point=$point mode=$mode state=$state topology=$topology bridges=$bridges work=$work"
cc -std=c11 -Wall -Wextra -Werror -O2 "$script_dir/cut_io.c" -o "$helper"
recurse=0
if [ "$mode" = cascade ]; then
	recurse=1
fi

sysctl "vfs.recursive_forced_unmount=$recurse"
mkdir "$work/base"
printf 'original\n' > "$work/base/file"
truncate -s 1048576 "$work/base/file"
baseline=$(sha256 -q "$work/base/file")
printf 'covered!\n' > "$work/covered"
: > "$work/nodes"

register()
{
	# label, mount path, dependency label; parents precede their children.
	printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$work/nodes"
	mounts="$2 $mounts"
}

null_mount()
{
	echo "NULLFS: $2 ($3) -> $1"
	if [ "$3" = nocache ]; then
		mount -t nullfs -o nocache "$1" "$2"
	else
		mount -t nullfs "$1" "$2"
	fi

}

previous="$work/base"
previous_label=-
i=1
while [ "$i" -le "$depth" ]; do
	mkdir "$work/u$i" "$work/n$i" "$work/r$i"
	null_mount "$work/u$i" "$work/r$i" cache
	register "r$i" "$work/r$i" -
	relation=lower
	if [ "$i" -gt 1 ]; then
		case "$topology" in
			upper)
				relation=upper
				;;
			mixed)
				if [ $((i % 2)) = 0 ]; then
					relation=upper
				fi
				;;
		esac
	fi

	echo "UNIONFS: u$i uses $previous as $relation"
	if [ "$relation" = lower ]; then
		mount -t unionfs -o below "$previous" "$work/u$i"
	else
		mount -t unionfs "$previous" "$work/u$i"
	fi

	register "u$i" "$work/u$i" "$previous_label"
	bridge_cache=$bridges
	if [ "$bridges" = mixed ]; then
		bridge_cache=cache
		if [ $((i % 2)) = 0 ]; then
			bridge_cache=nocache
		fi
	fi

	null_mount "$work/u$i" "$work/n$i" "$bridge_cache"
	register "n$i" "$work/n$i" "u$i"
	previous="$work/n$i"
	previous_label="n$i"
	i=$((i + 1))
done

for label in a b c; do
	cp "$work/covered" "$work/$label"
done

null_mount "$previous/file" "$work/a" cache
register a "$work/a" "$previous_label"
null_mount "$previous/file" "$work/b" nocache
register b "$work/b" "$previous_label"
null_mount "$work/a" "$work/c" nocache
register c "$work/c" a

while read -r label path _dependency; do
	case "$label" in
		r*)
			continue
			;;
		a | b | c)
			file=$path
			;;
		*)
			file="$path/file"
			;;
	esac

	echo "PRIME: $label"
	"$helper" probe "$file"
done < "$work/nodes"

i=1
while [ "$i" -le "$depth" ]; do
	[ ! -e "$work/r$i/file" ] || {
		echo "Premature copy-up at u$i" >&2
		exit 1
	}
	i=$((i + 1))
done

echo 'PASS: graph primed without premature copy-up'
cut_path=$(awk -v label="$point" '$1 == label {print $2}' "$work/nodes")
[ -n "$cut_path" ]
has_upper=1
case "$point" in
	b | c)
		has_upper=0
		;;
esac

expect_busy=0
if [ "$mode" = normal ]; then
	if [ "$has_upper" = 1 ] || [ "$state" != idle ]; then
		expect_busy=1
	fi

elif [ "$mode" = force ] && [ "$has_upper" = 1 ]; then
	expect_busy=1
fi

middle=$(((depth + 1) / 2))
affect_c=$(awk -v cut="$point" 'BEGIN {gone[cut] = 1}
    {if (gone[$3]) gone[$1] = 1; if ($1 == "c") print gone[$1] + 0}' "$work/nodes")
affect_b=$(awk -v cut="$point" 'BEGIN {gone[cut] = 1}
    {if (gone[$3]) gone[$1] = 1; if ($1 == "b") print gone[$1] + 0}' "$work/nodes")
echo "BEGIN CUT: $point expected_busy=$expect_busy; do not impose a kill timeout on a stuck kernel unmount"
if "$helper" exercise "$cut_path" "$mode" "$state" "$expect_busy" \
	"$work/c" "$work/b" "$work/u1/file" "$work/n$middle/file" "$affect_c" "$affect_b"; then
	removed=$point
else
	helper_status=$?
	if [ "$helper_status" = 10 ] && [ "$expect_busy" = 1 ]; then
		removed=NONE
		echo 'PASS: expected EBUSY; checking that no mount was removed'
	else
		echo "FAIL: cut helper status $helper_status" >&2
		exit 1
	fi
fi

awk -v cut="$removed" '
    BEGIN {gone[cut] = 1}
    {if (gone[$3]) gone[$1] = 1; print $1, $2, gone[$1] + 0}
' "$work/nodes" > "$work/expected-mounts"
echo 'CHECK: exact mount graph after the cut (including possible deferred upper removal)'
"$helper" settle "$work/expected-mounts"
while read -r label path gone; do
	if [ "$gone" = 0 ]; then
		case "$label" in
			r*)
				continue
				;;
			a | b | c)
				file=$path
				;;
			*)
				file="$path/file"
				;;
		esac

		echo "CHECK SURVIVOR: $label"
		"$helper" probe "$file"
	else
		case "$label" in
			a | b | c)
				echo "CHECK COVERED FILE: $label"
				cmp "$work/covered" "$path"
				;;
		esac
	fi
done < "$work/expected-mounts"

[ "$(sha256 -q "$work/base/file")" = "$baseline" ] || {
	echo 'FAIL: original lower file changed' >&2
	exit 1
}
echo 'PASS: requested cut, exact mount graph, held I/O, covered files and base isolation'
