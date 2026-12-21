# Invoked as root inside Alpine over kwtty. Read the wrapper from stdin.
set -eu
run=/run/wardite-xkb
cache=/var/cache/wardite-xkb
test -x /usr/bin/xkbcomp && test -d /usr/share/X11/xkb || {
  echo "install xkbcomp and xkeyboard-config in the guest first" >&2
  exit 1
}
mkdir -m 755 "$run"
if [ ! -e "$cache" ]; then mkdir -m 700 "$cache"; fi
[ ! -L "$cache" ] && [ -d "$cache" ] && [ "$(stat -c %u:%a "$cache")" = 0:700 ] || {
  echo "expected a private root-owned XKB cache" >&2
  exit 1
}
cat >"$run/wrapper"
chmod 755 "$run/wrapper"
touch "$run/compiler"
mount -o bind /usr/bin/xkbcomp "$run/compiler"
mount -o bind "$run/wrapper" /usr/bin/xkbcomp
