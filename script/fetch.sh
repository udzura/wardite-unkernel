# Source from build.sh, run or a spin consumer.
verify_sha256() {
  printf '%s  %s\n' "$1" "$2" | shasum -a 256 -c -s - || {
    echo "SHA-256 mismatch: $2" >&2
    return 1
  }
}

fetch_file() (
  set -eu
  dest=$1
  sha256=$2
  url=$3
  if [ -f "$dest" ]; then
    verify_sha256 "$sha256" "$dest"
    exit
  fi
  echo "Fetching $dest" >&2
  part=$(mktemp "$dest.XXXXXXXX")
  trap 'rm -f "$part"' EXIT
  curl -fsSL --retry 2 "$url" -o "$part"
  verify_sha256 "$sha256" "$part"
  mv "$part" "$dest"
)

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

# Pin the standalone build while spin.toml tracks Wardite main for memory_stats.
wardite_rev=0e1bb2747733450e75c115a02ae26d66fb14913b
# spin scans the project for .rbs sidecars. Keep downloaded sources,
# including the compiler's intentionally invalid test fixtures, out of it.
wardite=build/.toolchain/wardite-$wardite_rev
fetch_wardite() (
  set -eu
  mkdir -p build/.toolchain
  if [ -d "$wardite" ]; then exit; fi
  fetch_file "$wardite.tar.gz" 0bc8ae13e9748ef6e15a1680b0df73c9c28bd291685040708e3f11c47030a51e \
    "https://codeload.github.com/udzura/wardite/tar.gz/$wardite_rev"
  tmp=$(mktemp -d build/wardite.XXXXXXXX)
  trap 'rm -rf "$tmp"' EXIT
  tar -xzf "$wardite.tar.gz" --strip-components=1 -C "$tmp"
  mv "$tmp" "$wardite"
)

# Fetch the same verified inputs for the CLI and custom Host programs.
fetch_guest() (
  set -eu
  dir=$1
  guest=$2
  mkdir -p "$dir"
  release=https://github.com/pithings/unkernel/releases/download/v0.3.0-261211-8c60aa6
  fetch_file "$dir/unkernel.wasm" 462be42ae29e3b0797dbb49fd55bf1a092d8b7f31c4dcd781c42038edd52d61b "$release/unkernel.wasm"
  if [ "$guest" = alpine ]; then
    fetch_file "$dir/alpine.erofs" 562fe5903b78ff621cb06ba89c16a07a62eb951fbbad3a2873975a09541c28bc "$release/alpine.erofs"
  fi
)
