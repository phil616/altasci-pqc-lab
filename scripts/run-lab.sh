#!/usr/bin/env bash
set -euo pipefail
umask 077

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
bao=${BAO_BIN:-$HOME/.local/share/openbao-pqc-tools/bao-2.7.4}
go_bin=${GO_BIN:-go}
root_addr=https://127.0.0.1:18200
online_addr=https://127.0.0.1:18210
dns_addr=127.0.0.1:18553
base=${XDG_STATE_HOME:-$HOME/.local/state}/openbao-pqc-lab
mkdir -p -- "$base"
work=$(mktemp -d "$base/run.XXXXXXXX")
mkdir -m 700 "$work/root" "$work/online" "$work/pki"
pki=$work/pki
root_pid=''
online_pid=''

cleanup() {
  for pid in "$root_pid" "$online_pid"; do
    if [[ -n "$pid" ]]; then
      kill "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
    fi
  done
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'printf "Lab check failed at script line %s. State %s\n" "$LINENO" "$work" >&2' ERR

die() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
pass() { printf 'PASS %s\n' "$*"; }

select_node() {
  if [[ "$1" == root ]]; then
    addr=$root_addr
  else
    addr=$online_addr
  fi
  node=$work/$1
  trust=$node/bootstrap.pem
  if [[ -f "$node/ca-tls.active" ]]; then trust=$pki/root.pem; fi
  auth=$node/admin.header
}

https() {
  curl -q -sS --noproxy '*' --connect-timeout 3 --max-time 20 \
    --tlsv1.3 --tls-max 1.3 --curves MLKEM1024 --cacert "$trust" "$@"
}

request() {
  local method=$1 path=$2
  local response status
  shift 2
  response=$(mktemp "$work/response.XXXXXXXX")
  status=$(https --request "$method" --header "@$auth" -o "$response" -w '%{http_code}' \
    "$@" "$addr/v1/$path") || die "$method /v1/$path failed (see $response)"
  [[ "$status" == 2* ]] || die "$method /v1/$path returned HTTP $status (see $response)"
  cat "$response"
  rm -- "$response"
}

post() {
  local path=$1 payload=${2:-'{}'}
  printf '%s' "$payload" | request POST "$path" \
    --header 'Content-Type: application/json' --data-binary @-
}

expect_http() {
  local label=$1 expected=$2 method=$3 path=$4 payload=${5:-} pattern=${6:-}
  local status response=$work/last-expected-response
  if [[ "$method" == POST ]]; then
    status=$(printf '%s' "$payload" | https --request "$method" --header "@$auth" \
      --header 'Content-Type: application/json' --data-binary @- \
      -o "$response" -w '%{http_code}' "$addr/v1/$path")
  else
    status=$(https --request "$method" --header "@$auth" \
      -o "$response" -w '%{http_code}' "$addr/v1/$path")
  fi
  [[ "$status" == "$expected" ]] || die "$label returned $status, expected $expected (see $response)"
  if [[ -n "$pattern" ]]; then grep -Fq -- "$pattern" "$response" || die "$label gave an unexpected error"; fi
  pass "$label (HTTP $status)"
}

configure_node() {
  local port=${addr##*:}
  local cert=$node/bootstrap.pem key=$node/bootstrap.key
  if [[ -f "$node/ca-tls.active" ]]; then
    cert=$node/ca-tls.pem key=$node/ca-tls.key
  else
    openssl genpkey -algorithm ML-DSA-65 -provparam ml-dsa.output_formats=seed-only -out "$key"
    openssl req -new -x509 -key "$key" -out "$cert" -days 1 -subj "/CN=Lab bootstrap $port" \
      -addext 'subjectAltName=IP:127.0.0.1' -addext 'basicConstraints=critical,CA:FALSE'
  fi
  mkdir -p -- "$node/storage"
  jq -n --arg addr "$addr" --arg bind "127.0.0.1:$port" --arg cluster "127.0.0.1:$((port+1))" \
    --arg path "$node/storage" --arg cert "$cert" --arg key "$key" '{api_addr:$addr,
      cluster_addr:("https://"+$cluster),ui:false,storage:{raft:{path:$path}},
      listener:{tcp:{address:$bind,cluster_address:$cluster,tls_cert_file:$cert,tls_key_file:$key,
      tls_min_version:"tls13",tls_max_version:"tls13",tls_disable_client_certs:true,
      tls_key_exchange_preferences:["MLKEM1024"]}}}' > "$node/config.json"
  printf 'audit "file" "lab" {\n  options {\n    file_path = %s\n  }\n}\n' \
    "$(jq -n --arg file "$node/audit.log" '$file')" > "$node/audit.hcl"
}

start_node() {
  local instance=$1 pid
  select_node "$instance"
  "$bao" server -config="$node/config.json" -config="$node/audit.hcl" >> "$node/server.log" 2>&1 &
  pid=$!
  if [[ "$instance" == root ]]; then root_pid=$pid; else online_pid=$pid; fi
  for ((attempt=0; attempt<50; attempt++)); do
    kill -0 "$pid" 2>/dev/null || die "$instance exited (see $node/server.log)"
    if https -o /dev/null "$addr/v1/sys/health" 2>/dev/null; then return; fi
    sleep 0.1
  done
  die "$instance did not become ready (see $node/server.log)"
}

stop_node() {
  local instance=$1 pid=$online_pid
  if [[ "$instance" == root ]]; then pid=$root_pid; fi
  kill "$pid"
  wait "$pid" || true
  if [[ "$instance" == root ]]; then root_pid=; else online_pid=; fi
}

unseal_node() {
  jq -ce '{key:.keys_base64[0]}' "$node/init.json" | https \
    --request PUT --header 'Content-Type: application/json' --data-binary @- \
    "$addr/v1/sys/unseal" > "$node/unseal.json"
  jq -e '.sealed == false' "$node/unseal.json" >/dev/null || die "unseal failed (see $node/unseal.json)"
  for ((attempt=0; attempt<50; attempt++)); do
    if https --fail -o /dev/null "$addr/v1/sys/health" 2>/dev/null; then return; fi
    sleep 0.1
  done
  die "node did not become active after unseal (see $node/server.log)"
}

init_node() {
  https --fail-with-body --request PUT --header 'Content-Type: application/json' \
    --data-binary '{"secret_shares":1,"secret_threshold":1}' "$addr/v1/sys/init" > "$node/init.json"
  jq -er '.root_token | "X-Vault-Token: \(.)"' "$node/init.json" > "$auth"
  unseal_node
  request GET sys/audit | jq -e '(.data["lab/"] // .["lab/"]).type == "file"' >/dev/null
}

mount_pki() {
  post sys/mounts/pki "$(jq -n --arg ttl "$1" '{type:"pki",config:{max_lease_ttl:$ttl}}')" >/dev/null
}

make_csr() {
  local stem=$1 name=$2 algorithm=$3
  openssl genpkey -algorithm "$algorithm" -out "$pki/$stem.key"
  openssl req -new -key "$pki/$stem.key" -out "$pki/$stem.csr" -subj "/CN=$name" \
    -addext "subjectAltName=DNS:$name"
}

assert_certificate() {
  local file=$1 key_algorithm=$2 signature_algorithm=$3 output
  output=$(openssl x509 -in "$pki/$file.pem" -noout -text)
  grep -Fq "Public Key Algorithm: $key_algorithm" <<< "$output" || die "$file public key algorithm"
  grep -Fq "Signature Algorithm: $signature_algorithm" <<< "$output" || die "$file signature algorithm"
}

verify_leaf() {
  local leaf=$1 issuer=$2 name=$3
  shift 3
  openssl verify -no-CApath -no-CAstore -CAfile "$pki/root.pem" -untrusted "$pki/$issuer.pem" \
    -purpose sslserver -verify_hostname "$name" "$@" "$pki/$leaf.pem"
}

verify_revoked() {
  local label=$1 leaf=$2 issuer=$3 name=$4 verification
  shift 4
  if verification=$(verify_leaf "$leaf" "$issuer" "$name" "$@" 2>&1); then die "$label verified as valid"; fi
  grep -Fq 'certificate revoked' <<< "$verification" || die "$label returned an unexpected error: $verification"
  pass "$label"
}

serial_of() {
  openssl x509 -in "$1" -noout -serial | cut -d= -f2 | sed 's/../&:/g;s/:$//' | tr '[:upper:]' '[:lower:]'
}

sign_intermediate() {
  local version=$1
  post pki/root/sign-intermediate "$(jq -n --rawfile csr "$pki/$version.csr" \
    --arg cn "Lab PQC Issuing CA $version" '{csr:$csr,common_name:$cn,ttl:"720h",
    max_path_length:0,exclude_cn_from_sans:true}')" > "$pki/$version-signed.json"
  jq -er '.data.certificate' "$pki/$version-signed.json" > "$pki/$version.pem"
  openssl verify -no-CApath -no-CAstore -CAfile "$pki/root.pem" "$pki/$version.pem"
  assert_certificate "$version" ML-DSA-65 ML-DSA-87
  openssl x509 -in "$pki/$version.pem" -noout -ext basicConstraints | grep -Fq 'CA:TRUE, pathlen:0'
}

