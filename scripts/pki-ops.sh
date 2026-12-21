#!/usr/bin/env bash
# Source from a Bash session. Set BAO_URL, BAO_CA and, for authenticated calls, BAO_HEADER.

pki_https() {
  : "${BAO_URL:?Set BAO_URL to the target OpenBao HTTPS URL}"
  : "${BAO_CA:?Set BAO_CA to the trusted PEM file for this target}"
  [[ "$BAO_URL" == https://* ]] || { printf 'BAO_URL must use HTTPS\n' >&2; return 2; }
  curl -q --silent --show-error --fail-with-body --noproxy '*' \
    --connect-timeout 5 --max-time "${BAO_REQUEST_TIMEOUT:-30}" \
    --tlsv1.3 --tls-max 1.3 --curves MLKEM1024 --cacert "$BAO_CA" "$@"
}

pki_public() {
  local path=$1
  shift
  pki_https "$@" "${BAO_URL%/}/v1/$path"
}

pki_api() {
  local method=$1 path=$2
  shift 2
  : "${BAO_HEADER:?Set BAO_HEADER to a private token header file}"
  [[ -s "$BAO_HEADER" ]] || { printf 'Token header file is missing or empty\n' >&2; return 2; }
  pki_public "$path" --request "$method" --header "@$BAO_HEADER" "$@"
}

pki_write() {
  pki_api POST "$1" --header 'Content-Type: application/json' --data-binary @-
}

pki_unseal() {
  jq -Rs '{key:.}' | pki_public sys/unseal --request PUT \
    --header 'Content-Type: application/json' --data-binary @- \
    | jq -e '{sealed,progress,t,n}'
}

pki_wait_active() {
  local attempt
  for ((attempt=0; attempt<30; attempt++)); do
    if pki_public sys/health 2>/dev/null | jq -e \
      '.initialized and (.sealed | not) and (.standby | not) and .version == "2.7.4"' >/dev/null; then
      return 0
    fi
    sleep 1
  done
  printf 'OpenBao 2.7.4 did not become active at %s; check seal status and server log\n' "$BAO_URL" >&2
  return 1
}

pki_serial() {
  openssl x509 -in "$1" -noout -serial | cut -d= -f2 | sed 's/../&:/g;s/:$//' | tr '[:upper:]' '[:lower:]'
}

pki_publish() {
  local source=$1 target=$2 staged
  staged=$(mktemp -- "$(dirname -- "$target")/.pki-publish.XXXXXXXX") || return
  if ! install -m 0644 -- "$source" "$staged" || ! mv -fT -- "$staged" "$target"; then
    rm -f -- "$staged"
    return 1
  fi
}
