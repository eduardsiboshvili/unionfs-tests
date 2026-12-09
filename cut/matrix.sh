#!/bin/sh
# Copyright (c) 2026 Eduard Siboshvili
#
# SPDX-License-Identifier: BSD-2-Clause

set -eu
usage()
{
	echo "Usage: sh $0 --run [depth:2..8] [rounds:1..1000] [parent]" >&2
	exit 2
}

[ "${1-}" = --run ] || usage
[ "$#" -le 4 ] || usage
depth=${2:-3}
rounds=${3:-1}
case "$depth" in
	[2-8])
		;;
	*)
		usage
		;;
esac

case "$rounds" in
	'' | *[!0-9]* | 0*)
		usage
		;;
esac

[ "$rounds" -le 1000 ] || usage
[ "$(uname -s)" = FreeBSD ] || {
	echo 'FreeBSD required' >&2
	exit 77
}
[ "$(id -u)" = 0 ] || {
	echo 'root required' >&2
	exit 77
}
script_dir=$(
	CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P
)
parent=$(
	CDPATH='' cd -- "${4:-/var/tmp}" && pwd -P
)
points=
i=1
while [ "$i" -le "$depth" ]; do
	points="$points u$i n$i"
	i=$((i + 1))
done

points="$points a b c"
total=$(((2 * depth + 3) * 45 * rounds))
completed=0
round=1
while [ "$round" -le "$rounds" ]; do
	for topology in lower upper mixed; do
		for point in $points; do
			for mode in normal force cascade; do
				for state in idle held race mmap race-map; do
					echo "CASE $((completed + 1))/$total: round=$round depth=$depth cut=$point mode=$mode state=$state topology=$topology"
					if sh "$script_dir/cut.sh" --run "$depth" "$point" \
						"$mode" "$state" "$topology" mixed "$parent"; then
						completed=$((completed + 1))
					else
						echo 'FAIL: stopping matrix at the first failed case' >&2
						exit 1
					fi
				done
			done
		done
	done

	round=$((round + 1))
done

echo "PASS: $completed/$total cuts and cleanup; inspect kernel console for WITNESS"