import_issuer() {
  local version=$1 id
  cat "$pki/$version.pem" "$pki/root.pem" > "$pki/$version-import.pem"
  post pki/intermediate/set-signed "$(jq -n --rawfile certificate "$pki/$version-import.pem" '{certificate:$certificate}')" \
    > "$pki/$version-import.json"
  id=$(jq -er '.data.mapping | to_entries[] | select(.value != "") | .key' "$pki/$version-import.json")
  configure_issuer "$id" "$version" 'read-only,issuing-certificates,crl-signing'
  printf '%s' "$id"
}

configure_issuer() {
  local id=$1 name=$2 usage=$3
  post "pki/issuer/$id" "$(jq -n --arg name "$name" --arg id "$id" --arg usage "$usage" --arg url "$online_addr/v1/pki" \
    '{issuer_name:$name,leaf_not_after_behavior:"err",usage:$usage,
    issuing_certificates:[($url+"/issuer/"+$id+"/der")],
    crl_distribution_points:[($url+"/issuer/"+$id+"/crl/der")]}')" >/dev/null
}

fetch_crl() {
  local issuer=$1 name=$2 output=$3
  https --fail-with-body "$addr/v1/pki/issuer/$issuer/crl/pem" > "$pki/$output.pem"
  openssl crl -in "$pki/$output.pem" -noout -verify -CAfile "$pki/$name.pem"
}

