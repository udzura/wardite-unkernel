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

# Includes the task lifecycle and host binding APIs in Wardite PRs 112–119.
wardite_rev=94e7f2dde0c4b030ab48be213e24b4dbdce54f52
wardite=build/wardite-$wardite_rev
fetch_wardite() (
  set -eu
  if [ -d "$wardite" ]; then exit; fi
  fetch_file "$wardite.tar.gz" d24aaeaf5a0f0dbf4482f0e8840894a59cf479b81525b809ae4965a670257554 \
    "https://codeload.github.com/udzura/wardite/tar.gz/$wardite_rev"
  tmp=$(mktemp -d build/wardite.XXXXXXXX)
  trap 'rm -rf "$tmp"' EXIT
  tar -xzf "$wardite.tar.gz" --strip-components=1 -C "$tmp"
  mv "$tmp" "$wardite"
)
