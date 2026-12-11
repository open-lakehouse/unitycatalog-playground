#!/bin/sh
# Registers the bundled RustFS with Unity Catalog (uc=local) the way UC 0.8
# reaches S3-compatible storage:
#
#   storage credential  rustfs             s3_compatible_access_key: RustFS's
#                                          keys, a role ARN (which turns STS on)
#                                          and the STS endpoint to call
#   external location   rustfs_warehouse   s3://<bucket> on RustFS's S3
#                                          endpoint, path-style
#
# For every table under the location, UC calls STS AssumeRole on that endpoint
# and vends the resulting session, narrowed to the table's path by a session
# policy, together with the endpoint, region and addressing style. Spark (Delta
# via the UC connector, Iceberg via the REST catalog) and PyIceberg all receive
# it this way. The server uses the same credential and endpoint for its own S3
# IO: each new Iceberg table's first metadata.json, and storage cleanup after a
# managed DROP. Nothing here expires, so there is no credential to rotate.
#
# Runs on every `up`: an existing credential or location is updated to the
# current settings, which also re-encrypts the secret with the current key.
set -eu

server="${UC_SERVER:-http://unitycatalog:8080}"
endpoint="${RUSTFS_ENDPOINT:-http://rustfs:9000}"
# RustFS answers STS (AssumeRole) on its S3 port, so the STS endpoint is the S3
# endpoint. UC would default to the location's endpoint anyway; it is set
# explicitly so the credential shows where UC mints sessions.
sts_endpoint="${RUSTFS_STS_ENDPOINT:-$endpoint}"
# UC refuses to move an external location that is in use to another bucket, so
# changing UC_STORAGE_BUCKET needs a fresh stack (`just uc=local down-volumes`).
bucket="${UC_STORAGE_BUCKET:-uc-warehouse}"
credential=rustfs
location=rustfs_warehouse

log() {
  echo "[storage-init] $*"
}

# Prints a message and the CLI's output without Java stack frames, then exits.
fail() {
  log "$1" >&2
  printf '%s\n' "$2" | grep -v '^[[:space:]]*at ' >&2
  exit 1
}

# With auth on, act as the admin: bin/uc-admin-token signs a token with the
# server's key, read from etc/conf (the uc_conf volume, mounted read-only).
token=""
if [ "${UC_AUTHORIZATION:-disable}" = enable ]; then
  token="$(./bin/uc-admin-token 2>&1)" || fail "could not create an admin token:" "$token"
fi

uc() {
  if [ -n "$token" ]; then
    ./bin/uc "$@" --server "$server" --output json --auth_token "$token"
  else
    ./bin/uc "$@" --server "$server" --output json
  fi
}

# The CLI exits 0 when it rejects its arguments, printing help instead of JSON,
# so a call succeeded only if its JSON output names the entity.
names() {
  printf '%s\n' "$2" | grep -q "[{,]\"name\":\"$1\"[,}]"
}

# Compose starts this once the server accepts connections, which can be before
# its API answers. A CLI that can't start fails here too, so a timeout prints
# the last attempt's output.
log "waiting for Unity Catalog at $server"
attempt=0
until output="$(uc catalog list 2>&1)"; do
  attempt=$((attempt + 1))
  if [ "$attempt" -ge 60 ]; then
    fail "Unity Catalog did not become ready in time; the last attempt printed:" "$output"
  fi
  sleep 2
done

# Creates the entity when the server reports it missing and updates it when it
# exists. Any other answer stops the script with the CLI's output.
register() {
  entity=$1
  name=$2
  shift 2
  if output="$(uc "$entity" get --name "$name" 2>&1)" && names "$name" "$output"; then
    action=update
  elif printf '%s\n' "$output" | grep -q '"error_code":"NOT_FOUND"'; then
    action=create
  else
    fail "could not look up $entity $name:" "$output"
  fi
  log "${action%e}ing $entity $name"
  if ! output="$(uc "$entity" "$action" --name "$name" "$@" 2>&1)" || ! names "$name" "$output"; then
    fail "could not $action $entity $name:" "$output"
  fi
}

# RustFS ignores the role: its STS issues sessions with the key's own
# permissions, narrowed by the session policy UC sends with AssumeRole. The
# value only has to look like an ARN.
register credential "$credential" \
  --s3_access_key_id "${RUSTFS_ACCESS_KEY:-rustfsadmin}" \
  --s3_secret_access_key "${RUSTFS_SECRET_KEY:-rustfsadmin}" \
  --s3_role_arn arn:aws:iam::000000000000:role/unity-catalog \
  --s3_sts_endpoint "$sts_endpoint"

# Path-style: a virtual-hosted bucket address such as uc-warehouse.rustfs
# doesn't resolve on the compose network.
register external_location "$location" \
  --url "s3://$bucket" \
  --credential_name "$credential" \
  --endpoint "$endpoint" \
  --path_style_access true

log "UC vends RustFS STS sessions for s3://$bucket (S3 $endpoint path-style, STS $sts_endpoint)"