date --iso-8601=seconds
printf 'Lab state (contains test secrets): %s\n' "$work"
"$bao" version | grep -E '^OpenBao v2\.7\.4([ (]|$)' || die 'OpenBao 2.7.4 is required'
openssl version
curl -q --version | sed -n '1p'
"$go_bin" version
(cd -- "$repo/lab" && "$go_bin" build -mod=readonly -o "$work/pqc-acme" .)

select_node root
configure_node
start_node root
init_node
mount_pki 8760h
post pki/root/generate/internal '{"common_name":"Lab PQC Root CA","issuer_name":"root-v1",
  "key_name":"root-v1-key","key_type":"mldsa","key_bits":87,"ttl":"8760h","max_path_length":1,
  "exclude_cn_from_sans":true}' > "$pki/root.json"
jq -e '.data.private_key == null' "$pki/root.json" >/dev/null
jq -er '.data.certificate' "$pki/root.json" > "$pki/root.pem"
assert_certificate root ML-DSA-87 ML-DSA-87
openssl verify -check_ss_sig -no-CApath -no-CAstore -CAfile "$pki/root.pem" "$pki/root.pem"
openssl x509 -in "$pki/root.pem" -noout -ext basicConstraints | grep -Fq 'CA:TRUE, pathlen:1'
pass 'internal ML-DSA-87 root, self-signature and path length'

