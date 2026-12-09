#!/bin/sh
# Copyright (c) 2026 Eduard Siboshvili
#
# SPDX-License-Identifier: BSD-2-Clause

# One fresh mount stack per invocation; progress is printed before every VOP.
set -eu
usage()
{
	echo "Usage: sh $0 --run [depth:2..8] [lower|upper|mixed] [append|direct|upper-preserved|truncate|setattr|parallel|held-read|mmap] [parent]" >&2
	echo 'Use a disposable FreeBSD VM with the patched kernel, INVARIANTS and WITNESS.' >&2
	exit 2
}

[ "${1-}" = --run ] || usage
depth=${2:-3}
topology=${3:-lower}
operation=${4:-direct}
case "$depth" in
	[2-8])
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

case "$operation" in
	append | direct | upper-preserved | truncate | setattr | parallel | held-read | mmap)
		;;
	*)
		usage
		;;
esac

if [ "$operation" = upper-preserved ] && [ "$topology" != lower ]; then
	echo 'upper-preserved requires the lower topology' >&2
	usage
fi

[ "$(uname -s)" = FreeBSD ] || {
	echo 'FreeBSD required' >&2
	exit 77
}
[ "$(id -u)" = 0 ] || {
	echo 'root required' >&2
	exit 77
}
script_dir=$(
	CDPATH= cd -- "$(dirname -- "$0")" && pwd -P
)
parent=$(
	CDPATH= cd -- "${5:-/var/tmp}" && pwd -P
)
case "$parent" in
	*[[:space:]]*)
		echo 'Parent path must have no whitespace' >&2
		exit 2
		;;
esac

work=$(mktemp -d "$parent/stacked-unionfs.XXXXXXXX")
mounts=
cleanup()
{
	rc=$?
	trap - EXIT HUP INT TERM
	set +e
	failed=0
	for point in $mounts; do
		echo "UNMOUNT: $point"
		# Stop at the first failure; never remove a tree with live mounts.
		if ! umount "$point"; then
			failed=1
			break
		fi
	done

	if [ "$failed" = 0 ] && [ "$rc" = 0 ]; then
		rm -rf "$work"
		echo 'PASS: reverse-order unmount'
	else
		echo "Retained for diagnosis: $work" >&2
		rc=1
	fi

	exit "$rc"
}

trap cleanup EXIT
trap 'exit 1' HUP INT TERM
echo "STACK: depth=$depth topology=$topology operation=$operation work=$work"
cc -std=c11 -Wall -Wextra -Werror -O2 "$script_dir/stack_io.c" -o "$work/stack_io"
mkdir "$work/base" "$work/aliases"
printf 'original\n' > "$work/base/file"
chmod 0644 "$work/base/file"
previous="$work/base"
storage=1
i=1
while [ "$i" -le "$depth" ]; do
	mkdir "$work/u$i" "$work/raw$i"
	mount -t nullfs "$work/u$i" "$work/raw$i"
	mounts="$work/raw$i $mounts"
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

	echo "MOUNT: U$i uses $previous as $relation"
	if [ "$relation" = lower ]; then
		mount -t unionfs -o below "$previous" "$work/u$i"
		storage=$i
	else
		mount -t unionfs "$previous" "$work/u$i"
	fi

	mounts="$work/u$i $mounts"
	previous="$work/u$i"
	i=$((i + 1))
done

alias_mount()
{
	alias_source=$1
	alias_name=$2
	alias_cache=$3
	touch "$work/aliases/$alias_name"
	echo "ALIAS: $alias_name ($alias_cache) -> $alias_source"
	if [ "$alias_cache" = nocache ]; then
		mount -t nullfs -o nocache "$alias_source" "$work/aliases/$alias_name"
	else
		mount -t nullfs "$alias_source" "$work/aliases/$alias_name"
	fi

	mounts="$work/aliases/$alias_name $mounts"
	# Read before copy-up to instantiate and exercise every alias.
	cmp "$work/base/file" "$work/aliases/$alias_name"
}

