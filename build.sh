#!/bin/sh
set -eu
cd "$(dirname "$0")"
. ./script/fetch.sh
mkdir -p build/.toolchain

# Use the same Spinel revision and runtime inputs as Wardite 1.5.0-rc2.
pin=2fd3bb6c2de760604359e48ec71d78b7be4b95f2
spinel="build/.toolchain/spinel-$pin"

fetch_wardite
if [ ! -d "$spinel" ]; then
  fetch_file "$spinel.tar.gz" b3f4a43a1f0a4591f43e558b125ff59508da02154c77951de5663efeefb6ed24 \
    "https://codeload.github.com/matz/spinel/tar.gz/$pin"
  (
    tmp=$(mktemp -d build/spinel.XXXXXXXX)
    trap 'rm -rf "$tmp"' EXIT
    tar -xzf "$spinel.tar.gz" --strip-components=1 -C "$tmp"
    mv "$tmp" "$spinel"
  )
fi
unpack_gem prism-1.9.0 "$spinel/vendor/prism" 7b530c6a9f92c24300014919c9dcbc055bf4cdf51ec30aed099b06cd6674ef85
unpack_gem rbs-4.0.1 "$spinel/vendor/rbs" e237fd49787fb265bf0f389f2f0f5788fdcdf1f49bb54b4f7952cea904162a07

# Keep the compiler from reporting the parent repository's Git revision.
printf '%.9s\nunreleased\n' "$pin" > "$spinel/.spinel-dist"
export GIT_CEILING_DIRECTORIES="$PWD/build"
export SPINEL_WORKERS=2
if [ "$(uname -s)" = Darwin ]; then
  export MACOSX_DEPLOYMENT_TARGET=13.0 CC=/usr/bin/clang
else
  export CC="${CC:-cc}"
fi

echo "Building Spinel and Wardite host (details in build/compile.log)" >&2
build_host() {
  make -C "$spinel" -j2 NO_CCACHE=1 bin/spinel lib/libspinel_rt.a \
    lib/libspinel_rt_mt.a packages/stringio/sp_stringio_mt.o &&
  "$spinel/bin/spinel" -I "$PWD/$wardite/lib" --strict-require \
    --cc="$CC" --jobs=2 --split-parts=6 -O2 host.rb -o build/wardite-unkernel
}
if ! build_host >build/compile.log 2>&1; then
  tail -n 25 build/compile.log >&2
  exit 1
fi
