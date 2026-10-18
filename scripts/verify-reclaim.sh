#!/bin/zsh
# Measured-reclaim check: predicts what deleting a folder frees, deletes it,
# and measures the change in free space reported by the volume.
# Works only inside ~/.hermes/cache/scratch (truesize-cli refuses other paths).
set -eu
cd "${0:A:h}/.."
CLI=.build/release/truesize-cli
B=$HOME/.hermes/cache/scratch/truesize-reclaim-$$
mkdir -p "$B"
SIZE_MB=${SIZE_MB:-2048}

echo "== A. plain ${SIZE_MB} MB file"
mkdir -p "$B/plain" && dd if=/dev/urandom of="$B/plain/data.bin" bs=1m count=$SIZE_MB status=none
$CLI measure "$B/plain"

echo "== B. a clone alone (original stays elsewhere): predicts ~0"
mkdir -p "$B/orig" "$B/clone-only"
dd if=/dev/urandom of="$B/orig/data.bin" bs=1m count=$SIZE_MB status=none
cp -c "$B/orig/data.bin" "$B/clone-only/data.bin"
$CLI measure "$B/clone-only"

echo "== C. original + clone in one folder: du counts both, frees one"
mkdir -p "$B/pair"
mv "$B/orig/data.bin" "$B/pair/original.bin"
cp -c "$B/pair/original.bin" "$B/pair/clone.bin"
du -sk "$B/pair" | awk '{printf "du says %.0f MB\n", $1/1024}'
$CLI measure "$B/pair"
rm -rf "$B"
