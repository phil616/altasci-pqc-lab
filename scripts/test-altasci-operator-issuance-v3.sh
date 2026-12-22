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
ca_dir=$4
published=${5%/}
root="$ca_dir/root-v3.pem"
[[ "$address" =~ ^https://[^/]+$ && "$published" =~ ^https?://[^[:space:]]+$ && -s "$management_ca" && -s "$root" ]]
work=$(mktemp -d)
request=(curl -qfsS --noproxy '*' --connect-timeout 8 --max-time 30)
bao=("${request[@]}" --cacert "$management_ca")
cleanup() {
  local user
  for user in https mtls; do
    if [[ -s "$work/$user.header" ]]; then
      "${bao[@]}" --header "@$work/$user.header" -X POST "$address/v1/auth/token/revoke-self" >/dev/null || true
    fi
  done
  rm -f -- "$work"/*
  rmdir -- "$work"
}
trap cleanup EXIT

"${bao[@]}" "$address/v1/sys/health" |
  jq -e --arg cluster "$cluster_id" '.version == "2.7.4" and .cluster_id == $cluster and .initialized and (.sealed | not)' >/dev/null

for user in https mtls; do
  mount="altasci-pqc-$user-v3"
  username="pki-$user-operator"
  policy="altasci-pqc-$user-operator-v3"
  IFS= read -rs -p "OpenBao password for $username: " password
  printf '\n'
  token=$(printf '%s' "$password" | jq -Rs '{password:.}' |
    "${bao[@]}" -H 'Content-Type: application/json' --data-binary @- "$address/v1/auth/altasci-pqc-ops-v3/login/$username" |
    jq -er --arg policy "$policy" '.auth | select((.policies | sort) == ([$policy,"default"] | sort)) | .client_token') || {
    printf 'Login or expected policy check failed for %s\n' "$username" >&2
    exit 1
  }
  unset password
  [[ -n "$token" && "$token" != *[[:space:]]* ]]
  printf 'X-Vault-Token: %s\n' "$token" >"$work/$user.header"
  unset token

  if [[ "$user" == https ]]; then
    own_roles='["approved-https"]'
    cross_sign='altasci-pqc-mtls-v3/cel/sign/approved-mtls-server'
  else
    own_roles='["approved-mtls-server","approved-mtls-client"]'
    cross_sign='altasci-pqc-https-v3/cel/sign/approved-https'
  fi
  expected=$(jq -n --arg mount "$mount" --arg cross "$cross_sign" --argjson roles "$own_roles" '
    {($cross):["deny"],
     "altasci-pqc-root-v3/issuer/root-v3/sign-intermediate":["deny"],
     "altasci-pqc-root-signing-v3/sign/root-v3-key":["deny"],
     "altasci-pqc-general-v3/cel/sign/approved-general":["deny"],
     ($mount+"/revoke"):["update"], ($mount+"/crl/rotate"):["read"],
     ($mount+"/certs"):["list"], ($mount+"/keys/generate/internal"):["deny"]}
      + ($roles | map({key:($mount+"/cel/sign/"+.), value:["update"]}) | from_entries)
      + ($roles | map({key:($mount+"/cel/roles/"+.), value:["read"]}) | from_entries)
  ')
  jq -n --argjson expected "$expected" '{paths:($expected|keys)}' |
    "${bao[@]}" --header "@$work/$user.header" -H 'Content-Type: application/json' --data-binary @- \
      "$address/v1/sys/capabilities-self" |
    jq -e --argjson expected "$expected" '.data == $expected' >/dev/null || {
      printf 'Effective OpenBao capabilities differ from the expected scope for %s\n' "$username" >&2
      exit 1
    }
  printf 'Operator scope verified: %s\n' "$username"
done

for name in root-v3 https-v3 mtls-v3; do
  "${request[@]}" "$published/$name.crl" -o "$work/$name.der"
  openssl crl -inform DER -in "$work/$name.der" -out "$work/$name.pem"
done
for user in https mtls; do
  issuer="$ca_dir/intermediates-v3/$user-v3.pem"
  cat "$work/$user-v3.pem" "$work/root-v3.pem" >"$work/$user-crls.pem"
  openssl verify -x509_strict -CAfile "$root" -CRLfile "$work/root-v3.pem" -crl_check "$issuer" >/dev/null
  verification=$(openssl crl -in "$work/$user-v3.pem" -CAfile "$issuer" -verify -noout 2>&1)
  [[ "$verification" == 'verify OK' ]]
done

probe_home="$HOME/.local/state/altasci-pqc/v3-probes"
mkdir -p -- "$probe_home"
destination=$(mktemp -d "$probe_home/run.XXXXXXXX")
printf 'Probe files saved in %s\n' "$destination"

for profile in https mtls-server mtls-client; do
  user=${profile%%-*}
  mount="altasci-pqc-$user-v3"
  issuer="$ca_dir/intermediates-v3/$user-v3.pem"
  case "$profile" in
    https) identity=pqc-test.altasci.com; san="DNS:$identity"; check=( -purpose sslserver -verify_hostname "$identity" ) ;;
    mtls-server) identity=mtls-test.altasci.com; san="DNS:$identity"; check=( -purpose sslserver -verify_hostname "$identity" ) ;;
    mtls-client) san=URI:spiffe://altasci.com/test/pqc-v3-client; check=( -purpose sslclient ) ;;
  esac
  output="$destination/$profile"
  openssl req -new -newkey ML-DSA-87 -noenc -keyout "$output.key" -out "$output.csr" \
    -subj '/O=AltasCI Inc' -addext "subjectAltName=$san" >/dev/null 2>&1
  jq -n --rawfile csr "$output.csr" '{csr:$csr,ttl:"24h"}' |
    "${bao[@]}" --header "@$work/$user.header" -H 'Content-Type: application/json' --data-binary @- \
      "$address/v1/$mount/cel/sign/approved-$profile" >"$output.response.json"
  jq -er .data.certificate "$output.response.json" >"$output.pem"
  cmp <(openssl req -in "$output.csr" -noout -pubkey) <(openssl x509 -in "$output.pem" -noout -pubkey)
  openssl verify -x509_strict "${check[@]}" -CAfile "$root" -untrusted "$issuer" \
    -CRLfile "$work/$user-crls.pem" -crl_check_all "$output.pem"
  openssl x509 -in "$output.pem" -noout -ext subjectAltName | grep -F -- "$san"
  cat "$output.pem" "$issuer" >"$output.chain.pem"
  jq -e --arg profile "$profile" '.data | select(.expiration-.not_before==86400) |
    {profile:$profile,serial_number,not_before,expiration}' "$output.response.json"
done
