#!/bin/zsh
# Builds a folder whose correct sizes are known by construction.
# Usage: scripts/make-fixture.sh <empty-dir>
set -eu
D="$1"
mkdir -p "$D/clones" "$D/sparse" "$D/links/a" "$D/links/b" "$D/plain" "$D/partial"
# 1. A 20 MiB file of random data and a full APFS clone of it.
dd if=/dev/urandom of="$D/clones/original.bin" bs=1m count=20 status=none
cp -c "$D/clones/original.bin" "$D/clones/clone.bin"
# 2. A sparse file: 1 GiB long, 1 MiB actually written.
mkfile -n 1g "$D/sparse/sparse.img"
dd if=/dev/urandom of="$D/sparse/sparse.img" bs=1m count=1 conv=notrunc status=none
# 3. A hard link pair in two subfolders: 8 MiB stored once.
dd if=/dev/urandom of="$D/links/a/data.bin" bs=1m count=8 status=none
ln "$D/links/a/data.bin" "$D/links/b/data-link.bin"
# 4. A plain 4 MiB file and 100 small files of 4 KiB.
dd if=/dev/urandom of="$D/plain/plain.bin" bs=1m count=4 status=none
for i in $(seq 1 100); do dd if=/dev/urandom of="$D/plain/small-$i.txt" bs=4k count=1 status=none; done
# 5. A clone that was partly rewritten afterwards: 16 MiB, first 4 MiB changed.
dd if=/dev/urandom of="$D/partial/base.bin" bs=1m count=16 status=none
cp -c "$D/partial/base.bin" "$D/partial/edited.bin"
dd if=/dev/urandom of="$D/partial/edited.bin" bs=1m count=4 conv=notrunc status=none
sync
echo "fixture ready: $D"