select_node online
configure_node
start_node online
init_node
mount_pki 744h
for issuer in issuing-v1 issuing-v2; do
  post pki/intermediate/generate/internal "$(jq -n --arg name "$issuer" \
    '{common_name:("Lab PQC Issuing CA "+$name),key_name:($name+"-key"),key_type:"mldsa",
    key_bits:65,exclude_cn_from_sans:true}')" > "$pki/$issuer-csr.json"
  jq -e '.data.private_key == null' "$pki/$issuer-csr.json" >/dev/null
  jq -er '.data.csr' "$pki/$issuer-csr.json" > "$pki/$issuer.csr"
done

select_node root
sign_intermediate issuing-v1
sign_intermediate issuing-v2
fetch_crl root-v1 root root-crl-before
stop_node root
pass 'two ML-DSA-65 issuing CA CSRs signed; local root process stopped'

select_node online
v1=$(import_issuer issuing-v1)
post pki/config/issuers "$(jq -n --arg id "$v1" '{default:$id,default_follows_latest_issuer:false}')" >/dev/null
post pki/config/crl '{"expiry":"72h","auto_rebuild":true,"auto_rebuild_grace_period":"24h","ocsp_disable":true}' >/dev/null
post pki/config/cluster "$(jq -n --arg path "$online_addr/v1/pki" '{path:$path,aia_path:$path}')" >/dev/null
post pki/roles/web '{"issuer_ref":"default","key_type":"mldsa","key_bits":65,"ttl":"24h","max_ttl":"72h",
  "allowed_domains":["pqc.test"],"allow_subdomains":true,"allow_bare_domains":false,"allow_localhost":false,
  "allow_wildcard_certificates":false,"allow_ip_sans":false,"no_store":false,
  "key_usage":["DigitalSignature"],"server_flag":true,"client_flag":false}' >/dev/null
post pki/roles/listener '{"issuer_ref":"default","key_type":"mldsa","key_bits":65,"ttl":"24h","max_ttl":"72h",
  "allowed_domains":["localhost"],"allow_bare_domains":true,"allow_ip_sans":true,"allow_localhost":true,
  "allow_wildcard_certificates":false,"key_usage":["DigitalSignature"],"server_flag":true,"client_flag":false}' >/dev/null
post pki/issue/listener '{"common_name":"localhost","ip_sans":"127.0.0.1"}' > "$pki/listener.json"
jq -er '.data.private_key' "$pki/listener.json" > "$node/ca-tls.key"
jq -er '.data.certificate, .data.issuing_ca' "$pki/listener.json" > "$node/ca-tls.pem"
stop_node online
touch "$node/ca-tls.active"
configure_node
start_node online
https --fail-with-body "$addr/v1/sys/seal-status" | jq -e '.sealed == true' >/dev/null
unseal_node
https --fail-with-body "$addr/v1/sys/health" | jq -e '.initialized and (.sealed | not) and .version == "2.7.4"' >/dev/null
request GET pki/config/issuers | jq -e --arg id "$v1" '.data.default == $id' >/dev/null
pass 'Raft storage restart and unseal; online TLS now chains to the lab CA'

timeout 10 openssl s_client -connect "${addr#https://}" -CAfile "$trust" -no-CApath -no-CAstore \
  -verify_return_error -verify_ip 127.0.0.1 -tls1_3 -groups MLKEM1024 -brief \
  </dev/null > "$pki/tls-pqc.log" 2>&1
