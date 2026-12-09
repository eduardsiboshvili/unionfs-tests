#!/bin/sh
# Copyright (c) 2026 Eduard Siboshvili
#
# SPDX-License-Identifier: BSD-2-Clause

# Each source for U(i+1) is a real directory nullfs mount of Ui.
set -eu

usage()
{
	echo "Usage: sh $0 --run [depth:2..8] [lower|upper|mixed] [direct|bridge|middle|append|truncate|setattr|parallel|held-read|mmap|upper-preserved|cascade] [cache|nocache|mixed] [parent]" >&2
	echo 'Use the patched FreeBSD test VM with INVARIANTS and WITNESS.' >&2
	exit 2
}

[ "${1-}" = --run ] || usage
[ "$#" -le 6 ] || usage
depth=${2:-3}
topology=${3:-lower}
operation=${4:-direct}
bridges=${5:-mixed}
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
	direct | bridge | middle | append | truncate | setattr | parallel | held-read | mmap | upper-preserved | cascade)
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
	CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P
)
parent=$(
	CDPATH='' cd -- "${6:-/var/tmp}" && pwd -P
)
case "$parent" in
	*[[:space:]]*)
		echo 'Parent path must have no whitespace' >&2
		exit 2
		;;
esac

work=$(mktemp -d "$parent/interleaved-unionfs.XXXXXXXX")
mounts=

cleanup()
{
	rc=$?
	trap - EXIT HUP INT TERM
	set +e
	failed=0
	for point in $mounts; do
		echo "UNMOUNT: $point"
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
echo "STACK: union-depth=$depth topology=$topology operation=$operation bridges=$bridges work=$work"
cc -std=c11 -Wall -Wextra -Werror -O2 "$script_dir/stack_io.c" -o "$work/stack_io"
mkdir "$work/base" "$work/aliases"
printf 'original\n' > "$work/base/file"
printf 'original\n' > "$work/original"
chmod 0644 "$work/base/file"

null_mount()
{
	null_source=$1
	null_target=$2
	null_cache=$3
	echo "NULLFS: $null_target ($null_cache) -> $null_source"
	if [ "$null_cache" = nocache ]; then
		mount -t nullfs -o nocache "$null_source" "$null_target"
	else
		mount -t nullfs "$null_source" "$null_target"
	fi

	mounts="$null_target $mounts"
}

previous="$work/base"
storage=1
i=1
while [ "$i" -le "$depth" ]; do
	mkdir "$work/u$i" "$work/raw$i" "$work/n$i"
	# This raw alias is outside the tested stack and exposes physical storage.
	null_mount "$work/u$i" "$work/raw$i" cache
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

	echo "UNIONFS: U$i uses $previous as $relation"
	if [ "$relation" = lower ]; then
		mount -t unionfs -o below "$previous" "$work/u$i"
		storage=$i
	else
		mount -t unionfs "$previous" "$work/u$i"
	fi

	mounts="$work/u$i $mounts"
	printf '%s\n' "$storage" > "$work/storage$i"
	cp "$work/original" "$work/expected-level$i"
	printf '644\n' > "$work/mode$i"
	bridge_cache=$bridges
	if [ "$bridges" = mixed ]; then
		bridge_cache=cache
		if [ $((i % 2)) = 0 ]; then
			bridge_cache=nocache
		fi
	fi

	# N_i is in the data path: U(i+1) is mounted from N_i, never directly Ui.
	null_mount "$work/u$i" "$work/n$i" "$bridge_cache"
	previous="$work/n$i"
	i=$((i + 1))
done

file_alias()
{
	file_source=$1
	file_name=$2
	file_cache=$3
	touch "$work/aliases/$file_name"
	null_mount "$file_source" "$work/aliases/$file_name" "$file_cache"
	echo "PRIME: $file_name"
	cmp "$work/original" "$work/aliases/$file_name"
}

i=1
while [ "$i" -le "$depth" ]; do
	# Pin both Ui's and Ni's existing file vnodes across copy-up.
	file_alias "$work/u$i/file" "union$i" cache
	file_alias "$work/n$i/file" "bridge$i" cache
	i=$((i + 1))
done

file_alias "$previous/file" top cache
file_alias "$previous/file" sibling nocache
file_alias "$work/aliases/top" chain1 nocache
file_alias "$work/aliases/chain1" chain2 cache
i=1
while [ "$i" -le "$depth" ]; do
	[ ! -e "$work/raw$i/file" ] || {
		echo "Premature copy-up at U$i" >&2
		exit 1
	}
	i=$((i + 1))
done

echo 'PASS: alternating stack instantiated; all copy-up is deferred'

path="$work/aliases/chain2"
printf 'original\nchanged\n' > "$work/expected"
echo "BEGIN: $operation"
case "$operation" in
	direct)
		storage=1
		printf 'changed\n' >> "$work/u1/file"
		;;
	bridge)
		storage=1
		printf 'changed\n' >> "$work/n1/file"
		;;
	middle)
		origin=$(((depth + 1) / 2))
		storage=$(cat "$work/storage$origin")
		echo "STAGE: write through intermediate N$origin"
		printf 'changed\n' >> "$work/n$origin/file"
		;;
	append)
		printf 'changed\n' >> "$path"
		;;
	truncate)
		: > "$path"
		: > "$work/expected"
		;;
	setattr)
		chmod 0600 "$path"
		cp "$work/original" "$work/expected"
		;;
	parallel)
		"$work/stack_io" parallel "$path" "$work/aliases/sibling"
		cp "$work/original" "$work/expected"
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
	upper-preserved)
		echo 'STAGE: create independent top upper'
		printf 'top-only\n' >> "$path"
		printf 'original\ntop-only\n' > "$work/expected"
		echo 'STAGE: copy up U1 while the top has an independent upper'
		printf 'lower-only\n' >> "$work/u1/file"
		printf 'original\nlower-only\n' > "$work/expected-raw1"
		;;
	cascade)
		cp "$work/original" "$work/expected"
		stage=1
		while [ "$stage" -le "$depth" ]; do
			stage_storage=$(cat "$work/storage$stage")
			echo "STAGE: cascade write via N$stage (storage $stage_storage)"
			printf 'step-%s\n' "$stage" >> "$work/n$stage/file"
			printf 'step-%s\n' "$stage" >> "$work/expected"
			cp "$work/expected" "$work/expected-raw$stage_storage"
			# Higher unionfs vnodes exist but have not done their own copy-up yet.
			k=$stage
			while [ "$k" -le "$depth" ]; do
				echo "CHECK: cascade stage $stage through U$k/N$k and existing aliases"
				cmp "$work/expected" "$work/u$k/file"
				cmp "$work/expected" "$work/n$k/file"
				cmp "$work/expected" "$work/aliases/union$k"
				cmp "$work/expected" "$work/aliases/bridge$k"
				k=$((k + 1))
			done

			cmp "$work/expected" "$path"
			cmp "$work/expected" "$work/aliases/sibling"
			stage=$((stage + 1))
		done

		;;
