#!/bin/sh
# Copyright (c) 2026 Eduard Siboshvili
#
# SPDX-License-Identifier: BSD-2-Clause

set -eu
[ "${1-}" = --run ] && [ "$#" -ge 6 ] && [ "$#" -le 7 ] || {
	echo "Usage: sh $0 --run native|tmpfs SERVER_JAIL SERVER_ROOT CLIENT_JAIL CLIENT_ROOT [non-root-user:nobody]" >&2
	exit 2
}
kind=$2
server_jail=$3
client_jail=$5
nonroot=${7:-nobody}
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
server_root=$(realpath "$4")
client_root=$(realpath "$6")
case "$server_root$client_root" in
	*[[:space:]]*)
		echo 'No whitespace in paths' >&2
		exit 2
		;;
esac

[ "$server_root" != / ] && [ "$client_root" != / ] && [ "$server_jail" != "$client_jail" ] || exit 2
case "$server_root/" in
	"$client_root/"*)
		echo 'Jail roots must be disjoint' >&2
		exit 2
		;;
esac

case "$client_root/" in
	"$server_root/"*)
		echo 'Jail roots must be disjoint' >&2
		exit 2
		;;
esac

validate()
{
	reported=$(jls -j "$1" -n path)
	case "$reported" in
		path=*)
			actual=${reported#path=}
			;;
		*)
			exit 2
			;;
	esac

	[ "$(realpath "$actual")" = "$2" ] || {
		echo 'Jail name/root mismatch' >&2
		exit 2
	}
	uid=$(jexec -U "$nonroot" "$1" /usr/bin/id -u)
	case "$uid" in
		'' | 0 | *[!0-9]*)
			echo 'A non-root account is required in each jail' >&2
			exit 2
			;;
	esac

}

validate "$server_jail" "$server_root"
validate "$client_jail" "$client_root"
for base_root in "$server_root" "$client_root"; do
	[ -d "$base_root/tmp" ] || {
		echo "Missing jail tmp directory: $base_root/tmp; create it with mode 1777 before running" >&2
		exit 2
	}
done

t=$(mktemp -d /var/tmp/ujipc.XXXXXXXX)
swork=$(mktemp -d "$server_root/tmp/ujipc.XXXXXXXX")
cwork=$(mktemp -d "$client_root/tmp/ujipc.XXXXXXXX")
sinside=${swork#"$server_root"}
cinside=${cwork#"$client_root"}
stage=setup
passed=0
finish()
{
	rc=$?
	trap - EXIT HUP INT TERM
	if [ "$rc" -ne 0 ]; then
		echo "FAIL: stage=$stage status=$rc; retained mounts/files: $t $swork $cwork" >&2
		exit "$rc"
	fi

	echo "PASS: $passed jail-to-jail cases and ordinary unmount; kept $t $swork $cwork"
}

trap finish EXIT
trap 'exit 1' HUP INT TERM
echo "Host: $t; upper=$kind"
echo "Server jail: $server_jail $sinside; client jail: $client_jail $cinside"
mkdir "$t/lower" "$t/upper" "$t/view" "$swork/tree" "$swork/lower" "$swork/replies" "$cwork/clients"
chmod 0755 "$swork" "$cwork"
chmod 0777 "$t/lower" "$t/upper" "$cwork/clients"
cc -std=c11 -Wall -Wextra -Werror -O2 "$script_dir/ipc_io.c" -o "$swork/ipc_io"
cp "$swork/ipc_io" "$cwork/ipc_io"
chmod 0755 "$swork/ipc_io" "$cwork/ipc_io"
if [ "$kind" = tmpfs ]; then
	mount -t tmpfs -o size=64m tmpfs "$t/upper"
	chmod 0777 "$t/upper"
fi

# Datagram replies need a server-visible route to the client's bound name.
mount -t nullfs "$cwork/clients" "$swork/replies"
mount -t nullfs "$t/upper" "$swork/tree"
run_layer()
{
	layer=$1
	for type in stream dgram; do
		for mode in cache nocache; do
			for server_user in root "$nonroot"; do
				for client_user in root "$nonroot"; do
					next=$((passed + 1))
					name="s-$next"
					stage="$layer/$type/$mode/$server_user-to-$client_user"
					echo "BEGIN: $stage"
					bindpath="$t/upper/$name"
					serverpath="$sinside/tree/$name"
					if [ "$layer" = lower ]; then
						bindpath="$t/lower/$name"
						serverpath="$sinside/lower/$name"
					fi

					"$swork/ipc_io" jail-peer "$type" "$bindpath" "$t/upper/$name" \
						"$cwork/$name" "$server_jail" "$server_user" "$sinside/ipc_io" \
						"$serverpath" "$sinside/replies/c-$next" \
						"$client_jail" "$client_user" "$cinside/ipc_io" \
						"$cinside/$name" "$cinside/clients/c-$next" "$mode"
					case "$layer" in
						lower)
							[ -S "$t/lower/$name" ] || exit 1
							if ls -aW "$t/view" | awk -v n="$name" '$0 == n {found=1} END {exit !found}'; then
								echo 'FAIL: lower server gained upper entry or whiteout' >&2
								exit 1
							fi

							;;
						upper)
							[ -S "$t/view/$name" ] && [ ! -e "$t/lower/$name" ] || exit 1
							;;
					esac

					passed=$next
				done
			done
		done
	done

}

run_layer control
stage=unionfs-mount
umount "$swork/tree"
mount -t nullfs "$t/upper" "$t/view"
mount -t unionfs -o below "$t/lower" "$t/upper"
mount -t nullfs "$t/upper" "$swork/tree"
mount -t nullfs "$t/lower" "$swork/lower"
run_layer lower
run_layer upper
stage=ordinary-unmount
umount "$swork/lower"
umount "$swork/tree"
umount "$swork/replies"
umount "$t/upper"
umount "$t/view"
if [ "$kind" = tmpfs ]; then
	umount "$t/upper"
fi

stage=complete
