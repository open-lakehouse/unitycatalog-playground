#!/bin/sh
# Bootstraps the RustFS object store for the bundled local Unity Catalog
# (uc=local) and renders UC's configuration.
#
#   1. wait for the RustFS S3 API to answer
#   2. create the UC storage bucket if it does not exist
#   3. render etc/conf into the shared `uc_conf` volume, setting the bucket,
#      region and server.authorization mode in server.properties
#   4. generate the credential encryption key, once (kept until the uc_conf
#      volume is deleted by `just down-volumes` / `just clean`)
#
# No storage credentials are configured here. Since 0.8, Unity Catalog reaches
# S3-compatible storage through an s3_compatible_access_key storage credential
# and an external location with an endpoint, which storage-init registers once
# the server is up (etc/unitycatalog/storage-init.sh). The server then calls
# STS AssumeRole on RustFS for every vend, so nothing set up here expires.
# (Before 0.8 this script minted a 12-hour STS token into server.properties,
# because UC had no custom-endpoint support; that is what `rotate-creds` used
# to refresh.)
set -eu

ENDPOINT="${RUSTFS_ENDPOINT:-http://rustfs:9000}"
BUCKET="${UC_STORAGE_BUCKET:-uc-warehouse}"
REGION="${S3_REGION:-us-east-1}"
# server.authorization for UC (`just uc=local auth=enable|disable set-auth`).
AUTHORIZATION="${UC_AUTHORIZATION:-disable}"
# The server image's user and group (uid 100, gid 101).
UC_OWNER=100:101
KEY_FILE=/conf/credential-encryption.key

log() { echo "[rustfs-init] $*"; }

case "$AUTHORIZATION" in
  enable|disable) ;;
  *)
    log "ERROR: UC_AUTHORIZATION must be 'enable' or 'disable', got '${AUTHORIZATION}'" >&2
    exit 1
    ;;
esac

# Sign the bucket calls with the RustFS root key.
export AWS_ACCESS_KEY_ID="${RUSTFS_ACCESS_KEY:-rustfsadmin}"
export AWS_SECRET_ACCESS_KEY="${RUSTFS_SECRET_KEY:-rustfsadmin}"
export AWS_DEFAULT_REGION="$REGION"

log "waiting for RustFS at ${ENDPOINT} ..."
i=0
until aws --endpoint-url "$ENDPOINT" s3api list-buckets >/dev/null 2>&1; do
  i=$((i + 1))
  if [ "$i" -ge 60 ]; then
    log "ERROR: RustFS did not become ready in time" >&2
    exit 1
  fi
  sleep 2
done
log "RustFS is up."

if aws --endpoint-url "$ENDPOINT" s3api head-bucket --bucket "$BUCKET" >/dev/null 2>&1; then
  log "bucket s3://${BUCKET} already exists."
else
  log "creating bucket s3://${BUCKET} ..."
  aws --endpoint-url "$ENDPOINT" s3api create-bucket --bucket "$BUCKET" >/dev/null
fi

log "rendering UC config into /conf ..."
# Each file is written beside its final name and renamed into place, so a
# server started alongside this never reads a half-written file. hibernate and
# log4j2 are copied as-is; server.properties gets the bucket, region and auth mode.
rm -f /conf/.*.properties.tmp
for f in /templates/*.properties; do
  bn="$(basename "$f")"
  if [ "$bn" = "server.properties" ]; then
    sed \
      -e "s|@S3_BUCKET@|${BUCKET}|g" \
      -e "s|@S3_REGION@|${REGION}|g" \
      -e "s|^server\.authorization=.*|server.authorization=${AUTHORIZATION}|" \
      "$f" > "/conf/.$bn.tmp"
  else
    cp -f "$f" "/conf/.$bn.tmp"
  fi
done
for f in /templates/*.properties; do
  bn="$(basename "$f")"
  mv -f "/conf/.$bn.tmp" "/conf/$bn"
done

# The key that encrypts the RustFS storage credential's secret in Postgres,
# used when .env leaves UC_SERVER_CREDENTIAL_ENCRYPTION_KEY blank
# (etc/unitycatalog/start-server.sh). Generated once: secrets stored with a key
# can't be read after it changes. Written beside its name and renamed, so an
# interrupted run can't leave a partial key that this check would then keep.
if [ ! -s "$KEY_FILE" ]; then
  log "generating the credential encryption key ..."
  (umask 077 && head -c 32 /dev/urandom | base64 > "$KEY_FILE.tmp")
  mv -f "$KEY_FILE.tmp" "$KEY_FILE"
fi
chmod 600 "$KEY_FILE"

# This container runs as root; the server runs as uid 100 and writes its token
# signing key here on first start, so the volume must be its own.
chown -R "$UC_OWNER" /conf
chmod u+rwx /conf

log "done. UC storage-root -> s3://${BUCKET}, server.authorization=${AUTHORIZATION}"
