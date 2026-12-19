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
