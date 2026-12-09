#!/bin/sh
# Copyright (c) 2026 Eduard Siboshvili
#
# SPDX-License-Identifier: BSD-2-Clause

set -eu

if [ "${1-}" != --run ]; then
	echo "Usage: sh $0 --run [parent-directory]" >&2
	echo "Run on a disposable FreeBSD test VM with the patched kernel." >&2
	echo "An unpatched kernel can panic. Default parent: /var/tmp." >&2
	exit 2
fi

[ "$(uname -s)" = FreeBSD ] || {
	echo "FreeBSD required" >&2
	exit 77
}
[ "$(id -u)" = 0 ] || {
	echo "root required" >&2
	exit 77
}
script_dir=$(
	CDPATH= cd -- "$(dirname -- "$0")" && pwd
)
work=$(mktemp -d "${2:-/var/tmp}/nullfs-cow.XXXXXXXX")
mounts=

cleanup()
{
	rc=$?
	trap - EXIT HUP INT TERM
	set +e
	cleanup_failed=0
	for point in $mounts; do
		if ! umount "$point"; then
			echo "Unmount failed: $point; retaining $work" >&2
			cleanup_failed=1
		fi
	done

	if [ "$cleanup_failed" = 0 ]; then
		rm -rf "$work"
		if [ "$rc" = 0 ]; then
			echo 'PASS: test mounts unmounted'
		fi

	else
		rc=1
	fi

	exit "$rc"
}

trap cleanup EXIT
trap 'exit 1' HUP INT TERM

# Mount paths are internally generated; disallow whitespace for the stack.
case "$work" in
	*[[:space:]]*)
		echo "Parent path must have no whitespace" >&2
		exit 2
		;;
esac

cc -std=c11 -Wall -Wextra -Werror -O2 "$script_dir/cow_io.c" -o "$work/cow_io"
mkdir "$work/lower" "$work/upper" "$work/upper-view" "$work/targets"

# Keep a separate view of upper storage to check that copy-up is deferred.
mount -t nullfs "$work/upper" "$work/upper-view"
mounts="$work/upper-view"
mount -t unionfs -o below "$work/lower" "$work/upper"
mounts="$work/upper $mounts"

new_file()
{
	name=$1
	printf 'original\n' > "$work/lower/$name"
}

alias_file()
{
	src=$1
	dst=$2
	touch "$work/targets/$dst"
	mount -t nullfs "$src" "$work/targets/$dst"
	mounts="$work/targets/$dst $mounts"
}

assert_lower()
{
	printf 'original\n' > "$work/expected"
	cmp "$work/expected" "$work/lower/$1"
}

assert_deferred()
{
	if [ -e "$work/upper-view/$1" ]; then
		echo "Premature copy-up: $1" >&2
		exit 1
	fi

}

assert_changed()
{
	printf 'original\nchanged\n' > "$work/expected"
	cmp "$work/expected" "$1"
}

new_file append
alias_file "$work/upper/append" append
assert_deferred append
printf 'changed\n' >> "$work/targets/append"
assert_changed "$work/targets/append"
assert_changed "$work/upper-view/append"
assert_lower append
echo 'PASS: first append through file mount'

new_file truncate
alias_file "$work/upper/truncate" truncate
assert_deferred truncate
: > "$work/targets/truncate"
[ ! -s "$work/upper-view/truncate" ]
assert_lower truncate
echo 'PASS: O_TRUNC through file mount'

new_file setattr
alias_file "$work/upper/setattr" setattr
assert_deferred setattr
chmod 0600 "$work/targets/setattr"
[ "$(stat -f %Lp "$work/upper-view/setattr")" = 600 ]
assert_lower setattr
echo 'PASS: setattr copy-up'

new_file siblings
alias_file "$work/upper/siblings" siblings-a
alias_file "$work/upper/siblings" siblings-b
assert_deferred siblings
printf 'changed\n' >> "$work/targets/siblings-a"
assert_changed "$work/targets/siblings-b"
# Exercise locking on the second alias after the handover.
: >> "$work/targets/siblings-b"
assert_lower siblings
echo 'PASS: two pre-existing file aliases'

new_file direct
alias_file "$work/upper/direct" direct
assert_deferred direct
printf 'changed\n' >> "$work/upper/direct"
assert_changed "$work/targets/direct"
: >> "$work/targets/direct"
assert_lower direct
echo 'PASS: copy-up through the direct unionfs path'

new_file chain
alias_file "$work/upper/chain" chain-a
alias_file "$work/targets/chain-a" chain-b
alias_file "$work/targets/chain-b" chain-c
assert_deferred chain
printf 'changed\n' >> "$work/targets/chain-c"
assert_changed "$work/targets/chain-a"
assert_changed "$work/targets/chain-b"
assert_changed "$work/targets/chain-c"
assert_lower chain
echo 'PASS: three nullfs layers'

