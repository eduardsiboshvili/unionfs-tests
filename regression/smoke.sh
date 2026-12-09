#!/bin/sh
# Copyright (c) 2026 Eduard Siboshvili
#
# SPDX-License-Identifier: BSD-2-Clause

# Native upper: data copy-up. Tmpfs upper: rename requiring whiteouts.
set -eu

if [ "${1-}" != --run ]; then
	echo "Usage: sh smoke.sh --run [temporary-directory-parent]" >&2
	exit 2
fi

if [ "$(uname -s)" != FreeBSD ] || [ "$(id -u)" -ne 0 ]; then
	echo "Run as root on FreeBSD." >&2
	exit 2
fi

work=$(mktemp -d "${2:-/var/tmp}/unionfs-clean-start.XXXXXX")
union_path=
tmpfs_path=
passed=0
step=setup

check()
{
	step=$1
	shift
	if "$@"; then
		return 0
	fi

	echo "FAIL: $step" >&2
	printf 'Command:' >&2
	printf ' %s' "$@" >&2
	printf '\n' >&2
	return 1
}

cleanup()
{
	status=$?
	trap - EXIT HUP INT TERM
	# Stop at the first failed unmount; do not detach a backing mount.
	if [ -n "$union_path" ]; then
		if ! umount "$union_path"; then
			echo "Unionfs unmount failed; kept $work" >&2
			exit 1
		fi
	fi

	if [ -n "$tmpfs_path" ]; then
		if ! umount "$tmpfs_path"; then
			echo "Tmpfs unmount failed; kept $work" >&2
			exit 1
		fi
	fi

	if [ "$status" -eq 0 ] && [ "$passed" -eq 1 ]; then
		rm -rf "$work"
	else
		echo "Stopped during: $step" >&2
		echo "Kept test files: $work" >&2
	fi

	exit "$status"
}

trap cleanup EXIT
trap 'exit 1' HUP INT TERM

mkdir "$work/lower" "$work/upper" "$work/whiteout-upper"
printf 'seed\n' > "$work/lower/append"
printf 'seed\n' > "$work/lower/truncate"
printf 'seed\n' > "$work/lower/rename-src"
printf 'seed\n' > "$work/lower/remove-src"
printf 'target\n' > "$work/lower/target"
ln -s target "$work/lower/link-src"
printf 'lower\n' > "$work/lower/existing"
printf 'upper\n' > "$work/upper/existing"

step='prepare multi-block and empty files'
awk 'BEGIN { for (i=0; i<13000; i++) printf "%08d:0123456789abcdef\n", i }' > "$work/lower/large"
cp "$work/lower/large" "$work/large-original"
cp "$work/large-original" "$work/large-appended"
printf 'extra-large\n' >> "$work/large-appended"
: > "$work/lower/empty"
printf 'new\n' > "$work/empty-expected"

step='mount native upper union'
mount -t unionfs -o below "$work/lower" "$work/upper"
union_path=$work/upper

step='native upper: append'
printf 'seed\n' > "$work/expected"
check "native upper: initial contents" cmp "$work/expected" "$work/upper/append"
printf 'extra\n' >> "$work/upper/append"
check "native upper: lower unchanged after append" cmp "$work/expected" "$work/lower/append"
printf 'extra\n' >> "$work/expected"
check "native upper: appended contents" cmp "$work/expected" "$work/upper/append"
echo 'native upper: append copy-up: PASS'

step='native upper: truncate'
: > "$work/upper/truncate"
check "native upper: truncated contents" test ! -s "$work/upper/truncate"
printf 'seed\n' > "$work/expected"
check "native upper: lower unchanged after truncate" cmp "$work/expected" "$work/lower/truncate"
echo 'native upper: truncate copy-up: PASS'

step='native upper: multi-block append'
printf 'extra-large\n' >> "$work/upper/large"
check "native upper: large lower unchanged" cmp "$work/large-original" "$work/lower/large"
check "native upper: multi-block contents" cmp "$work/large-appended" "$work/upper/large"
echo 'native upper: multi-block copy-up: PASS'

step='native upper: empty file append'
printf 'new\n' >> "$work/upper/empty"
check "native upper: empty lower unchanged" test ! -s "$work/lower/empty"
check "native upper: empty copy contents" cmp "$work/empty-expected" "$work/upper/empty"
echo 'native upper: empty-file copy-up: PASS'

