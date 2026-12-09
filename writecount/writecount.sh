#!/bin/sh
# Copyright (c) 2026 Eduard Siboshvili
#
# SPDX-License-Identifier: BSD-2-Clause

# Ordinary nullfs chains and unionfs: preserve native ETXTBSY checks.
set -eu
if [ "${1-}" != --run ]; then
	echo "Usage: sh $0 --run [native|tmpfs] [temporary-directory-parent]" >&2
	exit 2
fi

[ "$(uname -s)" = FreeBSD ] && [ "$(id -u)" = 0 ] || {
	echo 'Run as root on FreeBSD.' >&2
	exit 2
}
kind=${2:-native}
case "$kind" in
	native | tmpfs)
		;;
	*)
		echo 'Expected native or tmpfs' >&2
		exit 2
		;;
esac

script_dir=$(
	CDPATH= cd -- "$(dirname -- "$0")" && pwd
)
t=$(mktemp -d "${3:-/var/tmp}/writecount-strict.XXXXXXXX")
case "$t" in
	*[[:space:]]*)
		echo 'Parent path must not contain whitespace.' >&2
		exit 2
		;;
esac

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
		if ! umount "$point"; then
			echo "FAIL: unmount $point; retained remaining mounts: $t" >&2
			exit 1
		fi
	done

	echo "PASS: ordinary unmount; kept files: $t"
}

trap finish EXIT
trap 'exit 1' HUP INT TERM
cc -std=c11 -Wall -Wextra -Werror -O2 "$script_dir/writecount_io.c" -o "$t/writecount_io"
mkdir "$t/lower" "$t/upper" "$t/view" "$t/targets"
if [ "$kind" = tmpfs ]; then
	mount -t tmpfs -o size=64m tmpfs "$t/upper"
	mounts="$t/upper"
fi

cp /bin/sleep "$t/upper/program"
cp /bin/sleep "$t/lower/cowprogram"
cp /bin/sleep "$t/ordinary"
mmap_expectation=mmap-blocks-exec
if [ "$kind" = tmpfs ]; then
	# Probe the physical tmpfs file before any nullfs or unionfs mount.
	mmap_expectation=$("$t/writecount_io" probe-mmap "$t/upper/program")
	case "$mmap_expectation" in
		mmap-blocks-exec | mmap-allows-exec)
			;;
		*)
			echo "FAIL: invalid physical tmpfs baseline: $mmap_expectation" >&2
			exit 1
			;;
	esac

	echo "Physical tmpfs mmap/exec baseline: $mmap_expectation"
fi

mount -t nullfs "$t/upper" "$t/view"
mounts="$t/view $mounts"
mount -t unionfs -o below "$t/lower" "$t/upper"
mounts="$t/upper $mounts"
alias_file()
{
	touch "$t/targets/$2"
	mount -t nullfs "$1" "$t/targets/$2"
	mounts="$t/targets/$2 $mounts"
}

alias_file "$t/ordinary" ordinary1
alias_file "$t/targets/ordinary1" ordinary2
alias_file "$t/targets/ordinary2" ordinary3
"$t/writecount_io" "$t/targets/ordinary3" "$t/ordinary"
echo 'PASS: three ordinary nullfs layers without unionfs'
alias_file "$t/upper/program" program1
alias_file "$t/targets/program1" program2
alias_file "$t/targets/program2" program3
"$t/writecount_io" "$t/targets/program3" "$t/view/program" "$mmap_expectation"
echo 'PASS: three nullfs layers over an existing unionfs upper file'
alias_file "$t/upper/cowprogram" cowprogram
test ! -e "$t/view/cowprogram"
cmp /bin/sleep "$t/targets/cowprogram"
test ! -e "$t/view/cowprogram"
"$t/writecount_io" copyup "$t/targets/cowprogram"
"$t/writecount_io" "$t/targets/cowprogram" "$t/view/cowprogram" "$mmap_expectation"
cmp /bin/sleep "$t/view/program"
cmp /bin/sleep "$t/view/cowprogram"
cmp /bin/sleep "$t/lower/cowprogram"
cmp /bin/sleep "$t/ordinary"
echo 'PASS: deferred copy-up, exec exclusion and unchanged executable bytes'