grep -Ei 'TLSv1\.3|Signature type:|MLKEM1024|Verification: OK' "$pki/tls-pqc.log"
grep -qi 'MLKEM1024' "$pki/tls-pqc.log"
grep -Eiq 'Signature type: (mldsa65|ML-DSA-65)' "$pki/tls-pqc.log"
if timeout 10 openssl s_client -connect "${addr#https://}" -CAfile "$trust" -verify_return_error \
  -tls1_3 -groups X25519 -brief </dev/null > "$pki/tls-classical.log" 2>&1; then
  die 'X25519-only handshake should fail'
fi
grep -Eiq 'handshake failure|no suitable key share|no shared group' "$pki/tls-classical.log"
pass 'authenticated TLS 1.3 with pure MLKEM1024; X25519-only rejected'

post sys/policies/acl/web-client "$(jq -n --arg policy 'path "pki/issue/web" { capabilities = ["create", "update"] }
path "pki/sign/web" { capabilities = ["create", "update"] }' '{policy:$policy}')" >/dev/null
post auth/token/create '{"policies":["web-client"],"no_default_policy":true,"ttl":"15m"}' \
  | jq -er '.auth.client_token | "X-Vault-Token: \(.)"' > "$node/web.header"
auth=$node/web.header
post pki/issue/web '{"common_name":"api.pqc.test","ttl":"2h"}' > "$pki/api.json"
jq -er '.data.certificate' "$pki/api.json" > "$pki/api.pem"
make_csr csr csr.pqc.test ML-DSA-65
post pki/sign/web "$(jq -n --rawfile csr "$pki/csr.csr" '{csr:$csr,ttl:"2h"}')" > "$pki/csr.json"
jq -e '.data.private_key == null' "$pki/csr.json" >/dev/null
jq -er '.data.certificate' "$pki/csr.json" > "$pki/csr.pem"
for leaf in api csr; do
  assert_certificate "$leaf" ML-DSA-65 ML-DSA-65
  verify_leaf "$leaf" issuing-v1 "$leaf.pqc.test"
done
cmp <(openssl req -in "$pki/csr.csr" -pubkey -noout) <(openssl x509 -in "$pki/csr.pem" -pubkey -noout)
grep -Fq "/issuer/$v1/der" <(openssl x509 -in "$pki/api.pem" -noout -ext authorityInfoAccess)
grep -Fq "/issuer/$v1/crl/der" <(openssl x509 -in "$pki/api.pem" -noout -ext crlDistributionPoints)
https --fail-with-body "$addr/v1/pki/issuer/$v1/der" | openssl x509 -inform DER -out "$pki/aia.pem"
cmp "$pki/issuing-v1.pem" "$pki/aia.pem"
https --fail-with-body "$addr/v1/pki/issuer/$v1/crl/der" | openssl crl -inform DER \
  -noout -verify -CAfile "$pki/issuing-v1.pem"
pass 'least-privilege API issue/sign; leaf public key, AIA, CDP and publication'
expect_http 'out-of-scope DNS rejected' 400 POST pki/issue/web '{"common_name":"outside.invalid"}' 'not allowed'
make_csr acme-rsa rsa.pqc.test RSA 2> "$pki/rsa-generation.log"
expect_http 'RSA CSR rejected by ML-DSA role' 400 POST pki/sign/web \
  "$(jq -n --rawfile csr "$pki/acme-rsa.csr" '{csr:$csr}')" 'role requires keys of type mldsa'
make_csr small small.pqc.test ML-DSA-44
expect_http 'ML-DSA-44 CSR rejected by minimum-65 role' 400 POST pki/sign/web \
  "$(jq -n --rawfile csr "$pki/small.csr" '{csr:$csr}')" 'requires a minimum'
serial=$(serial_of "$pki/api.pem")
revoke_payload=$(jq -n --arg serial "$serial" '{serial_number:$serial}')
expect_http 'leaf token cannot revoke' 403 POST pki/revoke "$revoke_payload" 'permission denied'

