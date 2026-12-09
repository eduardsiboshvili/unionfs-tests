#!/bin/sh
# Copyright (c) 2026 Eduard Siboshvili
#
# SPDX-License-Identifier: BSD-2-Clause

set -eu
[ "$#" = 4 ] || exit 2
merged=$1
aliases=$2
results=$3
helper=$4
[ "$(id -u)" != 0 ] || {
	echo 'FAIL: workload unexpectedly runs as root' >&2
	exit 1
}
echo "Jail identity: $(id)"
fail()
{
	echo "FAIL: $*" >&2
	exit 1
}

printf 'original\n' > "$results/original"
printf 'original\nchanged\n' > "$results/appended"
printf 'Original\n' > "$results/mapped"
cmp "$results/original" "$merged/direct"
printf 'changed\n' >> "$merged/direct"
cmp "$results/appended" "$merged/direct"
: > "$merged/truncate"
[ ! -s "$merged/truncate" ] || fail truncate
chmod 0600 "$merged/mode"
[ "$(stat -f %Lp "$merged/mode")" = 600 ] || fail chmod
[ "$(stat -f %u "$merged/mode")" = "$(id -u)" ] || fail 'copy-up owner'
mkdir -p "$merged/userdir/sub"
printf 'created\n' > "$merged/userdir/sub/file"
ln "$merged/userdir/sub/file" "$merged/userdir/sub/hard"
ln -s sub/file "$merged/userdir/link"
mv "$merged/userdir/sub" "$merged/userdir/moved"
rm "$merged/userdir/link"
ln -s moved/file "$merged/userdir/link"
printf 'created\n' > "$results/created"
cmp "$results/created" "$merged/userdir/link"
[ "$(stat -f %i "$merged/userdir/moved/file")" = "$(stat -f %i "$merged/userdir/moved/hard")" ] || fail hardlink
printf 'replacement\n' > "$merged/.edit.tmp"
mv "$merged/.edit.tmp" "$merged/edit"
printf 'replacement\n' > "$results/replacement"
cmp "$results/replacement" "$merged/edit"
mv "$merged/rename-src" "$merged/renamed"
[ ! -e "$merged/rename-src" ] || fail 'old rename name'
cmp "$results/original" "$merged/renamed"
rm "$merged/remove"
[ ! -e "$merged/remove" ] || fail whiteout
rmdir "$merged/emptydir"
[ ! -e "$merged/emptydir" ] || fail rmdir
printf 'owned\n' > "$merged/owned"
echo 'PASS: non-root create/write/truncate/chmod/rename/unlink/directories/hardlinks/symlinks'
"$helper" permissions "$aliases/private" "$merged/private" "$merged/owned"
for mode in cache nocache; do
	echo "BEGIN: $mode file aliases, held FD"
	"$helper" held "$aliases/held-$mode-read" "$aliases/held-$mode-write"
	echo "BEGIN: $mode file aliases, mmap after FD close"
	"$helper" mmap "$aliases/mmap-$mode-read" "$aliases/mmap-$mode-write"
done
