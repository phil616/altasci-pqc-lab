#!/usr/bin/env bash
set +x
set -euo pipefail
umask 077

if [[ $# -ne 5 ]]; then
  printf 'Usage: %s BAO_HTTPS_ORIGIN MANAGEMENT_CA_PEM CLUSTER_ID ROOT_ARTIFACT_DIR PUBLIC_BASE\n' "$0" >&2
  exit 2
fi
address=${1%/}
management_ca=$2
cluster_id=$3
root_dir=$4
public_base=${5%/}
[[ "$address" =~ ^https://[^/]+$ && "$public_base" =~ ^https?://[^[:space:]]+$ ]]
root="$root_dir/root-v3.pem"
root_der="$root_dir/root-v3.der"
root_crl="$root_dir/root-v3.crl"
key_record="$root_dir/root-v3-transit-public.json"
go_bin=${ALTASCI_GO:-$HOME/.local/share/openbao-pqc-tools/go/bin/go}
script_dir=$(cd -- "$(dirname -- "$0")" && pwd)
[[ -x "$go_bin" && -s "$management_ca" && -s "$root" && -s "$root_der" && -s "$root_crl" && -s "$key_record" ]]
dest="$root_dir/intermediates-v3"
mkdir -p -- "$dest"
state=$(mktemp -d)
trap 'rm -f -- "$state"/*; rmdir -- "$state"' EXIT
exec 9<"$dest"
flock -n 9 || { printf 'Another intermediate CA registration is running.\n' >&2; exit 1; }
request=(curl -qfsS --noproxy '*' --connect-timeout 8 --max-time 30)

for file in root-v3.der root-v3.crl; do
  status=$("${request[@]}" --output "$state/$file" --write-out '%{http_code}' "$public_base/$file")
  if [[ "$status" != 200 ]] || ! cmp "$state/$file" "$root_dir/$file"; then
    printf 'Published root file does not match the approved local copy: %s\n' "$file" >&2
    exit 1
  fi
done
openssl verify -x509_strict -check_ss_sig -CAfile "$root" "$root"
cmp "$root_der" <(openssl x509 -in "$root" -outform DER)
"${request[@]}" --cacert "$management_ca" "$address/v1/sys/health" |
  jq -e --arg cluster "$cluster_id" '.version == "2.7.4" and .cluster_id == $cluster and .initialized and (.sealed | not)' >/dev/null

IFS= read -rs -p 'OpenBao admin token: ' token
printf '\n'
[[ -n "$token" && "$token" != *[[:space:]]* ]]
printf 'X-Vault-Token: %s\n' "$token" >"$state/admin.header"
request+=(--cacert "$management_ca" --header "@$state/admin.header")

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

mounts=$(api GET sys/mounts)
for usage in mtls https general; do
  mount="altasci-pqc-$usage-v3"
  jq -e --arg path "$mount/" '.data[$path] | .type == "pki" and .config.max_lease_ttl == 324000000' <<<"$mounts" >/dev/null || {
    printf 'Expected a PKI mount with max_lease_ttl=90000h at %s\n' "$mount" >&2
    exit 1
  }
done

for item in 'mtls:mTLS' 'https:HTTPS' 'general:General'; do
  usage=${item%:*}
  name="$usage-v3"
  mount="altasci-pqc-$name"
  key="$name-key"
  cn="AltasCI-PQC ${item#*:} Issuing CA v3"
  cert="$dest/$name.pem"
  printf 'Preparing %s\n' "$name"

  if [[ ! -e "$cert" ]]; then
    status=$("${request[@]}" --no-fail -X LIST -o "$state/issuers.json" -w '%{http_code}' "$address/v1/$mount/issuers")
    case "$status" in
      404) ;;
      200) jq -e '.data.keys | length == 0' "$state/issuers.json" >/dev/null || {
        printf 'Issuer exists at %s. Recover its certificate before resuming.\n' "$mount" >&2
        exit 1
      } ;;
      *) printf 'Unexpected HTTP %s listing %s issuers\n' "$status" "$mount" >&2; exit 1 ;;
    esac
  fi

  status=$("${request[@]}" --no-fail -X LIST -o "$state/keys.json" -w '%{http_code}' "$address/v1/$mount/keys")
  case "$status" in
    404)
      jq -n --arg key "$key" '{key_name:$key,key_type:"mldsa",key_bits:87}' |
        api POST "$mount/keys/generate/internal" >/dev/null ;;
    200)
      jq -e '.data.keys | length == 1' "$state/keys.json" >/dev/null || {
        printf 'Unexpected key count at %s\n' "$mount" >&2
        exit 1
      } ;;
    *) printf 'Unexpected HTTP %s listing %s keys\n' "$status" "$mount" >&2; exit 1 ;;
  esac
  key_id=$(api GET "$mount/key/$key" | jq -er --arg key "$key" \
    '.data | select(.key_name == $key and .key_type == "mldsa") | .key_id')

  jq -n --arg key "$key_id" --arg cn "$cn" '{key_ref:$key,common_name:$cn,organization:"AltasCI Inc",exclude_cn_from_sans:true}' |
    api POST "$mount/intermediate/generate/existing" |
    jq -er --arg key "$key_id" '.data | select(.key_id == $key) | .csr' >"$state/request.csr"
  openssl req -in "$state/request.csr" -verify -noout
  if [[ ! -e "$cert" ]]; then
    printf '%s\n' "$token" | "$go_bin" run "$script_dir/sign-altasci-root.go" \
      -addr "$address" -ca-file "$management_ca" -key-record "$key_record" \
      -transit-mount altasci-pqc-root-signing-v3 -transit-key root-v3-key \
      -issuer-cert "$root" -csr "$state/request.csr" -publication-base "$public_base" \
      -common-name "$cn" -years 10 >"$state/new.pem"
  else
    cp -- "$cert" "$state/new.pem"
  fi
  cmp <(openssl req -in "$state/request.csr" -pubkey -noout) <(openssl x509 -in "$state/new.pem" -pubkey -noout)
  openssl verify -x509_strict -CAfile "$root" -CRLfile "$state/root-v3.crl" -crl_check "$state/new.pem"
  start=$(openssl x509 -in "$state/new.pem" -noout -dateopt iso_8601 -startdate)
  end=$(openssl x509 -in "$state/new.pem" -noout -dateopt iso_8601 -enddate)
  [[ "${end#*=}" == "$(date -u -d "${start#*=} + 10 years" '+%F %TZ')" ]]
  openssl x509 -in "$state/new.pem" -noout -ext basicConstraints | grep -F 'CA:TRUE, pathlen:0' >/dev/null
  openssl x509 -in "$state/new.pem" -noout -ext authorityInfoAccess | grep -F "URI:$public_base/root-v3.der" >/dev/null
  openssl x509 -in "$state/new.pem" -noout -ext crlDistributionPoints | grep -F "URI:$public_base/root-v3.crl" >/dev/null
  if [[ ! -e "$cert" ]]; then install -m 0644 -- "$state/new.pem" "$cert"; fi
  install -m 0644 -- "$state/request.csr" "$dest/$name.csr"

  cat "$cert" "$root" >"$state/chain.pem"
  jq -n --rawfile pem "$state/chain.pem" '{certificate:$pem}' |
    api POST "$mount/intermediate/set-signed" >"$state/import.json"
  issuer_id=$(jq -er --arg key "$key_id" '.data.mapping | to_entries[] | select(.value == $key) | .key' "$state/import.json")
  [[ -n "$issuer_id" && "$issuer_id" != *$'\n'* ]]
  jq -n --arg name "$name" '{issuer_name:$name,usage:"read-only,issuing-certificates,crl-signing",leaf_not_after_behavior:"err"}' |
    api POST "$mount/issuer/$issuer_id" >/dev/null
  jq -n --arg id "$key_id" '{default:$id}' | api POST "$mount/config/keys" >/dev/null
  jq -n --arg id "$issuer_id" '{default:$id,default_follows_latest_issuer:false}' |
    api POST "$mount/config/issuers" >/dev/null
  jq -n --arg url "$public_base/$name" '{issuing_certificates:[($url+".der")],crl_distribution_points:[($url+".crl")]}' |
    api POST "$mount/config/urls" >/dev/null
  printf '%s' '{"expiry":"168h","auto_rebuild":true,"auto_rebuild_grace_period":"24h","ocsp_disable":true}' |
    api POST "$mount/config/crl" >/dev/null

  api GET "$mount/config/issuers" | jq -e --arg id "$issuer_id" \
    '.data | .default == $id and .default_follows_latest_issuer == false' >/dev/null
  api GET "$mount/issuer/$name" | jq -e --arg id "$issuer_id" --arg key "$key_id" \
    '.data | .issuer_id == $id and .key_id == $key and .leaf_not_after_behavior == "err" and .revoked == false' >/dev/null
  api GET "$mount/issuer/$name/der" >"$state/issuer.der"
  cmp "$state/issuer.der" <(openssl x509 -in "$cert" -outform DER)
  api GET "$mount/crl/rotate" | jq -e '.data.success == true' >/dev/null
  api GET "$mount/issuer/$name/crl/der" >"$state/issuer.crl"
  if ! verification=$(openssl crl -inform DER -in "$state/issuer.crl" -CAfile "$cert" -verify -noout 2>&1) ||
    [[ "$verification" != 'verify OK' ]]; then
    printf 'CRL signature check failed for %s: %s\n' "$name" "$verification" >&2
    exit 1
  fi
  printf '%s\n' "$verification"
  openssl crl -inform DER -in "$state/issuer.crl" -noout -lastupdate -nextupdate
  install -m 0644 -- "$state/issuer.der" "$dest/$name.der"
  install -m 0644 -- "$state/issuer.crl" "$dest/$name.crl"
  printf 'Issuer %s %s; PKI key %s\n%s\n%s\n' "$name" "$issuer_id" "$key_id" "$start" "$end"
  sha256sum -- "$dest/$name.der" "$dest/$name.crl"
done
unset token
