#!/bin/sh
set -eu
cd "$(dirname "$0")"
. ./script/fetch.sh
mkdir -p build

# Use the same Spinel revision and runtime inputs as Wardite 1.4.1.
pin=a6454297079f25e7d1d4d0d094ffdd45b3d9ac0b
spinel="build/spinel-$pin"
wardite=build/wardite-1.4.1

unpack_gem() (
  set -eu
  name=$1
  target=$2
  sha256=$3
  if [ -d "$target" ]; then exit; fi
  fetch_file "build/$name.gem" "$sha256" "https://rubygems.org/gems/$name.gem"
  tmp=$(mktemp -d build/gem.XXXXXXXX)
  trap 'rm -rf "$tmp"' EXIT
  tar -xOf "build/$name.gem" data.tar.gz | tar -xzf - -C "$tmp"
  mkdir -p "$(dirname "$target")"
  mv "$tmp" "$target"
)

unpack_gem wardite-1.4.1 "$wardite" 16094eca7fa5a26c1b47fde4d9c09645377a78cfef847d8f67da1b65faae9ead
if [ ! -d "$spinel" ]; then
  fetch_file "$spinel.tar.gz" e494cf1a6aac5aeeae7cfa758f7f0badc140f864396b11c3fd3b2b40cea4ce5f \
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
