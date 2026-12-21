# Shared by build.sh and run. All paths are relative to the repository root.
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

# Includes prepared Wasm table entries and the MIR dispatch optimizations.
wardite_rev=3f6ffac2ef8b09cec50d673ab83a4891f8850674
wardite=build/wardite-$wardite_rev
fetch_wardite() (
  set -eu
  if [ -d "$wardite" ]; then exit; fi
  fetch_file "$wardite.tar.gz" 90c6e81a6fb7b6f84584fe74943a699473eb8cceb8d470481931707e0769f3a4 \
    "https://codeload.github.com/udzura/wardite/tar.gz/$wardite_rev"
  tmp=$(mktemp -d build/wardite.XXXXXXXX)
  trap 'rm -rf "$tmp"' EXIT
  tar -xzf "$wardite.tar.gz" --strip-components=1 -C "$tmp"
  mv "$tmp" "$wardite"
)