new_file nocache
touch "$work/targets/nocache"
mount -t nullfs -o nocache "$work/upper/nocache" "$work/targets/nocache"
mounts="$work/targets/nocache $mounts"
assert_deferred nocache
printf 'changed\n' >> "$work/targets/nocache"
assert_changed "$work/targets/nocache"
assert_lower nocache
echo 'PASS: nocache file mount'

new_file directory
mkdir "$work/targets/directory"
mount -t nullfs "$work/upper" "$work/targets/directory"
mounts="$work/targets/directory $mounts"
# Instantiate an alias, then let it become inactive before direct copy-up.
cat "$work/targets/directory/directory" > /dev/null
assert_deferred directory
printf 'changed\n' >> "$work/upper/directory"
assert_changed "$work/targets/directory/directory"
assert_lower directory
echo 'PASS: cached inactive alias in a directory mount'

new_file held-read
alias_file "$work/upper/held-read" held-read
assert_deferred held-read
"$work/cow_io" held-read "$work/targets/held-read"
assert_changed "$work/targets/held-read"
assert_lower held-read
echo 'PASS: read descriptor held across copy-up'

new_file parallel
alias_file "$work/upper/parallel" parallel
assert_deferred parallel
"$work/cow_io" parallel "$work/targets/parallel"
printf 'original\n' > "$work/expected"
i=0
while [ "$i" -lt 1024 ]; do
	printf 'changed\n' >> "$work/expected"
	i=$((i + 1))
done

cmp "$work/expected" "$work/targets/parallel"
assert_lower parallel
echo 'PASS: eight concurrent writers, 1024 appends'

new_file mmap
alias_file "$work/upper/mmap" mmap
assert_deferred mmap
"$work/cow_io" mmap "$work/targets/mmap"
printf 'Original\n' > "$work/expected"
cmp "$work/expected" "$work/upper-view/mmap"
assert_lower mmap
echo 'PASS: shared writable mmap after copy-up'

new_file nocache-siblings
for suffix in a b; do
	touch "$work/targets/nocache-siblings-$suffix"
	mount -t nullfs -o nocache "$work/upper/nocache-siblings" \
		"$work/targets/nocache-siblings-$suffix"
	mounts="$work/targets/nocache-siblings-$suffix $mounts"
done

assert_deferred nocache-siblings
printf 'changed\n' >> "$work/targets/nocache-siblings-a"
assert_changed "$work/targets/nocache-siblings-b"
: >> "$work/targets/nocache-siblings-b"
assert_lower nocache-siblings
echo 'PASS: two nocache aliases through VFS upper mount dispatch'

new_file mixed-chain
alias_file "$work/upper/mixed-chain" mixed-chain-a
touch "$work/targets/mixed-chain-b" "$work/targets/mixed-chain-c"
mount -t nullfs -o nocache "$work/targets/mixed-chain-a" \
	"$work/targets/mixed-chain-b"
mounts="$work/targets/mixed-chain-b $mounts"
mount -t nullfs -o nocache "$work/targets/mixed-chain-b" \
	"$work/targets/mixed-chain-c"
mounts="$work/targets/mixed-chain-c $mounts"
assert_deferred mixed-chain
printf 'changed\n' >> "$work/upper/mixed-chain"
assert_changed "$work/targets/mixed-chain-c"
: >> "$work/targets/mixed-chain-c"
assert_lower mixed-chain
echo 'PASS: direct copy-up with a mixed cache/nocache chain'

new_file ordinary-chain
alias_file "$work/lower/ordinary-chain" ordinary-chain-a
alias_file "$work/targets/ordinary-chain-a" ordinary-chain-b
alias_file "$work/targets/ordinary-chain-b" ordinary-chain-c
"$work/cow_io" parallel "$work/targets/ordinary-chain-c"
printf 'original\n' > "$work/expected"
i=0
while [ "$i" -lt 1024 ]; do
	printf 'changed\n' >> "$work/expected"
	i=$((i + 1))
done

cmp "$work/expected" "$work/lower/ordinary-chain"
[ ! -e "$work/upper-view/ordinary-chain" ]
echo 'PASS: three ordinary nullfs layers, eight writers, without unionfs'

new_file ordinary
alias_file "$work/lower/ordinary" ordinary
printf 'changed\n' >> "$work/targets/ordinary"
assert_changed "$work/lower/ordinary"
[ ! -e "$work/upper-view/ordinary" ]
echo 'PASS: ordinary nullfs still writes its original source'

echo 'All 15 functional checks passed; unmounting test mounts.'
echo 'Also check the console/dmesg: these checks do not inspect WITNESS output.'
