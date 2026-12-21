# Run inside Alpine over kwtty. Both bind mounts disappear at shutdown.
set -eu
server=/usr/bin/Xorg
run=/run/wardite-cursor
if ! test -x "$server" || ! "$server" -help 2>&1 | grep -q '^-nocursor[[:space:]]'; then
  echo "need an Xorg server supporting -nocursor at $server" >&2
  exit 1
fi
mkdir -m 755 "$run"
touch "$run/Xorg"
mount -o bind "$server" "$run/Xorg"
cat >"$run/wrapper" <<'WRAPPER'
#!/bin/sh
exec /run/wardite-cursor/Xorg -nocursor "$@"
WRAPPER
chmod 755 "$run/wrapper"
mount -o bind "$run/wrapper" "$server"
