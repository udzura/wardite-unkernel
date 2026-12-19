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

wardite=build/wardite-1.4.1
fetch_wardite() {
  unpack_gem "${wardite##*/}" "$wardite" 16094eca7fa5a26c1b47fde4d9c09645377a78cfef847d8f67da1b65faae9ead
}
