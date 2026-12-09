#!/bin/sh
# Copyright (c) 2026 Eduard Siboshvili
#
# SPDX-License-Identifier: BSD-2-Clause

set -eu
usage()
{
	echo "Usage: sh $0 --run native|tmpfs [all|fifo|stream|dgram|rebind|lower-rebind|CASE] [parent]" >&2
	exit 2
}

[ "${1-}" = --run ] && [ "$#" -ge 2 ] && [ "$#" -le 4 ] || usage
kind=$2
selection=${3:-all}
case "$kind" in
	native | tmpfs)
		;;
	*)
		usage
		;;
esac

cases='stream-lower-rebind stream-lower-rebind-cache stream-lower-rebind-nocache stream-lower-rebind-chain stream-lower-rebind-file dgram-lower-rebind dgram-lower-rebind-cache dgram-lower-rebind-nocache dgram-lower-rebind-chain dgram-lower-rebind-file fifo-u-nb fifo-u-block fifo-u-cross fifo-l-nb fifo-l-block fifo-l-cross fifo-alias-nb fifo-alias-block stream-upper stream-lower stream-alias stream-cross stream-rebind stream-rebind-cache stream-rebind-nocache stream-rebind-cross stream-rebind-chain stream-rebind-chain-cross dgram-upper dgram-lower dgram-alias dgram-cross dgram-rebind dgram-rebind-cache dgram-rebind-nocache dgram-rebind-cross dgram-rebind-chain dgram-rebind-chain-cross'
case "$selection" in
	all | fifo | stream | dgram | rebind | lower-rebind)
		;;
	*)
		found=0
		for name in $cases; do
			if [ "$selection" = "$name" ]; then
				found=1
			fi
		done

		[ "$found" = 1 ] || usage
		;;
esac

[ "$(uname -s)" = FreeBSD ] && [ "$(id -u)" = 0 ] || {
	echo 'FreeBSD host root required' >&2
	exit 2
}
script_dir=$(
	CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P
)
parent=$(
	CDPATH='' cd -- "${4:-/var/tmp}" && pwd -P
)
case "$parent" in
	*[[:space:]]*)
		echo 'No whitespace in parent path' >&2
		exit 2
		;;
esac

t=$(mktemp -d "$parent/unionfs-ipc.XXXXXXXX")
stage=setup
passed=0
finish()
{
	rc=$?
	trap - EXIT HUP INT TERM
	if [ "$rc" -ne 0 ]; then
		echo "FAIL: stage=$stage status=$rc; retained mounts/files: $t" >&2
		exit "$rc"
	fi

	echo "PASS: $passed IPC controls/cases and ordinary unmount; kept $t"
}

trap finish EXIT
trap 'exit 1' HUP INT TERM
echo "Work directory: $t; upper=$kind selection=$selection"
cc -std=c11 -Wall -Wextra -Werror -O2 "$script_dir/ipc_io.c" -o "$t/ipc_io"
mkdir "$t/lower" "$t/upper" "$t/view" "$t/alias" "$t/alias-nc" "$t/chain2" "$t/chain3"
if [ "$kind" = tmpfs ]; then
	mount -t tmpfs -o size=64m tmpfs "$t/upper"
fi

run()
{
	stage=$1
	shift
	echo "BEGIN: $stage"
	"$t/ipc_io" "$@"
	passed=$((passed + 1))
}

