#!/usr/bin/env bash
set +x
set -euo pipefail
umask 077

if [[ $# -ne 4 ]]; then
  printf 'Usage: %s BAO_HTTPS_ORIGIN MANAGEMENT_CA_PEM CLUSTER_ID ROOT_PEM\n' "$0" >&2
  exit 2
fi
address=${1%/}
management_ca=$2
cluster_id=$3
root=$4
[[ "$address" =~ ^https://[^/]+$ && -s "$management_ca" && -s "$root" ]]
script_dir=$(cd -- "$(dirname -- "$0")" && pwd)
state=$(mktemp -d)
trap 'rm -f -- "$state"/*; rmdir -- "$state"' EXIT
request=(curl -qfsS --noproxy '*' --connect-timeout 8 --max-time 30 --cacert "$management_ca")
"${request[@]}" "$address/v1/sys/health" |
  jq -e --arg cluster "$cluster_id" '.version == "2.7.4" and .cluster_id == $cluster and .initialized and (.sealed | not)' >/dev/null
openssl verify -x509_strict -check_ss_sig -CAfile "$root" "$root" >/dev/null

IFS= read -rs -p 'OpenBao admin token: ' token
printf '\n'
[[ -n "$token" && "$token" != *[[:space:]]* ]]
printf 'X-Vault-Token: %s\n' "$token" >"$state/admin.header"
unset token
request+=(--header "@$state/admin.header")

for profile in https mtls-server mtls-client; do
  purpose=${profile%%-*}
  name="$purpose-v3"
  mount="altasci-pqc-$name"
  role="approved-$profile"
  issuer=$("${request[@]}" "$address/v1/$mount/issuer/default" | jq -er --arg name "$name" '
    .data | select(.issuer_name == $name and .revoked == false and (.key_id | length > 0)) | .issuer_id
  ')
  "${request[@]}" "$address/v1/$mount/issuer/$issuer/pem" -o "$state/issuer.pem"
  openssl verify -x509_strict -CAfile "$root" "$state/issuer.pem" >/dev/null
  python3 "$script_dir/prepare-altasci-tls-role.py" "$profile" --dynamic \
    --issuer "$issuer" --issuer-cert "$state/issuer.pem" >"$state/role.json"

  path="$address/v1/$mount/cel/roles/$role"
  status=$("${request[@]}" --no-fail -o "$state/response" -w '%{http_code}' "$path")
  case "$status" in
    404) "${request[@]}" -X POST -H 'Content-Type: application/json' --data-binary "@$state/role.json" "$path" >/dev/null ;;
    200)
      if jq -e --slurpfile generated "$state/role.json" '
        .data.cel_program == ($generated[0].cel_program | .variables |= map(
          if .name == "backdated" then .expression = "now - duration(\"60s\")" else . end
        ))
      ' "$state/response" >/dev/null; then
        "${request[@]}" -X POST -H 'Content-Type: application/json' --data-binary "@$state/role.json" "$path" >/dev/null
        printf 'Updated short TTL handling: %s\n' "$role"
      fi ;;
    *) printf 'Unexpected HTTP %s reading %s\n' "$status" "$role" >&2; exit 1 ;;
  esac
  "${request[@]}" "$path" |
    jq -e --slurpfile generated "$state/role.json" '.data.cel_program == $generated[0].cel_program' >/dev/null || {
    printf 'OpenBao role %s differs from the generated profile. Review before replacing it.\n' "$role" >&2
    exit 1
  }
  printf 'Role verified: %s/cel/sign/%s issuer %s\n' "$mount" "$role" "$issuer"
done
