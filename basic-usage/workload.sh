#!/bin/sh
# Copyright (c) 2026 Eduard Siboshvili
#
# SPDX-License-Identifier: BSD-2-Clause

# Run through a unionfs mount, on the host or inside a prepared jail.
set -eu
[ "$#" = 4 ] || {
	echo "Usage: sh $0 exercise|verify|readonly MOUNT RESULTS CHECKER" >&2
	exit 2
}
action=$1
merged=$2
results=$3
checker=$4
case "$action" in
	exercise | verify | readonly)
		;;
	*)
		exit 2
		;;
esac

fail()
{
	echo "FAIL: $*" >&2
	exit 1
}

expect()
{
	printf '%s\n' "$2" > "$results/expected"
	cmp "$merged/$1" "$results/expected" || fail "contents: $1"
}

verify()
{
	expect collision upper
	expect upper-only upper-only
	expect nested/sub/read nested-original
	expect append 'original
changed'
	[ ! -s "$merged/truncate" ] || fail 'truncate is not empty'
	expect edit replacement
	expect renamed rename-original
	[ ! -e "$merged/rename-src" ] || fail 'old rename name visible'
	[ ! -e "$merged/remove" ] || fail 'whiteouted file visible'
	[ ! -e "$merged/emptydir" ] || fail 'removed lower directory visible'
	[ -d "$merged/upper-empty" ] || fail 'missing upper empty directory'
	expect newdir/moved/file created
	expect newdir/moved/hard created
	[ "$(stat -f %i "$merged/newdir/moved/file")" = "$(stat -f %i "$merged/newdir/moved/hard")" ] || fail 'hardlink inode mismatch'
	[ "$(stat -f %l "$merged/newdir/moved/file")" -ge 2 ] || fail 'hardlink link count'
	[ "$(readlink "$merged/link-new")" = newdir/moved/file ] || fail 'new symlink target'
	expect link-new created
	[ "$(readlink "$merged/link-lower")" = nested/sub/read ] || fail 'lower symlink target'
	expect link-lower nested-original
	[ "$(stat -f %Lp "$merged/permissions")" = 600 ] || fail 'chmod copy-up'
	[ "$(stat -f %u:%g "$merged/permissions")" = 1:1 ] || fail 'chown copy-up'
	[ "$(stat -f %m "$merged/permissions")" = "$(stat -f %m "$results/time-reference")" ] || fail 'timestamp copy-up'
	[ "$("$merged/program")" = unionfs-exec ] || fail 'execute lower-backed program'
}

if [ "$action" = exercise ]; then
	expect append original
	expect truncate truncate-original
	expect collision upper
	expect upper-only upper-only
	expect nested/sub/read nested-original
	echo 'PASS: lower reads, upper precedence and merged directories'

	printf 'changed\n' >> "$merged/append"
	: > "$merged/truncate"
	chmod 0600 "$merged/permissions"
	chown 1:1 "$merged/permissions"
	touch -t 202401020304.05 "$results/time-reference"
	touch -t 202401020304.05 "$merged/permissions"
	expect append 'original
changed'
	[ ! -s "$merged/truncate" ] || fail 'truncate failed'
	echo 'PASS: append, truncate, mode, owner and timestamp copy-up'

	printf 'replacement\n' > "$merged/.edit.tmp"
	mv "$merged/.edit.tmp" "$merged/edit"
	mv "$merged/rename-src" "$merged/renamed"
	rm "$merged/remove"
	rmdir "$merged/emptydir"
	mkdir -p "$merged/newdir/sub" "$merged/upper-empty"
	printf 'created\n' > "$merged/newdir/sub/file"
	ln "$merged/newdir/sub/file" "$merged/newdir/sub/hard"
	mv "$merged/newdir/sub" "$merged/newdir/moved"
	ln -s newdir/moved/file "$merged/link-new"
	verify
	echo 'PASS: file replacement, rename, unlink, rmdir, mkdir and links'

	(
		cd "$merged" && find -s . -print
	) > "$results/namespace"
	du -sk "$merged" > "$results/du.log"
	tar -cf "$results/tree.tar" -C "$merged" .
	mkdir "$results/extracted"
	tar -xpf "$results/tree.tar" -C "$results/extracted"
	diff -r "$merged" "$results/extracted" > "$results/archive.diff" || fail 'archive roundtrip'
	echo 'PASS: find, du, archive roundtrip and execution'
else
	verify
	(
		cd "$merged" && find -s . -print
	) > "$results/namespace-after"
	cmp "$results/namespace" "$results/namespace-after" || fail 'namespace changed after remount'
	echo 'PASS: data, metadata, links and whiteouts after remount'
fi

if [ "$action" = readonly ]; then
	"$checker" readonly "$merged"
	verify
fi
