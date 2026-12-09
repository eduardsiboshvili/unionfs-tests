#!/bin/sh
# Copyright (c) 2026 Eduard Siboshvili
#
# SPDX-License-Identifier: BSD-2-Clause

set -eu
[ "$#" -ge 1 ] && [ "$#" -le 3 ] || {
	echo "Usage: sh $0 SOURCE_JAIL_ROOT [peer-name:unionfs-peer] [parent:/var/tmp]" >&2
	exit 2
}
[ "$(uname -s)" = FreeBSD ] && [ "$(id -u)" = 0 ] || {
	echo 'FreeBSD host root required' >&2
	exit 2
}
source_root=$(realpath "$1")
peer_name=${2:-unionfs-peer}
parent=$(realpath "${3:-/var/tmp}")
[ "$source_root" != / ] && [ -x "$source_root/bin/sh" ] || {
	echo 'A separate unpacked base is required' >&2
	exit 2
}
case "$source_root$parent" in
	*[[:space:]]*)
		echo 'No whitespace in paths' >&2
		exit 2
		;;
esac

case "$parent/" in
	"$source_root/"*)
		echo 'Destination must be outside source root' >&2
		exit 2
		;;
esac

if jls -j "$peer_name" > /dev/null 2>&1; then
	echo "Jail $peer_name already exists; refusing to replace it" >&2
	exit 2
fi

inventory=$(mktemp /var/tmp/ujipc-mounts.XXXXXXXX)
mount -p > "$inventory"
if ! awk -v root="$source_root/" 'index($2,root)==1 {print "Active source mount: " $2; bad=1} END {exit bad}' "$inventory"; then
	rm "$inventory"
	echo 'Unmount nested source mounts before copying the base' >&2
	exit 2
fi

rm "$inventory"
peer_root=$(mktemp -d "$parent/cow-jail-peer.XXXXXXXX")
transfer=$(mktemp -d "$parent/ujipc-copy.XXXXXXXX")
finish()
{
	rc=$?
	trap - EXIT HUP INT TERM
	if [ "$rc" -ne 0 ]; then
		echo "FAIL: retained copy $peer_root and transfer directory $transfer" >&2
	fi

	exit "$rc"
}

trap finish EXIT
trap 'exit 1' HUP INT TERM
echo "Copying base to $peer_root (excluding temporary/runtime contents)"
# Stage the archive so an error creating it cannot be hidden by a pipeline.
# Runtime contents are omitted; required directories are restored below.
tar -C "$source_root" --exclude './tmp/*' --exclude './var/run/*' -cpf "$transfer/base.tar" .
tar -C "$peer_root" -xpf "$transfer/base.tar"
# Exclude patterns may omit the directory itself as well as its contents.
mkdir -p "$peer_root/tmp" "$peer_root/var/run"
chmod 1777 "$peer_root/tmp"
rm "$transfer/base.tar"
rmdir "$transfer"
jail -c name="$peer_name" path="$peer_root" host.hostname="$peer_name" persist
echo "PASS: peer jail created: name=$peer_name root=$peer_root"
echo 'Use this root as the final path argument to jail-peer.sh.'
