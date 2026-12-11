#!/usr/bin/env bash
# claim-unowned.sh — make `admin` the owner of every UC object that has none.
#
# Objects created while server.authorization=disable get no owner and no
# grants. Once auth is enabled nobody, not even the admin (metastore OWNER), may
# read or write their data: UC still answers metadata requests, but refuses to
# vend storage credentials (403 from the Delta credentials API; Iceberg
# loadTable returns the metadata without credentials). UC 0.8 lets the
# metastore owner transfer ownership, so this walks the metastore and sets
# owner=admin on every ownerless storage credential, external location,
# catalog, schema, table (including views and metric views), volume and
# registered model. Functions have no update API and are left alone.
#
# Idempotent: objects that already have an owner are not touched. A request
# that fails (a listing or an ownership change) is reported, the rest of the
# walk carries on, and the script exits 1; re-run it once the cause is fixed.
# Grant other users access afterwards with `just uc=local grant ...`.
#
# Usage:  just uc=local claim-unowned     (or: scripts/claim-unowned.sh)
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/_uc_lib.sh
source "$HERE/_uc_lib.sh"

uc_require_tools jq curl docker
uc_require_container

ADMIN_TOKEN="$(uc_admin_token)"
[[ -n "$ADMIN_TOKEN" ]] || { echo "ERROR: no admin token from the $UC_CONTAINER container" >&2; exit 1; }

code="$(curl -sS -m 15 -o /dev/null -w '%{http_code}' "$uc_base/catalogs" || true)"
if [[ "$code" != "401" ]]; then
  echo "Unauthenticated /catalogs returned HTTP $code, not 401: auth looks disabled, and ownership" >&2
  echo "only matters with auth on. Enable it first: just uc=local auth=enable set-auth" >&2
  exit 1
fi

acurl() { curl -fsS -m 30 -H "Authorization: Bearer $ADMIN_TOKEN" "$@"; }
uri() { jq -rn --arg v "$1" '$v|@uri'; }

# list <path-with-query> <json-key>: every item of a paginated list, one JSON
# object per line. Returns non-zero if a request fails, after printing the
# items of the pages that arrived.
list() {
  local path="$1" key="$2" sep page_token="" page
  case "$path" in *\?*) sep="&" ;; *) sep="?" ;; esac
  while :; do
    page="$(acurl "$uc_base/$path${page_token:+${sep}page_token=$(uri "$page_token")}")" || return 1
    printf '%s' "$page" | jq -c --arg k "$key" '.[$k][]?' || return 1
    page_token="$(printf '%s' "$page" | jq -r '.next_page_token // empty')" || return 1
    [[ -n "$page_token" ]] || break
  done
}

claimed=0
failed=0
# Filled by fetch.
credentials="" locations="" catalogs="" schemas="" tables="" volumes="" models=""

# fetch <var> <path-with-query> <json-key>: store a listing in <var>. The loops
# below read from these variables, not from `< <(list ...)`, whose failure
# would never reach this shell. A failed listing is reported and counted; the
# items that did arrive are still processed.
fetch() {
  local out
  if ! out="$(list "$2" "$3")"; then
    echo "  ERROR: could not list $2" >&2
    failed=$((failed + 1))
  fi
  printf -v "$1" '%s' "$out"
}

# claim <kind> <name> <owner> <api path>
claim() {
  local kind="$1" name="$2" owner="$3" api="$4" tmp status
  [[ -z "$owner" ]] || return 0
  tmp="$(mktemp)"
  # No -f here, so UC's error body lands in $tmp for the report below.
  status="$(curl -sS -m 30 -o "$tmp" -w '%{http_code}' -X PATCH "$uc_base/$api" \
    -H "Authorization: Bearer $ADMIN_TOKEN" -H 'Content-Type: application/json' \
    -d '{"owner":"admin"}' 2>/dev/null || true)"
  if [[ "$status" == 2* ]]; then
    echo "  $kind $name -> owner admin"
    claimed=$((claimed + 1))
  else
    echo "  ERROR: could not claim $kind $name (HTTP ${status:-?}):" >&2
    cat "$tmp" >&2; echo >&2
    failed=$((failed + 1))
  fi
  rm -f "$tmp"
}

owner_of() { printf '%s' "$1" | jq -r '.owner // empty'; }

echo "== storage credentials and external locations =="
fetch credentials credentials credentials
while read -r c; do
  [[ -n "$c" ]] || continue
  n="$(printf '%s' "$c" | jq -r .name)"
  claim credential "$n" "$(owner_of "$c")" "credentials/$(uri "$n")"
done <<<"$credentials"
fetch locations external-locations external_locations
while read -r l; do
  [[ -n "$l" ]] || continue
  n="$(printf '%s' "$l" | jq -r .name)"
  claim "external location" "$n" "$(owner_of "$l")" "external-locations/$(uri "$n")"
done <<<"$locations"

echo "== catalogs, schemas, tables, volumes, models =="
fetch catalogs catalogs catalogs
while read -r cat; do
  [[ -n "$cat" ]] || continue
  c="$(printf '%s' "$cat" | jq -r .name)"
  claim catalog "$c" "$(owner_of "$cat")" "catalogs/$(uri "$c")"
  fetch schemas "schemas?catalog_name=$(uri "$c")" schemas
  while read -r sch; do
    [[ -n "$sch" ]] || continue
    s="$(printf '%s' "$sch" | jq -r .name)"
    claim schema "$c.$s" "$(owner_of "$sch")" "schemas/$(uri "$c.$s")"
    q="catalog_name=$(uri "$c")&schema_name=$(uri "$s")"
    fetch tables "tables?$q" tables
    while read -r t; do
      [[ -n "$t" ]] || continue
      n="$c.$s.$(printf '%s' "$t" | jq -r .name)"
      claim "$(printf '%s' "$t" | jq -r '.table_type // "TABLE"' | tr 'A-Z_' 'a-z ')" "$n" "$(owner_of "$t")" "tables/$(uri "$n")"
    done <<<"$tables"
    fetch volumes "volumes?$q" volumes
    while read -r v; do
      [[ -n "$v" ]] || continue
      n="$c.$s.$(printf '%s' "$v" | jq -r .name)"
      claim volume "$n" "$(owner_of "$v")" "volumes/$(uri "$n")"
    done <<<"$volumes"
    fetch models "models?$q" registered_models
    while read -r m; do
      [[ -n "$m" ]] || continue
      n="$c.$s.$(printf '%s' "$m" | jq -r .name)"
      claim "registered model" "$n" "$(owner_of "$m")" "models/$(uri "$n")"
    done <<<"$models"
  done <<<"$schemas"
done <<<"$catalogs"

echo "Claimed $claimed ownerless object(s) for admin."
if (( failed > 0 )); then
  echo "ERROR: $failed request(s) failed, see above. Re-running is safe: objects that have an owner are skipped." >&2
  exit 1
fi
