#!/bin/sh
# Copyright (c) 2026 Eduard Siboshvili
#
# SPDX-License-Identifier: BSD-2-Clause

set -eu
[ "${1-}" = --run ] && [ "$#" -le 3 ] || {
	echo "Usage: sh $0 --run [tmpfs|native] [test-module.ko]" >&2
	exit 2
}
kind=${2:-tmpfs}
case "$kind" in
	tmpfs | native)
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
if ! sysctl -n security.mac.version > /dev/null 2>&1; then
	echo 'UNSUPPORTED: running kernel has no MAC framework; rebuild with options MAC' >&2
	exit 77
fi

if sysctl -n security.mac.unionfs_regress.enabled > /dev/null 2>&1; then
	echo 'Refusing to reuse an already loaded regression policy; inspect/unload it first' >&2
	exit 2
fi

module=${3:-"$script_dir/mac_policy/mac_unionfs_regress.ko"}
[ -r "$module" ] || {
	echo "Build the test policy first: make -C $script_dir/mac_policy SYSDIR=/usr/src/sys KERNBUILDDIR=the-matching-kernel-build-directory" >&2
	exit 2
}
module=$(realpath "$module")
uid=$(id -u nobody)
gid=$(id -g nobody)
[ "$uid" != 0 ] || exit 2
t=$(mktemp -d /var/tmp/unionfs-mac.XXXXXXXX)
loaded=0
stage=setup
passed=0
finish()
{
	rc=$?
	trap - EXIT HUP INT TERM
	# Always remove only the test policy loaded by this invocation, including
	# after an assertion/timeout. Existing MAC policy settings are untouched.
	if [ "$loaded" = 1 ]; then
		if ! sysctl security.mac.unionfs_regress.enabled=0; then
			rc=1
		fi

		if ! kldunload mac_unionfs_regress; then
			echo 'FAIL: test policy unload failed' >&2
			rc=1
		fi
	fi

	if [ "$rc" -ne 0 ]; then
		echo "FAIL/UNSUPPORTED: stage=$stage status=$rc; retained mounts/files: $t" >&2
		exit "$rc"
	fi

	echo "PASS: $passed MAC route/identity/action cases, policy unloaded and ordinary unmount; kept $t"
}

trap finish EXIT
trap 'exit 1' HUP INT TERM
echo "Work directory: $t; upper=$kind; MAC version=$(sysctl -n security.mac.version)"
chmod 0755 "$t"
cc -std=c11 -Wall -Wextra -Werror -O2 "$script_dir/security_io.c" -o "$t/security_io"
cc -std=c11 -Wall -Wextra -Werror -O2 "$script_dir/mount_io.c" -o "$t/mount_io"
mkdir "$t/lower" "$t/upper" "$t/raw" "$t/cache" "$t/nocache" "$t/chain2" "$t/chain3"
if [ "$kind" = tmpfs ]; then
	mount -t tmpfs -o size=64m tmpfs "$t/upper"
fi

chmod 0755 "$t/lower"
chmod 0777 "$t/upper"
stage=whiteout-preflight
"$t/mount_io" whiteout "$t/upper"
stage=load-test-policy
kldload "$module"
loaded=1
[ "$(sysctl -n security.mac.unionfs_regress.enabled)" = 0 ] || exit 1
# Allocate all fixtures before snapshotting lower. No kernel hooks are
# armed yet, and the underlying lower names are never deleted by the test.
for route in upper cache nocache chain3; do
	for identity in root nobody; do
		for action in deny-open deny-readdir allow opaque nonempty; do
			name="$route-$identity-$action"
			mkdir "$t/lower/$name" "$t/upper/$name"
			chmod 0777 "$t/lower/$name" "$t/upper/$name"
			case "$action" in
				opaque)
					printf 'hidden lower payload\n' > "$t/lower/$name/payload"
					chflags opaque "$t/upper/$name"
					;;
				nonempty)
					printf 'visible lower payload\n' > "$t/lower/$name/payload"
					;;
			esac
		done
	done
done

sh "$script_dir/manifest.sh" "$t/lower" > "$t/lower.before"
mount -t nullfs "$t/upper" "$t/raw"
mount -t unionfs -o below "$t/lower" "$t/upper"
mount -t nullfs "$t/upper" "$t/cache"
mount -t nullfs -o nocache "$t/upper" "$t/nocache"
mount -t nullfs -o nocache "$t/cache" "$t/chain2"
mount -t nullfs "$t/chain2" "$t/chain3"
for route in upper cache nocache chain3; do
	for identity in root nobody; do
		case "$identity" in
			root)
				u=0
				g=0
				;;
			nobody)
				u=$uid
				g=$gid
				;;
		esac

		for action in deny-open deny-readdir allow opaque nonempty; do
			name="$route-$identity-$action"
			stage="$route/$identity/$action"
			echo "BEGIN: $stage"
			"$t/security_io" mac "$t/lower/$name" "$t/$route/$name" "$u" "$g" "$action"
			case "$action" in
				nonempty)
					[ -d "$t/raw/$name" ] && [ -f "$t/lower/$name/payload" ] || exit 1
					;;
				*)
					[ ! -d "$t/raw/$name" ] || {
						echo 'FAIL: upper removal/recovery did not complete' >&2
						exit 1
					}
					;;
			esac

			passed=$((passed + 1))
		done
	done
done

stage=ordinary-unmount
sysctl security.mac.unionfs_regress.enabled=0
umount "$t/chain3"
umount "$t/chain2"
umount "$t/nocache"
umount "$t/cache"
umount "$t/upper"
umount "$t/raw"
sh "$script_dir/manifest.sh" "$t/lower" > "$t/lower.after"
cmp "$t/lower.before" "$t/lower.after"
if [ "$kind" = tmpfs ]; then
	umount "$t/upper"
fi

stage=complete