printf 'upper\n' > "$work/expected"
check "native upper: existing upper contents" cmp "$work/expected" "$work/upper/existing"
printf 'lower\n' > "$work/expected"
check "native upper: existing lower contents" cmp "$work/expected" "$work/lower/existing"
echo 'native upper: existing upper file: PASS'

step='unmount native upper union'
umount "$work/upper"
union_path=
printf 'seed\nextra\n' > "$work/expected"
check "native upper: copy after unmount" cmp "$work/expected" "$work/upper/append"
check "native upper: truncate after unmount" test ! -s "$work/upper/truncate"
check "native upper: large copy after unmount" cmp "$work/large-appended" "$work/upper/large"
check "native upper: empty copy after unmount" cmp "$work/empty-expected" "$work/upper/empty"
echo 'native upper: copied files after unmount: PASS'

# A lower-backed rename needs DOWHITEOUT support in the upper FS.
# Native ZFS upper does not provide this in the source base under test.
# Exercise rename on tmpfs instead; retain the original lower filesystem.
step='mount tmpfs upper for whiteout tests'
mount -t tmpfs -o size=64m tmpfs "$work/whiteout-upper"
tmpfs_path=$work/whiteout-upper
step='mount union over tmpfs upper'
mount -t unionfs -o below "$work/lower" "$work/whiteout-upper"
union_path=$work/whiteout-upper

printf 'seed\n' > "$work/expected"
check "tmpfs upper: regular rename" mv "$work/whiteout-upper/rename-src" "$work/whiteout-upper/rename-dst"
check "tmpfs upper: old regular name hidden" test ! -e "$work/whiteout-upper/rename-src"
check "tmpfs upper: renamed contents" cmp "$work/expected" "$work/whiteout-upper/rename-dst"
check "tmpfs upper: lower rename source unchanged" cmp "$work/expected" "$work/lower/rename-src"
echo 'tmpfs upper: regular-file rename copy-up: PASS'

check "tmpfs upper: multi-block rename" mv "$work/whiteout-upper/large" "$work/whiteout-upper/large-renamed"
check "tmpfs upper: old large name hidden" test ! -e "$work/whiteout-upper/large"
check "tmpfs upper: multi-block renamed contents" cmp "$work/large-original" "$work/whiteout-upper/large-renamed"
check "tmpfs upper: large lower unchanged" cmp "$work/large-original" "$work/lower/large"
echo 'tmpfs upper: multi-block rename copy-up: PASS'

step='tmpfs upper: lower symlink readlink'
check "tmpfs upper: lower-backed symlink target" test "$(readlink "$work/whiteout-upper/link-src")" = target
echo 'tmpfs upper: lower-backed symlink readlink: PASS'

check "tmpfs upper: symlink rename" mv "$work/whiteout-upper/link-src" "$work/whiteout-upper/link-dst"
check "tmpfs upper: old symlink hidden" test ! -L "$work/whiteout-upper/link-src"
check "tmpfs upper: renamed symlink target" test "$(readlink "$work/whiteout-upper/link-dst")" = target
check "tmpfs upper: lower symlink unchanged" test "$(readlink "$work/lower/link-src")" = target
echo 'tmpfs upper: symlink rename copy-up: PASS'

check "tmpfs upper: remove lower-only file" rm "$work/whiteout-upper/remove-src"
check "tmpfs upper: removed name hidden" test ! -e "$work/whiteout-upper/remove-src"
printf 'seed\n' > "$work/expected"
check "tmpfs upper: removed lower remains" cmp "$work/expected" "$work/lower/remove-src"
echo 'tmpfs upper: lower-only unlink whiteout: PASS'

step='unmount tmpfs upper union'
umount "$work/whiteout-upper"
union_path=
check "tmpfs upper: renamed file after unmount" cmp "$work/expected" "$work/whiteout-upper/rename-dst"
check "tmpfs upper: large renamed file after unmount" cmp "$work/large-original" "$work/whiteout-upper/large-renamed"
check "tmpfs upper: renamed symlink after unmount" test "$(readlink "$work/whiteout-upper/link-dst")" = target
echo 'tmpfs upper: renamed files after unionfs unmount: PASS'

step='unmount tmpfs'
umount "$work/whiteout-upper"
tmpfs_path=
passed=1
