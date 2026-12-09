#!/bin/sh
# Copyright (c) 2026 Eduard Siboshvili
#
# SPDX-License-Identifier: BSD-2-Clause

set -eu
[ "${1-}" = --run ] && [ "$#" -ge 4 ] && [ "$#" -le 5 ] || {
	echo "Usage: sh $0 --run native|tmpfs JAIL_NAME JAIL_ROOT [jail-user:default=nobody]" >&2
	exit 2
}
kind=$2
jail_name=$3
jail_user=${5:-nobody}
case "$kind" in
	native | tmpfs)
		;;
	*)
		exit 2
		;;
esac

[ "$(uname -s)" = FreeBSD ] && [ "$(id -u)" = 0 ] || {
	echo 'FreeBSD host root required' >&2
	exit 2
}
script_dir=$(
	CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P
)
jail_root=$(realpath "$4")
[ "$jail_root" != / ] || {
	echo 'A separate jail root is required' >&2
	exit 2
}
case "$jail_root" in
	*[[:space:]]*)
		echo 'No whitespace in jail root' >&2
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

t=$(mktemp -d /var/tmp/ujipc.XXXXXXXX)
jwork=$(mktemp -d "$jail_root/tmp/ujipc.XXXXXXXX")
inside=${jwork#"$jail_root"}
stage=setup
passed=0
finish()
{
	rc=$?
	trap - EXIT HUP INT TERM
	if [ "$rc" -ne 0 ]; then
		echo "FAIL: stage=$stage status=$rc; retained mounts/files: $t $jwork" >&2
		exit "$rc"
	fi

	echo "PASS: $passed jail socket file-mount cases and ordinary unmount; kept $t $jwork"
}

trap finish EXIT
trap 'exit 1' HUP INT TERM
echo "Host work directory: $t; upper=$kind"
echo "Jail: $jail_name; work directory: $inside; non-root user=$jail_user"
mkdir "$t/lower" "$t/upper" "$t/view" "$jwork/clients"
chmod 0755 "$jwork"
chown "$user_uid:$user_gid" "$jwork/clients"
chmod 0700 "$jwork/clients"
cc -std=c11 -Wall -Wextra -Werror -O2 "$script_dir/ipc_io.c" -o "$jwork/ipc_io"
chmod 0755 "$jwork/ipc_io"
if [ "$kind" = tmpfs ]; then
	mount -t tmpfs -o size=64m tmpfs "$t/upper"
fi

run_layer()
{
	layer=$1
	for type in stream dgram; do
		for mode in cache nocache; do
			for who in root "$jail_user"; do
				passed_next=$((passed + 1))
				name="s-$passed_next"
				stage="$layer/$type/$mode/$who"
				echo "BEGIN: $stage"
				case "$layer" in
					control)
						bindpath="$t/upper/$name"
						source=$bindpath
						;;
					lower)
						bindpath="$t/lower/$name"
						source="$t/upper/$name"
						;;
					upper)
						bindpath="$t/upper/$name"
						source=$bindpath
						;;
				esac

				# Helper creates a closed bound VSOCK as the mountpoint.
				"$jwork/ipc_io" jail-file "$type" "$bindpath" "$source" \
					"$jwork/$name" "$jail_name" "$who" "$inside/ipc_io" \
					"$inside/$name" "$inside/clients/c-$passed_next" \
					"$jwork/clients/c-$passed_next" "$mode"
				case "$layer" in
					lower)
						[ -S "$t/lower/$name" ] || {
							echo 'FAIL: lower socket missing' >&2
							exit 1
						}
						if ls -aW "$t/view" | awk -v n="$name" '$0 == n { found=1 } END { exit !found }'; then
							echo 'FAIL: lower socket gained an upper entry or whiteout' >&2
							exit 1
						fi

						;;
					upper)
						[ -S "$t/view/$name" ] && [ ! -e "$t/lower/$name" ] || {
							echo 'FAIL: new socket is not upper-only' >&2
							exit 1
						}
						;;
				esac

				passed=$passed_next
			done
		done
	done

}

# Same host server and jailed client, but direct physical socket source.
run_layer control
stage=unionfs-mount
mount -t nullfs "$t/upper" "$t/view"
mount -t unionfs -o below "$t/lower" "$t/upper"
run_layer lower
run_layer upper
stage=ordinary-unmount
umount "$t/upper"
umount "$t/view"
if [ "$kind" = tmpfs ]; then
	umount "$t/upper"
fi

stage=complete