run control-anonymous-pipe pipe
run control-socketpair-stream pair stream
run control-socketpair-dgram pair dgram
mkfifo "$t/lower/control-f"
run control-physical-fifo-nonblock fifo existing "$t/lower/control-f" "$t/lower/control-f" nonblock
run control-physical-fifo-blocking fifo existing "$t/lower/control-f" "$t/lower/control-f" blocking
run control-physical-stream socket stream "$t/upper/control-s" "$t/upper/control-s" -
run control-physical-dgram socket dgram "$t/upper/control-d" "$t/upper/control-d" "$t/upper/control-c"
run control-physical-rebind rebind "$t/upper/control-r"
run control-physical-dgram-rebind rebind dgram "$t/upper/control-dr" "$t/upper/control-dr" "$t/upper/control-dr" "$t/upper/control-dr"
rm "$t/upper/control-s" "$t/upper/control-d" "$t/upper/control-c" "$t/upper/control-r" "$t/upper/control-dr" "$t/upper/control-dr.c1" "$t/upper/control-dr.c2" "$t/upper/control-dr.c3" "$t/upper/control-dr.c4"
for name in fifo-l-nb fifo-l-block fifo-l-cross; do
	mkfifo "$t/lower/$name"
done

for name in fifo-l-nb fifo-l-block fifo-l-cross; do
	stat -f '%i|%p|%u|%g' "$t/lower/$name" > "$t/$name.before"
done