select_node online
request LIST pki/certs | jq -e --arg serial "$serial" '.data.keys | index($serial) != null' >/dev/null
request GET "pki/cert/$serial" | jq -er '.data.certificate' > "$pki/api-read.pem"
cmp "$pki/api.pem" "$pki/api-read.pem"
request LIST pki/keys | jq -e '.data.keys | length == 2' >/dev/null
request GET "pki/issuer/$v1" | jq -e '.data.issuer_name == "issuing-v1" and (.data.key_id | length > 0)' >/dev/null
pass 'certificate list/read by serial; CA key inventory and issuer metadata'

configure_issuer "$v1" issuing-v1 'read-only,issuing-certificates,crl-signing,ocsp-signing'
post pki/config/crl '{"ocsp_disable":false}' >/dev/null
openssl ocsp -no_nonce -issuer "$pki/issuing-v1.pem" -cert "$pki/api.pem" -reqout "$pki/ocsp-request.der"
ocsp_status=$(https -o "$pki/ocsp-response.der" -w '%{http_code}' --header 'Content-Type: application/ocsp-request' \
  --data-binary "@$pki/ocsp-request.der" "$addr/v1/pki/ocsp")
[[ "$ocsp_status" == 500 ]] || die "ML-DSA OCSP returned unexpected HTTP $ocsp_status"
if openssl ocsp -respin "$pki/ocsp-response.der" > "$pki/ocsp.log" 2>&1; then
  die 'ML-DSA OCSP unexpectedly returned a successful response'
fi
grep -Fiq 'internalerror' "$pki/ocsp.log"
post pki/config/crl '{"ocsp_disable":true}' >/dev/null
configure_issuer "$v1" issuing-v1 'read-only,issuing-certificates,crl-signing'
pass 'ML-DSA OCSP returns internalError even when enabled (HTTP 500); OCSP disabled again'

post "sys/mounts/pki/tune" '{"allowed_response_headers":["Last-Modified","Replay-Nonce","Link","Location"]}' >/dev/null
post pki/config/acme "$(jq -n --arg dns "$dns_addr" --arg id "$v1" '{enabled:true,allowed_roles:["web"],
  allowed_issuers:[$id],default_directory_policy:"forbid",eab_policy:"always-required",dns_resolver:$dns}')" >/dev/null
directory=$online_addr/v1/pki/roles/web/acme/directory
https --fail-with-body "$directory" | jq -e '.meta.externalAccountRequired and (.newOrder | contains("/roles/web/acme/"))' >/dev/null
expect_http 'generic ACME directory blocked' 500 GET pki/acme/directory '' 'default directory not allowed by ACME policy'
post pki/roles/web/acme/new-eab | jq -ce '.data | {id,key}' > "$pki/eab.json"
make_csr acme acme.pqc.test ML-DSA-65
make_csr acme-renewed acme.pqc.test ML-DSA-65
"$work/pqc-acme" "$directory" "$dns_addr" "$pki"
for leaf in acme acme-renewed; do
  openssl x509 -in "$pki/$leaf-chain.pem" -out "$pki/$leaf.pem"
  assert_certificate "$leaf" ML-DSA-65 ML-DSA-65
  verify_leaf "$leaf" issuing-v1 acme.pqc.test
  cmp <(openssl req -in "$pki/$leaf.csr" -pubkey -noout) <(openssl x509 -in "$pki/$leaf.pem" -pubkey -noout)