esac

echo "END: $operation; checking all physical and mounted views"

if [ "$operation" != cascade ]; then
	cp "$work/expected" "$work/expected-raw$storage"
fi

i=1
while [ "$i" -le "$depth" ]; do
	case "$operation" in
		cascade)
			level_storage=$(cat "$work/storage$i")
			cp "$work/expected-raw$level_storage" "$work/expected-level$i"
			;;
		upper-preserved)
			if [ "$i" -lt "$depth" ]; then
				cp "$work/expected-raw1" "$work/expected-level$i"
			else
				cp "$work/expected" "$work/expected-level$i"
			fi

			;;
		*)
			if [ "$i" -ge "$storage" ]; then
				cp "$work/expected" "$work/expected-level$i"
				if [ "$operation" = setattr ]; then
					printf '600\n' > "$work/mode$i"
				fi
			fi

			;;
	esac

	echo "CHECK: physical storage $i"
	if [ -f "$work/expected-raw$i" ]; then
		cmp "$work/expected-raw$i" "$work/raw$i/file"
	else
		[ ! -e "$work/raw$i/file" ] || {
			echo "Unexpected copy at U$i" >&2
			exit 1
		}
	fi

	expected_mode=$(cat "$work/mode$i")
	for view in "$work/u$i/file" "$work/n$i/file" \
		"$work/aliases/union$i" "$work/aliases/bridge$i"; do
		echo "CHECK: $view"
		cmp "$work/expected-level$i" "$view"
		[ "$(stat -f %Lp "$view")" = "$expected_mode" ]
	done

	i=$((i + 1))
done

expected_mode=$(cat "$work/mode$depth")
for name in top sibling chain1 chain2; do
	echo "CHECK: final alias $name"
	cmp "$work/expected-level$depth" "$work/aliases/$name"
	[ "$(stat -f %Lp "$work/aliases/$name")" = "$expected_mode" ]
done

cmp "$work/original" "$work/base/file"
[ "$(stat -f %Lp "$work/base/file")" = 644 ]
if [ "$operation" = setattr ]; then
	[ "$(stat -f %Lp "$work/raw$storage/file")" = 600 ]
fi

echo 'PASS: alternating layers, COW destinations, data, permissions and base isolation'
echo 'Inspect console/dmesg for WITNESS; this script does not parse kernel diagnostics.'