mount -t nullfs "$t/upper" "$t/view"
mount -t unionfs -o below "$t/lower" "$t/upper"
mount -t nullfs "$t/upper" "$t/alias"
mount -t nullfs -o nocache "$t/upper" "$t/alias-nc"
mount -t nullfs -o nocache "$t/alias" "$t/chain2"
mount -t nullfs "$t/chain2" "$t/chain3"
for name in $cases; do
	group=${name%%-*}
	if [ "$selection" = lower-rebind ]; then
		case "$name" in
			stream-lower-rebind* | dgram-lower-rebind*)
				;;
			*)
				continue
				;;
		esac

	elif [ "$selection" = rebind ]; then
		case "$name" in
			stream-rebind* | dgram-rebind*)
				;;
			*)
				continue
				;;
		esac

	elif [ "$selection" != all ] && [ "$selection" != "$group" ] && [ "$selection" != "$name" ]; then
		continue
	fi

	case "$name" in
		fifo-*)
			create=create
			rd="$t/upper/$name"
			wr=$rd
			blocking=nonblock
			case "$name" in
				*-block)
					blocking=blocking
					;;
			esac

			case "$name" in
				fifo-l-*)
					create=existing
					;;
				fifo-alias-*)
					rd="$t/alias/$name"
					wr=$rd
					;;
			esac

			case "$name" in
				fifo-u-cross)
					wr="$t/view/$name"
					;;
				fifo-l-cross)
					wr="$t/lower/$name"
					;;
			esac

			run "$name" fifo "$create" "$rd" "$wr" "$blocking"
			if [ "$create" = create ]; then
				[ -p "$t/view/$name" ] || {
					echo 'FAIL: upper FIFO is not a FIFO' >&2
					exit 1
				}
				[ ! -e "$t/lower/$name" ] || {
					echo 'FAIL: new FIFO appeared in lower' >&2
					exit 1
				}
			else
				[ ! -e "$t/view/$name" ] || {
					echo 'FAIL: lower FIFO was copied up' >&2
					exit 1
				}
			fi

			;;
		stream-lower-rebind* | dgram-lower-rebind*)
			bindpath="$t/lower/$name"
			connectpath="$t/upper/$name"
			case "$name" in
				*-cache)
					connectpath="$t/alias/$name"
					;;
				*-nocache)
					connectpath="$t/alias-nc/$name"
					;;
				*-chain)
					connectpath="$t/chain3/$name"
					;;
			esac

			case "$name" in
				*-file)
					target="$t/file-$group"
					run "$name" rebind-file "$group" "$bindpath" "$bindpath" "$connectpath" "$bindpath" "$target"
					;;
				*)
					run "$name" rebind "$group" "$bindpath" "$bindpath" "$connectpath" "$bindpath"
					;;
			esac

			[ -S "$t/lower/$name" ] || {
				echo 'FAIL: replacement lower socket missing' >&2
				exit 1
			}
			# -e cannot distinguish absence from a whiteout. Inspect the raw upper
			# directory too, so a hidden lower endpoint cannot be called a pass.
			if ls -aW "$t/view" | awk -v n="$name" '$0 == n { found=1 } END { exit !found }'; then
				echo 'FAIL: lower socket gained an upper entry or whiteout' >&2
				exit 1
			fi

			;;
		stream-rebind* | dgram-rebind*)
			oldbind="$t/upper/$name"
			newbind=$oldbind
			connectpath=$oldbind
			unlinkpath=$oldbind
			case "$name" in
				stream-rebind-cache | dgram-rebind-cache)
					oldbind="$t/alias/$name"
					newbind=$oldbind
					connectpath=$oldbind
					unlinkpath=$oldbind
					;;
				stream-rebind-nocache | dgram-rebind-nocache)
					oldbind="$t/alias-nc/$name"
					newbind=$oldbind
					connectpath=$oldbind
					unlinkpath=$oldbind
					;;
				stream-rebind-cross | dgram-rebind-cross)
					oldbind="$t/alias/$name"
					newbind="$t/alias-nc/$name"
					connectpath="$t/alias/$name"
					unlinkpath="$t/upper/$name"
					;;
				stream-rebind-chain | dgram-rebind-chain)
					oldbind="$t/chain3/$name"
					newbind=$oldbind
					connectpath=$oldbind
					unlinkpath=$oldbind
					;;
				stream-rebind-chain-cross | dgram-rebind-chain-cross)
					oldbind="$t/chain3/$name"
					newbind="$t/alias-nc/$name"
					connectpath="$t/chain3/$name"
					unlinkpath="$t/alias/$name"
					;;
			esac

			run "$name" rebind "$group" "$oldbind" "$newbind" "$connectpath" "$unlinkpath"
			[ -S "$t/view/$name" ] || {
				echo 'FAIL: rebound upper socket node missing' >&2
				exit 1
			}
			[ ! -e "$t/lower/$name" ] || {
				echo 'FAIL: rebound socket appeared in lower' >&2
				exit 1
			}
			;;
		stream-* | dgram-*)
			type=$group
			bindpath="$t/upper/$name"
			connectpath=$bindpath
			clientpath="$t/upper/c-$name"
			case "$name" in
				*-lower)
					bindpath="$t/lower/$name"
					# A native client binding isolates unionfs lookup/connect to the
					# pre-existing live lower endpoint in the datagram case.
					clientpath="$t/view/c-$name"
					;;
				*-alias)
					bindpath="$t/alias/$name"
					;;
				*-cross)
					connectpath="$t/view/$name"
					;;
			esac

			run "$name" socket "$type" "$bindpath" "$connectpath" "$clientpath"
			case "$name" in
				*-lower)
					[ -S "$t/lower/$name" ] || {
						echo 'FAIL: lower socket node type changed' >&2
						exit 1
					}
					[ ! -e "$t/view/$name" ] || {
						echo 'FAIL: lower socket was copied up' >&2
						exit 1
					}
					;;
				*)
					[ -S "$t/view/$name" ] || {
						echo 'FAIL: upper socket node missing' >&2
						exit 1
					}
					[ ! -e "$t/lower/$name" ] || {
						echo 'FAIL: new socket appeared in lower' >&2
						exit 1
					}
					;;
			esac

			;;
	esac
done

stage=lower-fifo-identity
for name in fifo-l-nb fifo-l-block fifo-l-cross; do
	stat -f '%i|%p|%u|%g' "$t/lower/$name" > "$t/$name.after"
	cmp "$t/$name.before" "$t/$name.after"
	[ ! -e "$t/view/$name" ] || {
		echo 'FAIL: lower FIFO copied up' >&2
		exit 1
	}
done

stage=ordinary-unmount
umount "$t/chain3"
umount "$t/chain2"
umount "$t/alias-nc"
umount "$t/alias"
umount "$t/upper"
umount "$t/view"
if [ "$kind" = tmpfs ]; then
	umount "$t/upper"
fi

stage=complete
