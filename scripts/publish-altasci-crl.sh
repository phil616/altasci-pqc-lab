#!/usr/bin/env bash
# Refresh an already published AltasCI-PQC CRL from OpenBao on the publishing host.
set -euo pipefail
umask 077
export LC_ALL=C

issuer=${1:-}
case "$issuer" in
  root-v3|https-v3|mtls-v3|general-v3) mount=altasci-pqc-$issuer ;;
  *) printf 'Usage: bash %s {root-v3|https-v3|mtls-v3|general-v3}\n' "$0" >&2; exit 2 ;;
esac

: "${BAO_CA:?set BAO_CA to the OpenBao management trust PEM}"
: "${ROOT_PEM:?set ROOT_PEM to the trusted AltasCI-PQC root PEM for this issuer}"
: "${PUB_DIR:?set PUB_DIR to the existing static publication directory}"
bao=${BAO_URL:-https://secret.internal.altasci.com}
pub=${PKI_PUB_URL:-http://pki.internal.altasci.com/altasci-pqc}
[[ "$bao" == https://* ]] || { printf 'BAO_URL must use HTTPS\n' >&2; exit 2; }

work=$(mktemp -d)
staged=''
cleanup() {
  if [[ -n "$staged" ]]; then rm -f -- "$staged"; fi
  rm -f -- "$work/issuer.der" "$work/issuer.pem" "$work/issuer.crl" "$work/published.crl"
  rmdir -- "$work"
}
trap cleanup EXIT

# Serialize cooperating publishers through validation, replacement and readback.
exec 9<"$PUB_DIR"
flock -n 9 || { printf 'Another publisher is using %s\n' "$PUB_DIR" >&2; exit 1; }

curl_opts=(--fail --silent --show-error --noproxy '*' --connect-timeout 5 --max-time 20)
tls_opts=(--cacert "$BAO_CA")
if [[ "${PQC_ONLY:-0}" == 1 ]]; then
  tls_opts+=(--tlsv1.3 --tls-max 1.3 --curves MLKEM1024)
fi
source_url="${bao%/}/v1/$mount/issuer/$issuer"
curl -q "${curl_opts[@]}" "${tls_opts[@]}" "$source_url/der" -o "$work/issuer.der"
cmp -s -- "$work/issuer.der" "$PUB_DIR/$issuer.der" || {
  printf 'Published CA certificate differs from OpenBao: %s/%s.der\n' "$PUB_DIR" "$issuer" >&2
  exit 1
}
openssl x509 -inform DER -in "$work/issuer.der" -out "$work/issuer.pem"
openssl verify -no-CApath -no-CAstore -check_ss_sig -CAfile "$ROOT_PEM" "$work/issuer.pem"

curl -q "${curl_opts[@]}" "${tls_opts[@]}" "$source_url/crl/der" -o "$work/issuer.crl"
if ! verification=$(openssl crl -inform DER -in "$work/issuer.crl" -CAfile "$work/issuer.pem" -verify -noout 2>&1) ||
   [[ "$verification" != 'verify OK' ]]; then
  printf 'CRL signature check failed: %s\n' "$verification" >&2
  exit 1
fi

crl_date() {
  local file=$1 field=$2 value
  value=$(openssl crl -inform DER -in "$file" -noout "-$field") || return
  date -u -d "${value#*=}" +%s
}

crl_number() {
  local value
  value=$(openssl crl -inform DER -in "$1" -noout -crlnumber) || return
  [[ "$value" =~ ^crlNumber=0x([0-9A-Fa-f]+)$ ]] || return 1
  value=${BASH_REMATCH[1]^^}
  value=${value#"${value%%[!0]*}"}
  printf '%s\n' "${value:-0}"
}

target="$PUB_DIR/$issuer.crl"
current=$(date -u +%s)
new_last=$(crl_date "$work/issuer.crl" lastupdate)
new_next=$(crl_date "$work/issuer.crl" nextupdate)
if (( new_last > current || new_next <= current )); then
  printf 'New CRL is outside its validity window: %s\n' "$issuer" >&2
  exit 1
fi
if [[ -e "$target" ]]; then
  old_last=$(crl_date "$target" lastupdate)
  new_number=$(crl_number "$work/issuer.crl")
  old_number=$(crl_number "$target")
  if (( new_last < old_last || ${#new_number} < ${#old_number} )) ||
     { (( ${#new_number} == ${#old_number} )) && [[ "$new_number" < "$old_number" ]]; }; then
    printf 'OpenBao returned a CRL older than the published file: %s\n' "$issuer" >&2
    exit 1
  fi
fi

staged=$(mktemp -- "$PUB_DIR/.crl-publish.XXXXXXXX")
install -m 0644 -- "$work/issuer.crl" "$staged"
mv -fT -- "$staged" "$target"
staged=''
curl -q "${curl_opts[@]}" "${pub%/}/$issuer.crl" -o "$work/published.crl"
if ! cmp -s -- "$work/issuer.crl" "$work/published.crl"; then
  printf 'Local CRL was installed; HTTP still serves different bytes: %s/%s.crl\n' "${pub%/}" "$issuer" >&2
  exit 1
fi
printf '%s: CRL signature and HTTP readback verified\n' "$issuer"
openssl crl -inform DER -in "$work/published.crl" -noout -lastupdate -nextupdate
