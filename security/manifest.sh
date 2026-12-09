#!/bin/sh
# Copyright (c) 2026 Eduard Siboshvili
#
# SPDX-License-Identifier: BSD-2-Clause

set -eu
[ "$#" = 1 ] || exit 2
lower=$1
(
	cd "$lower" && find -s . -type f -exec sha256 -r {} \;
)
(
	cd "$lower" && find -s . -exec stat -f '%N|%p|%u|%g|%z|%l|%m' {} \;
)
(
	cd "$lower" && find -s . -type l -exec readlink {} \;
)
