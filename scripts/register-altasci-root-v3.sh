#!/usr/bin/env bash
set +x
set -euo pipefail
umask 077

if [[ $# -ne 5 ]]; then
  printf 'Usage: %s BAO_HTTPS_ORIGIN MANAGEMENT_CA_PEM CLUSTER_ID ROOT_PEM PUBLIC_CDP_BASE\n' "$0" >&2
  exit 2
fi
address=${1%/}
management_ca=$2
cluster_id=$3
root_pem=$4
public_base=${5%/}
[[ "$address" =~ ^https://[^/]+$ && "$public_base" =~ ^https?://[^[:space:]]+$ ]]
[[ -s "$management_ca" && -s "$root_pem" ]]

pki=altasci-pqc-root-v3
transit=altasci-pqc-root-signing-v3
key=root-v3-key
issuer=root-v3
policy=altasci-pqc-root-v3-connector
connector="sys/external-keys/configs/$pki"
dest=$(dirname -- "$root_pem")
accessor_file="$dest/root-v3-connector.accessor"
state=$(mktemp -d)
trap 'rm -f -- "$state/admin.header" "$state/response" "$state/root.der" "$state/root.crl"; rmdir -- "$state"' EXIT
request=(curl -qfsS --noproxy '*' --connect-timeout 10 --max-time 30 --cacert "$management_ca")

openssl verify -check_ss_sig -CAfile "$root_pem" "$root_pem"
"${request[@]}" "$address/v1/sys/health" |
  jq -e --arg cluster "$cluster_id" '.version == "2.7.4" and .cluster_id == $cluster and .initialized and (.sealed | not)' >/dev/null

if [[ -e "$accessor_file" ]]; then
  printf 'Connector accessor already exists. Inspect the connector and PKI state before resuming.\n' >&2
  exit 1
fi
IFS= read -rs -p 'OpenBao admin token: ' token
printf '\n'
[[ -n "$token" && "$token" != *[[:space:]]* ]]
printf 'X-Vault-Token: %s\n' "$token" >"$state/admin.header"
unset token
request+=(--header "@$state/admin.header")

api() {
  local method=$1 path=$2
  local payload_options=()
  if [[ "$method" == POST ]]; then
    payload_options=(-H 'Content-Type: application/json' --data-binary @-)
  fi
  if ! "${request[@]}" -X "$method" "${payload_options[@]}" "$address/v1/$path"; then
    printf 'OpenBao request failed at %s %s\n' "$method" "$path" >&2
    return 1
  fi
}

api GET "sys/mounts/$pki/tune" | jq -e '.data.max_lease_ttl == 792000000' >/dev/null
api GET "$transit/keys/$key" | jq -e --arg key "$key" '
  .data | .name == $key and .type == "mldsa-87" and .latest_version == 1 and
    .exportable == false and .allow_plaintext_backup == false and .derived == false
' >/dev/null

for path in sys/external-keys/configs "$pki/issuers" "$pki/keys"; do
  status=$("${request[@]}" --no-fail -X LIST --output "$state/response" --write-out '%{http_code}' "$address/v1/$path")
  case "$status" in
    404) ;;
    200)
      if [[ "$path" == sys/external-keys/configs ]]; then
        jq -e --arg pki "$pki" '.data.keys | index($pki) == null' "$state/response"
      else
        jq -e '.data.keys | length == 0' "$state/response"
      fi >/dev/null || { printf 'Existing bootstrap objects at %s\n' "$path" >&2; exit 1; }
      ;;
    *) printf 'Unexpected HTTP %s listing %s\n' "$status" "$path" >&2; exit 1 ;;
  esac
done

cat <<EOF | jq -Rs '{policy:.}' | api POST "sys/policies/acl/$policy" >/dev/null
path "$transit/keys/$key" { capabilities = ["read"] }
path "$transit/export/public-key/$key" { capabilities = ["read"] }
path "$transit/export/public-key/$key/1" { capabilities = ["read"] }
path "$transit/sign/$key" { capabilities = ["update"] }
path "auth/token/renew-self" { capabilities = ["update"] }
EOF

jq -n --arg policy "$policy" '{policies:[$policy],no_default_policy:true,display_name:$policy,
  renewable:true,period:"720h",type:"service"}' |
  api POST auth/token/create-orphan >"$state/response"
accessor=$(jq -er '.auth.accessor' "$state/response")
printf '%s\n' "$accessor" >"$accessor_file"
unset accessor
jq -e '.auth | .renewable and .lease_duration == 2592000' "$state/response" >/dev/null
jq -erj '.auth.client_token' "$state/response" |
  jq -Rs --arg address "$address" --arg transit "$transit" --rawfile ca "$management_ca" \
    '{plugin:"transit",address:$address,mount_path:$transit,token:.,tls_ca_cert_bytes:$ca}' |
  api POST "$connector" >/dev/null
rm -f -- "$state/response"

jq -n --arg key "$key" '{name:$key,version:1,disable_prehashing:true}' |
  api POST "$connector/keys/$key" >/dev/null
printf '{}' | api POST "$connector/keys/$key/grants/$pki" >/dev/null
key_id=$(jq -n --arg ref "$pki:$key" --arg key "$key" '{external_key_ref:$ref,key_name:$key}' |
  api POST "$pki/keys/generate/kms" | jq -er '.data.key_id')
issuer_id=$(jq -n --rawfile pem "$root_pem" '{pem_bundle:$pem}' |
  api POST "$pki/issuers/import/cert" | jq -er --arg key_id "$key_id" '
    .data as $result | $result.imported_issuers[] | select($result.mapping[.] == $key_id)
  ')
[[ -n "$issuer_id" && "$issuer_id" != *$'\n'* ]]
jq -n --arg issuer "$issuer" '{issuer_name:$issuer,usage:"read-only,issuing-certificates,crl-signing"}' |
  api POST "$pki/issuer/$issuer_id" >/dev/null
jq -n --arg id "$key_id" '{default:$id}' | api POST "$pki/config/keys" >/dev/null
jq -n --arg id "$issuer_id" '{default:$id,default_follows_latest_issuer:false}' |
  api POST "$pki/config/issuers" >/dev/null
jq -n --arg base "$public_base" '{issuing_certificates:[($base+"/root-v3.der")],
  crl_distribution_points:[($base+"/root-v3.crl")]}' | api POST "$pki/config/urls" >/dev/null
printf '%s' '{"expiry":"720h","auto_rebuild":false,"ocsp_disable":true}' |
  api POST "$pki/config/crl" >/dev/null

api GET "$pki/config/issuers" | jq -e --arg id "$issuer_id" \
  '.data | .default == $id and .default_follows_latest_issuer == false' >/dev/null
api GET "$pki/issuer/$issuer" | jq -e --arg id "$issuer_id" --arg key_id "$key_id" \
  '.data | .issuer_id == $id and .key_id == $key_id and .revoked == false' >/dev/null
api GET "$pki/crl/rotate" | jq -e '.data.success == true' >/dev/null
api GET "$pki/issuer/$issuer/crl/der" >"$state/root.crl"
openssl crl -inform DER -in "$state/root.crl" -CAfile "$root_pem" -verify -noout -lastupdate -nextupdate
openssl x509 -in "$root_pem" -outform DER -out "$state/root.der"
install -m 0644 -- "$state/root.der" "$dest/root-v3.der"
install -m 0644 -- "$state/root.crl" "$dest/root-v3.crl"
printf 'Issuer %s %s\nPKI key ID %s\n' "$issuer" "$issuer_id" "$key_id"
sha256sum -- "$dest/root-v3.der" "$dest/root-v3.crl"
