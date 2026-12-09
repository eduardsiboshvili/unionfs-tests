#!/bin/sh
# Copyright (c) 2026 Eduard Siboshvili
#
# SPDX-License-Identifier: BSD-2-Clause

# Public entry point. The original runners own setup, checks and cleanup.
set -eu
root=$(
	CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P
)
registry="$root/tests.tsv"
[ -r "$registry" ] || {
	echo "Missing test registry: $registry; extract the full archive" >&2
	exit 2
}
tab=$(printf '\t')
usage()
{
	cat << 'USAGE'
Usage:
  sh test.sh list
  sh test.sh help [TEST]
  sh test.sh run TEST [arguments...]
  sh test.sh build mac-policy [make arguments...]

Examples:
  sh test.sh run smoke
  sh test.sh run stress --force-unmount 20 /var/tmp
  sh test.sh run security tmpfs
  sh test.sh run ipc tmpfs lower-rebind

Do not add --run: the launcher supplies it to runners that need it.
All remaining arguments are forwarded unchanged; defaults belong to each runner.
No implicit batch run, policy build/load, jail creation or cleanup is performed.
prepare-peer is an explicit setup action listed with the other entries.
USAGE
}

list_tests()
{
	while IFS="$tab" read -r entry script invocation arguments description; do
		case "$entry" in
			'' | \#*)
				continue
				;;
		esac

		printf '%-19s %s\n' "$entry" "$description"
	done < "$registry"

	printf '\nBuild action: mac-policy (matching running kernel options required)\n'
}

lookup()
{
	requested=$1
	while IFS="$tab" read -r entry script invocation arguments description; do
		case "$entry" in
			'' | \#*)
				continue
				;;
		esac

		if [ "$entry" = "$requested" ]; then
			selected_script=$script
			selected_invocation=$invocation
			selected_arguments=$arguments
			selected_description=$description
			return 0
		fi
	done < "$registry"

	echo "Unknown test: $requested; use: sh test.sh list" >&2
	return 1
}

command=${1:-help}
if [ "$#" -gt 0 ]; then
	shift
fi

case "$command" in
	list)
		[ "$#" = 0 ] || {
			usage >&2
			exit 2
		}
		list_tests
		;;
	help | -h | --help)
		if [ "$#" = 0 ]; then
			usage
			exit 0
		fi

		[ "$#" = 1 ] || {
			usage >&2
			exit 2
		}
		if [ "$1" = mac-policy ]; then
			echo 'Usage: sh test.sh build mac-policy [KERNBUILDDIR=/absolute/build/path] [make arguments...]'
			echo 'Build only; does not install/load the module. See security/README.md.'
			exit 0
		fi

		lookup "$1" || exit 2
		printf 'Usage: sh test.sh run %s %s\n' "$1" "$selected_arguments"
		printf '%s\nRunner: %s\n' "$selected_description" "$selected_script"
		echo 'See README.md and the runner family README for complete modes/defaults.'
		;;
	run)
		[ "$#" -ge 1 ] || {
			usage >&2
			exit 2
		}
		name=$1
		shift
		lookup "$name" || exit 2
		[ -f "$root/$selected_script" ] || {
			echo "Missing runner: $selected_script" >&2
			exit 2
		}
		case "$selected_invocation" in
			run)
				exec sh "$root/$selected_script" --run "$@"
				;;
			plain)
				exec sh "$root/$selected_script" "$@"
				;;
			*)
				echo 'Invalid invocation mode in test registry' >&2
				exit 2
				;;
		esac

		;;
	build)
		[ "$#" -ge 1 ] && [ "$1" = mac-policy ] || {
			usage >&2
			exit 2
		}
		shift
		[ "$(uname -s)" = FreeBSD ] || {
			echo 'Build mac-policy on the FreeBSD test host' >&2
			exit 2
		}
		kernel_build=${KERNBUILDDIR:-}
		for argument in "$@"; do
			case "$argument" in
				KERNBUILDDIR=*)
					kernel_build=${argument#KERNBUILDDIR=}
					;;
			esac
		done

		if [ -z "$kernel_build" ]; then
			kernel_build="/usr/obj/usr/src/amd64.amd64/sys/$(sysctl -n kern.ident)"
		fi

		[ -r "$kernel_build/opt_global.h" ] || {
			echo "Kernel options not found: $kernel_build/opt_global.h" >&2
			echo 'Specify the actual build directory: sh test.sh build mac-policy KERNBUILDDIR=/absolute/path' >&2
			exit 2
		}
		exec make -C "$root/security/mac_policy" SYSDIR=/usr/src/sys KERNBUILDDIR="$kernel_build" "$@"
		;;
	*)
		usage >&2
		exit 2
		;;
esac
