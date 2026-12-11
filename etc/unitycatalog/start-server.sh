#!/bin/sh
# Starts the bundled Unity Catalog (uc=local) with UC_SERVER_CREDENTIAL_ENCRYPTION_KEY
# set. Since 0.8 the key encrypts the secret of the RustFS storage credential
# (s3_compatible_access_key) in Postgres, and UC refuses to store that
# credential without one. When .env leaves the key blank, use the one rustfs-init
# generated into etc/conf (the uc_conf volume): it then stays the same across
# `just down` / `just up` until `just down-volumes` / `just clean`.
set -eu

if [ -z "${UC_SERVER_CREDENTIAL_ENCRYPTION_KEY:-}" ]; then
  key_file=etc/conf/credential-encryption.key
  if [ ! -s "$key_file" ]; then
    echo "[start-server] $key_file is missing; rustfs-init writes it, so start the stack with 'just uc=local up'" >&2
    exit 1
  fi
  UC_SERVER_CREDENTIAL_ENCRYPTION_KEY="$(cat "$key_file")"
  export UC_SERVER_CREDENTIAL_ENCRYPTION_KEY
fi

exec ./bin/start-uc-server "$@"
