#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
output=${1:-"$root/chief-online-collector/build"}
mkdir -p "$output"
output=$(cd "$output" && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

version=1.3.4
curl -fsSL "https://codeload.github.com/TsudaKageyu/minhook/tar.gz/refs/tags/v$version" -o "$scratch/minhook.tgz"
printf '%s  %s\n' '1aebeae4ca898330c507860acc2fca2eb335fe446a3a2b8444c3bf8b2660a14e' "$scratch/minhook.tgz" | sha256sum -c
tar -xzf "$scratch/minhook.tgz" -C "$scratch"
minhook="$scratch/minhook-$version"
objects=()
for source in buffer hook trampoline hde/hde32; do
    object="$scratch/${source##*/}.o"
    i686-w64-mingw32-clang -std=c17 -O2 -I "$minhook/include" -c "$minhook/src/$source.c" -o "$object"
    objects+=("$object")
done

i686-w64-mingw32-clang++ -std=c++20 -Wall -Wextra -O2 -shared -static -Wl,--strip-all \
    -I "$minhook/include" "$root/chief-online-collector/game-module/module.cpp" "${objects[@]}" \
    -luser32 -o "$output/PoliceChiefOnline.asi"

x86_64-w64-mingw32-windres "$root/chief-collector/collector.rc" -I "$root/chief-collector" -O coff -o "$scratch/collector-icon.o"
x86_64-w64-mingw32-clang++ -std=c++20 -Wall -Wextra -O2 -static -municode -mwindows -Wl,--strip-all \
    "$root/chief-online-collector/main.cpp" "$scratch/collector-icon.o" \
    -lwinhttp -lshell32 -lole32 -luuid -luser32 -lgdi32 -o "$output/chief-online-collector.exe"
