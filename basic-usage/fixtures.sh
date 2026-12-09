#!/bin/sh
# Copyright (c) 2026 Eduard Siboshvili
#
# SPDX-License-Identifier: BSD-2-Clause

set -eu
[ "$#" = 2 ] || exit 2
lower=$1
upper=$2
mkdir -p "$lower/nested/sub" "$lower/emptydir" "$upper/nested"
printf 'lower\n' > "$lower/collision"
printf 'upper\n' > "$upper/collision"
printf 'upper-only\n' > "$upper/upper-only"
printf 'original\n' > "$lower/append"
printf 'truncate-original\n' > "$lower/truncate"
printf 'edit-original\n' > "$lower/edit"
printf 'rename-original\n' > "$lower/rename-src"
printf 'remove-original\n' > "$lower/remove"
printf 'permissions-original\n' > "$lower/permissions"
printf 'nested-original\n' > "$lower/nested/sub/read"
printf '#!/bin/sh\nprintf "unionfs-exec\\n"\n' > "$lower/program"
chmod 0755 "$lower/program"
chmod 0644 "$lower/permissions"
ln -s nested/sub/read "$lower/link-lower"
