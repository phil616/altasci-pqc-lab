#!/usr/bin/env bash
set +x
set -euo pipefail
umask 077

if [[ $# -ne 4 || ( $4 != policies-only && $4 != userpass ) ]]; then
  printf 'Usage: %s BAO_HTTPS_ORIGIN MANAGEMENT_CA_PEM CLUSTER_ID {policies-only|userpass}\n' "$0" >&2
  exit 2
fi
address=${1%/}
management_ca=$2
cluster_id=$3
mode=$4
auth_mount=altasci-pqc-ops-v3
[[ "$address" =~ ^https://[^/]+$ && -s "$management_ca" ]]
state=$(mktemp -d)
trap 'rm -f -- "$state/admin.header" "$state/response"; rmdir -- "$state"' EXIT
request=(curl -qfsS --noproxy '*' --connect-timeout 8 --max-time 30 --cacert "$management_ca")
"${request[@]}" "$address/v1/sys/health" |
  jq -e --arg cluster "$cluster_id" '.version == "2.7.4" and .cluster_id == $cluster and .initialized and (.sealed | not)' >/dev/null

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

for purpose in mtls https general; do
  mount="altasci-pqc-$purpose-v3"
  api GET "$mount/issuer/default" | jq -e --arg name "$purpose-v3" '
    .data | .issuer_name == $name and (.key_id | length > 0) and .revoked == false
  ' >/dev/null
done

for purpose in mtls https general; do
  mount="altasci-pqc-$purpose-v3"
  policy="altasci-pqc-$purpose-operator-v3"
  hcl=$(cat <<EOF
path "$mount/cel/sign/approved-*" { capabilities = ["update"] }
path "$mount/cel/roles" { capabilities = ["list"] }
path "$mount/cel/roles/approved-*" { capabilities = ["read"] }
path "$mount/issuer/+" { capabilities = ["read"] }
path "$mount/certs" { capabilities = ["list"] }
path "$mount/cert/+" { capabilities = ["read"] }
path "$mount/revoke" {
  capabilities = ["update"]
  required_parameters = ["serial_number"]
  allowed_parameters = { "serial_number" = [] }
}
path "$mount/crl/rotate" { capabilities = ["read"] }
EOF
)
  path="sys/policies/acl/$policy"
  status=$("${request[@]}" --no-fail -o "$state/response" -w '%{http_code}' "$address/v1/$path")
  case "$status" in
    404) jq -n --arg hcl "$hcl" '{policy:$hcl}' | api POST "$path" >/dev/null ;;
    200) ;;
    *) printf 'Unexpected HTTP %s reading %s\n' "$status" "$path" >&2; exit 1 ;;
  esac
  api GET "$path" | jq -e --arg hcl "$hcl" '.data.policy == $hcl' >/dev/null || {
    printf 'Existing policy %s differs from the approved policy. Review before replacing it.\n' "$policy" >&2
    exit 1
  }
  printf 'ACL verified: %s\n' "$policy"
done

if [[ "$mode" == policies-only ]]; then exit 0; fi
auths=$(api GET sys/auth)
if ! jq -e --arg path "$auth_mount/" '.data[$path] != null' <<<"$auths" >/dev/null; then
  printf '%s' '{"type":"userpass","description":"AltasCI-PQC v3 CA operators"}' |
    api POST "sys/auth/$auth_mount" >/dev/null
fi
api GET sys/auth | jq -e --arg path "$auth_mount/" '.data[$path].type == "userpass"' >/dev/null

for purpose in mtls https general; do
  user="pki-$purpose-operator"
  policy="altasci-pqc-$purpose-operator-v3"
  path="auth/$auth_mount/users/$user"
  status=$("${request[@]}" --no-fail -o "$state/response" -w '%{http_code}' "$address/v1/$path")
  case "$status" in
    404)
      IFS= read -rs -p "Password for $user: " password
      printf '\n'
      IFS= read -rs -p "Confirm password for $user: " confirmation
      printf '\n'
      if [[ -z "$password" || "$password" != "$confirmation" ]]; then
        printf 'Passwords do not match or are empty for %s\n' "$user" >&2
        exit 1
      fi
      printf '%s' "$password" | jq -Rs --arg policy "$policy" \
        '{password:.,token_policies:[$policy],token_ttl:"1h",token_max_ttl:"8h",token_type:"service"}' |
        api POST "$path" >/dev/null
      unset password confirmation ;;
    200) ;;
    *) printf 'Unexpected HTTP %s reading %s\n' "$status" "$path" >&2; exit 1 ;;
  esac
  api GET "$path" | jq -e --arg policy "$policy" '
    .data | .token_policies == [$policy] and .token_ttl == 3600 and .token_max_ttl == 28800 and .token_type == "service"
  ' >/dev/null || { printf 'Existing account %s needs a policy or TTL review.\n' "$user" >&2; exit 1; }
  printf 'Account verified: %s (%s)\n' "$user" "$policy"
done
printf 'OpenBao userpass mount: %s\n' "$auth_mount"