i=1
while [ "$i" -le "$depth" ]; do
	alias_mount "$work/u$i/file" "level$i" cache
	i=$((i + 1))
done

alias_mount "$previous/file" top cache
alias_mount "$previous/file" sibling nocache
alias_mount "$work/aliases/top" chain1 nocache
alias_mount "$work/aliases/chain1" chain2 cache
i=1
while [ "$i" -le "$depth" ]; do
	[ ! -e "$work/raw$i/file" ] || {
		echo "Premature copy-up at U$i" >&2
		exit 1
	}
	i=$((i + 1))
done

echo 'PASS: all aliases exist and copy-up is deferred'
path="$work/aliases/chain2"
printf 'original\nchanged\n' > "$work/expected"
echo "BEGIN: $operation (last printed stage identifies a possible hang)"
case "$operation" in
	append)
		printf 'changed\n' >> "$path"
		;;
	direct)
		storage=1
		printf 'changed\n' >> "$work/u1/file"
		;;
	upper-preserved)
		# The top vnode must stop following U1's lock after its own copy-up.
		echo 'STAGE: create an independent upper copy at the top'
		printf 'top-only\n' >> "$path"
		printf 'original\ntop-only\n' > "$work/expected"
		echo 'STAGE: copy up U1 while the top already has its own upper'
		printf 'lower-only\n' >> "$work/u1/file"
		printf 'original\nlower-only\n' > "$work/expected-lower"
		;;
	truncate)
		: > "$path"
		: > "$work/expected"
		;;
	setattr)
		chmod 0600 "$path"
		printf 'original\n' > "$work/expected"
		;;
	parallel)
		"$work/stack_io" parallel "$path" "$work/aliases/sibling"
		printf 'original\n' > "$work/expected"
		n=0
		while [ "$n" -lt 1024 ]; do
			printf 'changed\n' >> "$work/expected"
			n=$((n + 1))
		done

		;;
	held-read)
		"$work/stack_io" held-read "$path"
		;;
	mmap)
		"$work/stack_io" mmap "$path"
		printf 'Original\n' > "$work/expected"
		;;
esac

echo "END: $operation; checking contents and re-locking aliases"
# A direct U1 transition must propagate through all existing unionfs nodes.
# A top-layer COW must leave hidden lower views alone.
cmp "$work/expected" "$work/raw$storage/file"
if [ "$operation" = upper-preserved ]; then
	cmp "$work/expected-lower" "$work/raw1/file"
fi

i=1
while [ "$i" -le "$depth" ]; do
	if [ "$i" != "$storage" ]; then
		if [ "$operation" != upper-preserved ] || [ "$i" != 1 ]; then
			[ ! -e "$work/raw$i/file" ]
		fi
	fi

	if [ "$i" -ge "$storage" ]; then
		expected="$work/expected"
	else
		if [ "$operation" = upper-preserved ]; then
			expected="$work/expected-lower"
		else
			expected="$work/original"
			printf 'original\n' > "$expected"
		fi
	fi

	echo "CHECK: unionfs U$i and its pre-existing file alias"
	cmp "$expected" "$work/u$i/file"
	cmp "$expected" "$work/aliases/level$i"
	stat -f '%z %Lp' "$work/aliases/level$i" > /dev/null
	i=$((i + 1))
done

for name in top sibling chain1 chain2; do
	echo "CHECK: alias $name"
	cmp "$work/expected" "$work/aliases/$name"
	stat -f '%z %Lp' "$work/aliases/$name" > /dev/null
	if [ "$operation" = setattr ]; then
		[ "$(stat -f %Lp "$work/aliases/$name")" = 600 ]
	fi
done

printf 'original\n' > "$work/original"
cmp "$work/original" "$work/base/file"
[ "$(stat -f %Lp "$work/base/file")" = 644 ]
if [ "$operation" = setattr ]; then
	[ "$(stat -f %Lp "$work/raw$storage/file")" = 600 ]
fi

echo 'PASS: contents, COW destination, base isolation and existing aliases'
echo 'Inspect console/dmesg for WITNESS; this script does not parse kernel diagnostics.'
