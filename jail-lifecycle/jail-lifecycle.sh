#!/bin/sh
# Copyright (c) 2026 Eduard Siboshvili
#
# SPDX-License-Identifier: BSD-2-Clause

set -eu
[ "${1-}" = --run ] && [ "$#" -ge 2 ] && [ "$#" -le 3 ] || {
	echo "Usage: sh $0 --run JAIL_ROOT [jail-user:default=nobody]" >&2
	exit 2
}
[ "$(uname -s)" = FreeBSD ] && [ "$(id -u)" = 0 ] || {
	echo 'FreeBSD host root required' >&2
	exit 2
}
root=$(realpath "$2")
user=${3:-nobody}
[ "$root" != / ] || {
	echo 'A separate jail root is required' >&2
	exit 2
}
case "$root" in
	*[[:space:]]*)
		echo 'Jail root must have no whitespace' >&2
		exit 2
		;;
esac

[ -x "$root/bin/sh" ] && [ -x "$root/usr/bin/id" ] && [ -d "$root/tmp" ] || {
	echo 'Expected an extracted FreeBSD base with bin/sh, usr/bin/id and tmp' >&2
	exit 2
}
script_dir=$(
	CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P
)
t=$(mktemp -d /var/tmp/unionfs-jail-life.XXXXXXXX)
jwork=$(mktemp -d "$root/tmp/unionfs-jail-life.XXXXXXXX")
inside=${jwork#"$root"}
tag=${t##*.}
jname=-
stage=setup
case_label=-
finish()
{
	rc=$?
	trap - EXIT HUP INT TERM
	if [ "$rc" -ne 0 ]; then
		echo "FAIL: case=$case_label stage=$stage status=$rc; dedicated jail=$jname" >&2
		echo "Retained mounts and files: $t $jwork" >&2
		exit "$rc"
	fi

	echo "PASS: all 27 jail lifecycle cases; kept files/logs: $t $jwork"
}

trap finish EXIT
trap 'exit 1' HUP INT TERM
echo "Host work directory: $t"
echo "Jail work directory: $inside (host: $jwork)"
echo 'Existing jails are left running; only fresh ufs-life-* jails are removed.'
chmod 0755 "$jwork"
cc -std=c11 -Wall -Wextra -Werror -O2 "$script_dir/lifecycle_io.c" -ljail -o "$t/lifecycle_io"
cp "$t/lifecycle_io" "$jwork/lifecycle_io"
chmod 0755 "$jwork/lifecycle_io"
printf 'Original\n' > "$t/expected-map"
truncate -s 4096 "$t/expected-map"
printf 'original\n' > "$t/expected-fd"
truncate -s 4096 "$t/expected-fd"
printf 'covered\n' > "$t/expected-covered"
number=0
for route in direct cache nocache; do
	for state in fd map both; do
		for mode in normal force remove; do
			number=$((number + 1))
			case_label="$number/27 route=$route state=$state mode=$mode"
			echo "CASE: $case_label"
			host_case="$t/case-$number"
			jail_case="$jwork/case-$number"
			inside_case="$inside/case-$number"
			mkdir "$host_case" "$host_case/lower" "$host_case/view" "$jail_case" "$jail_case/merged"
			chmod 0755 "$host_case/lower" "$jail_case" "$jail_case/merged"
			jname="ufs-life-$tag-$number"
			stage=create-dedicated-jail
			jail -c "name=$jname" "path=$root" "host.hostname=$jname" persist
			uid=$(jexec -U "$user" "$jname" /usr/bin/id -u)
			gid=$(jexec -U "$user" "$jname" /usr/bin/id -g)
			case "$uid" in
				'' | 0 | *[!0-9]*)
					echo 'A non-root jail user is required' >&2
					exit 2
					;;
			esac

			case "$gid" in
				'' | *[!0-9]*)
					exit 2
					;;
			esac

			cp "$t/expected-fd" "$host_case/lower/file"
			chown "$uid:$gid" "$host_case/lower/file"
			chmod 0644 "$host_case/lower/file"
			sh "$script_dir/manifest.sh" "$host_case/lower" > "$host_case/lower-before"
			stage=mount-stack
			mount -t tmpfs -o size=32m tmpfs "$jail_case/merged"
			chown "$uid:$gid" "$jail_case/merged"
			chmod 0755 "$jail_case/merged"
			mount -t nullfs "$jail_case/merged" "$host_case/view"
			mount -t unionfs -o below "$host_case/lower" "$jail_case/merged"
			if [ "$route" = direct ]; then
				file="$inside_case/merged/file"
				cut="$jail_case/merged"
			else
				cp "$t/expected-covered" "$jail_case/alias"
				if [ "$route" = nocache ]; then
					mount -t nullfs -o nocache "$jail_case/merged/file" "$jail_case/alias"
				else
					mount -t nullfs "$jail_case/merged/file" "$jail_case/alias"
				fi

				file="$inside_case/alias"
				cut="$jail_case/alias"
			fi

			test ! -e "$host_case/view/file"
			stage=active-resources
			echo "BEGIN: $case_label; active FD/mmap action"
			if "$t/lifecycle_io" case "$jname" "$user" "$inside/lifecycle_io" \
				"$file" "$cut" "$state" "$mode" > "$host_case/controller.log" 2> "$host_case/worker.log"; then
				cat "$host_case/controller.log"
				cat "$host_case/worker.log"
			else
				rc=$?
				cat "$host_case/controller.log"
				cat "$host_case/worker.log" >&2
				echo "FAIL: lifecycle controller status=$rc" >&2
				exit "$rc"
			fi

			stage=remaining-mounts
			if [ "$route" != direct ]; then
				cmp "$t/expected-covered" "$jail_case/alias"
				umount "$jail_case/merged"
			fi

			stage=verify-upper-lower
			if [ "$state" = fd ]; then
				expected="$t/expected-fd"
			else
				expected="$t/expected-map"
			fi

			cmp "$expected" "$host_case/view/file"
			test "$(stat -f %u "$host_case/view/file")" = "$uid"
			sh "$script_dir/manifest.sh" "$host_case/lower" > "$host_case/lower-after"
			cmp "$host_case/lower-before" "$host_case/lower-after"
			if [ "$mode" != remove ]; then
				jail -r "$jname"
			fi

			jname=-
			umount "$host_case/view"
			umount "$jail_case/merged"
			echo "PASS: $case_label; upper data/owner, lower manifest and remaining unmounts"
		done
	done
done

stage=complete
