#!/bin/sh
# Copyright (c) 2026 Eduard Siboshvili
#
# SPDX-License-Identifier: BSD-2-Clause

set -eu
[ "${1-}" = --run ] && [ "$#" -ge 3 ] && [ "$#" -le 4 ] || {
	echo "Usage: sh $0 --run JAIL_NAME JAIL_ROOT [jail-user:default=nobody]" >&2
	exit 2
}
jail_name=$2
jail_user=${4:-nobody}
[ "$(uname -s)" = FreeBSD ] && [ "$(id -u)" = 0 ] || {
	echo 'FreeBSD host root required' >&2
	exit 2
}
script_dir=$(
	CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P
)
jail_root=$(realpath "$3")
[ "$jail_root" != / ] || {
	echo 'A separate jail root is required' >&2
	exit 2
}
case "$jail_root" in
	*[[:space:]]*)
		echo 'Jail root must have no whitespace' >&2
		exit 2
		;;
esac

reported=$(jls -j "$jail_name" -n path)
case "$reported" in
	path=*)
		actual_root=${reported#path=}
		;;
	*)
		echo 'Cannot identify jail root' >&2
		exit 2
		;;
esac

[ "$(realpath "$actual_root")" = "$jail_root" ] || {
	echo 'Jail name/root mismatch' >&2
	exit 2
}
user_uid=$(jexec -U "$jail_user" "$jail_name" /usr/bin/id -u)
user_gid=$(jexec -U "$jail_user" "$jail_name" /usr/bin/id -g)
case "$user_uid" in
	'' | 0 | *[!0-9]*)
		echo 'A non-root jail user is required' >&2
		exit 2
		;;
esac

case "$user_gid" in
	'' | *[!0-9]*)
		exit 2
		;;
esac

stage=setup
t=$(mktemp -d /var/tmp/unionfs-jail-user-host.XXXXXXXX)
jwork=$(mktemp -d "$jail_root/tmp/unionfs-jail-user.XXXXXXXX")
inside=${jwork#"$jail_root"}
merged="$jwork/merged"
aliases="$jwork/aliases"
file_mounts=
finish()
{
	rc=$?
	trap - EXIT HUP INT TERM
	if [ "$rc" -ne 0 ]; then
		echo "FAIL: stage=$stage status=$rc; retained mounts and files: $t $jwork" >&2
		exit "$rc"
	fi

	echo "PASS: non-root jail operations, file aliases, held FD, mmap, unchanged lower and ordinary unmount; kept $t $jwork"
}

trap finish EXIT
trap 'exit 1' HUP INT TERM
echo "Jail user: $jail_user (uid=$user_uid gid=$user_gid)"
echo "Host work directory: $t"
echo "Jail work directory: $inside (host: $jwork)"
mkdir "$t/lower" "$t/upper-view" "$merged" "$aliases" "$jwork/results"
chmod 0755 "$jwork" "$aliases" "$merged"
chown "$user_uid:$user_gid" "$jwork/results"
chmod 0700 "$jwork/results"
cc -std=c11 -Wall -Wextra -Werror -O2 "$script_dir/jail_user_io.c" -o "$jwork/jail_user_io"
cc -std=c11 -Wall -Wextra -Werror -O2 "$script_dir/usage_check.c" -o "$t/usage_check"
chmod 0755 "$jwork/jail_user_io"
cp "$script_dir/user-workload.sh" "$jwork/user-workload.sh"
chmod 0644 "$jwork/user-workload.sh"
mount -t tmpfs -o size=64m tmpfs "$merged"
chown "$user_uid:$user_gid" "$merged"
chmod 0755 "$merged"
"$t/usage_check" whiteout "$merged"
for name in direct truncate mode edit rename-src remove held-cache held-nocache mmap-cache mmap-nocache; do
	printf 'original\n' > "$t/lower/$name"
	chown "$user_uid:$user_gid" "$t/lower/$name"
	chmod 0644 "$t/lower/$name"
done

mkdir "$t/lower/emptydir"
chmod 0755 "$t/lower" "$t/lower/emptydir"
printf 'root-private\n' > "$t/lower/private"
chmod 0600 "$t/lower/private"
sh "$script_dir/manifest.sh" "$t/lower" > "$t/lower-before"
mount -t nullfs "$merged" "$t/upper-view"
mount -t unionfs -o below "$t/lower" "$merged"
mount_file()
{
	source=$1
	target=$2
	mode=$3
	touch "$target"
	if [ "$mode" = nocache ]; then
		mount -t nullfs -o nocache "$source" "$target"
	else
		mount -t nullfs "$source" "$target"
	fi

	file_mounts="$target $file_mounts"
}

stage=file-alias-mounts
echo "BEGIN: $stage"
for mode in cache nocache; do
	for operation in held mmap; do
		for side in read write; do
			mount_file "$merged/$operation-$mode" "$aliases/$operation-$mode-$side" "$mode"
		done

		test ! -e "$t/upper-view/$operation-$mode"
	done
done

mount_file "$merged/private" "$aliases/private" cache
test ! -e "$t/upper-view/private"
echo 'PASS: file alias mounts preserve deferred copy-up'
stage=non-root-jail-workload
echo "BEGIN: $stage"
jexec -U "$jail_user" "$jail_name" /bin/sh "$inside/user-workload.sh" \
	"$inside/merged" "$inside/aliases" "$inside/results" "$inside/jail_user_io"
stage=host-verification
echo "BEGIN: $stage"
printf 'original\nchanged\n' > "$t/appended"
printf 'Original\n' > "$t/mapped"
printf 'replacement\n' > "$t/replacement"
verify_upper()
{
	cmp "$t/appended" "$t/upper-view/direct"
	test ! -s "$t/upper-view/truncate"
	test "$(stat -f %Lp "$t/upper-view/mode")" = 600
	test "$(stat -f %u "$t/upper-view/mode")" = "$user_uid"
	cmp "$t/replacement" "$t/upper-view/edit"
	test ! -e "$t/upper-view/private"
	for mode in cache nocache; do
		cmp "$t/appended" "$t/upper-view/held-$mode"
		cmp "$t/mapped" "$t/upper-view/mmap-$mode"
		test "$(stat -f %u "$t/upper-view/held-$mode")" = "$user_uid"
		test "$(stat -f %u "$t/upper-view/mmap-$mode")" = "$user_uid"
	done

}

verify_upper
sh "$script_dir/manifest.sh" "$t/lower" > "$t/lower-after"
cmp "$t/lower-before" "$t/lower-after"
echo 'PASS: physical upper data/ownership and unchanged lower, including root-private file'
stage=ordinary-unmount
echo "BEGIN: $stage"
for point in $file_mounts; do
	umount "$point"
done

umount "$merged"
verify_upper
sh "$script_dir/manifest.sh" "$t/lower" > "$t/lower-final"
cmp "$t/lower-before" "$t/lower-final"
umount "$t/upper-view"
umount "$merged"
stage=complete