done
[[ $(serial_of "$pki/acme.pem") != "$(serial_of "$pki/acme-renewed.pem")" ]]
post pki/revoke "$revoke_payload" | jq -e '.data.revocation_time > 0' >/dev/null
request GET pki/crl/rotate >/dev/null
fetch_crl "$v1" issuing-v1 issuing-v1-crl
openssl crl -in "$pki/issuing-v1-crl.pem" -noout -text > "$pki/issuing-v1-crl.txt"
grep -Fq 'Signature Algorithm: ML-DSA-65' "$pki/issuing-v1-crl.txt"
acme_serial=$(serial_of "$pki/acme.pem")
request LIST pki/certs/revoked | jq -e --arg api "$serial" --arg acme "$acme_serial" \
  '.data.keys as $keys | ($keys | index($api) != null) and ($keys | index($acme) != null)' >/dev/null
verify_revoked 'API serial revocation enforced by issuer CRL' api issuing-v1 api.pqc.test -crl_check -CRLfile "$pki/issuing-v1-crl.pem"
verify_revoked 'ACME revocation enforced by issuer CRL' acme issuing-v1 acme.pqc.test -crl_check -CRLfile "$pki/issuing-v1-crl.pem"
verify_leaf acme-renewed issuing-v1 acme.pqc.test -crl_check -CRLfile "$pki/issuing-v1-crl.pem"
pass 'reissued ACME leaf remains valid against the same CRL'

v2=$(import_issuer issuing-v2)
request GET pki/config/issuers | jq -e --arg id "$v1" '.data.default == $id' >/dev/null
post pki/config/issuers "$(jq -n --arg id "$v2" '{default:$id,default_follows_latest_issuer:false}')" >/dev/null
post pki/config/acme "$(jq -n --arg dns "$dns_addr" --arg id "$v2" '{enabled:true,allowed_roles:["web"],
  allowed_issuers:[$id],default_directory_policy:"forbid",eab_policy:"always-required",dns_resolver:$dns}')" >/dev/null
configure_issuer "$v1" issuing-v1 'read-only,crl-signing'
request LIST pki/issuers | jq -e --arg old "$v1" --arg new "$v2" \
  '.data.keys as $keys | ($keys | index($old) != null) and ($keys | index($new) != null)' >/dev/null
post pki/issue/web '{"common_name":"rotated.pqc.test"}' | jq -er '.data.certificate' > "$pki/rotated.pem"
assert_certificate rotated ML-DSA-65 ML-DSA-65
verify_leaf rotated issuing-v2 rotated.pqc.test
verify_leaf csr issuing-v1 csr.pqc.test -crl_check -CRLfile "$pki/issuing-v1-crl.pem"
fetch_crl "$v1" issuing-v1 issuing-v1-crl-retired
fetch_crl "$v2" issuing-v2 issuing-v2-crl
pass 'issuer rollover; old leaf and CRL remain verifiable during overlap'

start_node root
unseal_node
issuer_serial=$(serial_of "$pki/issuing-v1.pem")
post pki/revoke "$(jq -n --arg serial "$issuer_serial" '{serial_number:$serial}')" \
  | jq -e '.data.revocation_time > 0' >/dev/null
request GET pki/crl/rotate >/dev/null
fetch_crl root-v1 root root-crl-after
openssl crl -in "$pki/root-crl-after.pem" -noout -text > "$pki/root-crl-after.txt"
grep -Fq 'Signature Algorithm: ML-DSA-87' "$pki/root-crl-after.txt"
stop_node root
cat "$pki/root-crl-after.pem" "$pki/issuing-v1-crl-retired.pem" > "$pki/crl-old-chain.pem"
cat "$pki/root-crl-after.pem" "$pki/issuing-v2-crl.pem" > "$pki/crl-new-chain.pem"
verify_revoked 'parent CRL rejects leaf chaining through revoked issuing-v1' csr issuing-v1 csr.pqc.test \
  -crl_check_all -CRLfile "$pki/crl-old-chain.pem"
verify_leaf rotated issuing-v2 rotated.pqc.test -crl_check_all -CRLfile "$pki/crl-new-chain.pem"
pass 'new chain still valid with full-chain CRL checks'
stop_node online
pass 'both lab servers stopped'
