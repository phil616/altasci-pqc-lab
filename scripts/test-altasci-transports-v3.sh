#!/usr/bin/env bash
set -euo pipefail
umask 077

if [[ $# -lt 3 || $# -gt 4 || ( $# -eq 4 && $4 != --expect-revoked ) ]]; then
  printf 'Usage: %s PROBE_DIR ROOT_ARTIFACT_DIR PUBLIC_BASE [--expect-revoked]\n' "$0" >&2
  exit 2
fi
probe=$(realpath -e -- "$1")
ca=$(realpath -e -- "$2")
published=${3%/}
[[ "$published" =~ ^https?://[^[:space:]]+$ ]]
root="$ca/root-v3.pem"
mode=${4:-}
stunnel_dir="$HOME/.local/share/openbao-pqc-tools/stunnel-lab"
if [[ -n "${ALTASCI_STUNNEL:-}" ]]; then
  stunnel=("$ALTASCI_STUNNEL")
elif command -v stunnel4 >/dev/null; then
  stunnel=(stunnel4)
else
  stunnel=(env "LD_LIBRARY_PATH=$stunnel_dir/usr/lib/x86_64-linux-gnu" "$stunnel_dir/usr/bin/stunnel4")
fi
for profile in https mtls-server mtls-client; do
  [[ -s "$probe/$profile.pem" && -s "$probe/$profile.chain.pem" && -s "$probe/$profile.key" ]]
done

work=$(mktemp -d "$probe/transport.XXXXXXXX")
printf 'Transport evidence directory: %s\n' "$work"
pids=()
cleanup() {
  if (( ${#pids[@]} > 0 )); then
    kill "${pids[@]}" 2>/dev/null || true
    wait "${pids[@]}" 2>/dev/null || true
  fi
}
trap cleanup EXIT
command -v nginx >/dev/null
"${stunnel[@]}" -version >"$work/stunnel-version.log" 2>&1
nginx -V >"$work/nginx-version.log" 2>&1
openssl version

mkdir "$work/crl-store"
for issuer in root-v3 https-v3 mtls-v3; do
  curl -qfsS --noproxy '*' --connect-timeout 5 --max-time 10 "$published/$issuer.crl" -o "$work/$issuer.crl"
  openssl crl -inform DER -in "$work/$issuer.crl" -out "$work/crl-store/$issuer.pem"
done
openssl rehash "$work/crl-store"
cat "$work/crl-store/mtls-v3.pem" "$work/crl-store/root-v3.pem" >"$work/mtls-crls.pem"
cat "$root" "$probe/mtls-client.pem" >"$work/server-trust.pem"
cat "$root" "$probe/mtls-server.pem" >"$work/client-trust.pem"
openssl x509 -in "$probe/mtls-client.pem" -noout -ext subjectAltName |
  grep -Fx '    URI:spiffe://altasci.com/test/pqc-v3-client' >/dev/null

if [[ "$mode" == --expect-revoked ]]; then
  cat "$work/crl-store/https-v3.pem" "$work/crl-store/root-v3.pem" >"$work/https-crls.pem"
  for profile in https mtls-server mtls-client; do
    purpose=${profile%%-*}
    if check=$(openssl verify -x509_strict -CAfile "$root" -untrusted "$ca/intermediates-v3/$purpose-v3.pem" \
      -CRLfile "$work/$purpose-crls.pem" -crl_check_all "$probe/$profile.pem" 2>&1); then
      printf 'Published CRLs still accept %s\n' "$profile" >&2
      exit 1
    fi
    grep -F 'error 23 at 0 depth lookup: certificate revoked' <<<"$check" >/dev/null
    printf 'Published CRLs reject %s: certificate revoked\n' "$profile"
  done
fi

read -r nginx_port stunnel_port client_port backend_port < <(python3 - <<'PY'
import socket

sockets = [socket.socket() for _ in range(4)]
for listener in sockets:
    listener.bind(("127.0.0.1", 0))
print(*(listener.getsockname()[1] for listener in sockets))
for listener in sockets:
    listener.close()
PY
)

cat >"$work/nginx.conf" <<EOF
pid nginx.pid;
error_log stderr info;
events { worker_connections 64; }
http {
    access_log off;
    client_body_temp_path body;
    proxy_temp_path proxy;
    fastcgi_temp_path fastcgi;
    uwsgi_temp_path uwsgi;
    scgi_temp_path scgi;
    server {
        listen 127.0.0.1:$nginx_port ssl;
        server_name pqc-test.altasci.com;
        ssl_certificate "$probe/https.chain.pem";
        ssl_certificate_key "$probe/https.key";
        ssl_protocols TLSv1.3;
        ssl_conf_command Groups MLKEM1024;
        ssl_conf_command SignatureAlgorithms mldsa87;
        ssl_conf_command Ciphersuites TLS_AES_256_GCM_SHA384;
        ssl_session_cache off;
        ssl_session_tickets off;
        ssl_early_data off;
        location / { return 200 "nginx-pqc-ok\n"; }
    }
}
EOF

cat >"$work/stunnel.conf" <<EOF
foreground = yes
pid =
debug = 7
libwrap = no
sslVersionMin = TLSv1.3
sslVersionMax = TLSv1.3
curves = MLKEM1024
ciphersuites = TLS_AES_256_GCM_SHA384
config = SignatureAlgorithms:mldsa87
sessionResume = no
options = NO_TICKET
verifyChain = yes
verifyPeer = yes
CRLfile = $work/mtls-crls.pem

[pqc-server]
client = no
accept = 127.0.0.1:$stunnel_port
connect = 127.0.0.1:$backend_port
cert = $probe/mtls-server.chain.pem
key = $probe/mtls-server.key
CAfile = $work/server-trust.pem

[pqc-client]
client = yes
accept = 127.0.0.1:$client_port
connect = 127.0.0.1:$stunnel_port
sni = mtls-test.altasci.com
checkHost = mtls-test.altasci.com
cert = $probe/mtls-client.chain.pem
key = $probe/mtls-client.key
CAfile = $work/client-trust.pem
EOF

mkdir "$work/backend"
printf 'stunnel-pqc-mtls-ok\n' >"$work/backend/index.html"
python3 -m http.server "$backend_port" --bind 127.0.0.1 --directory "$work/backend" >"$work/backend.log" 2>&1 &
pids+=("$!")
nginx -p "$work/" -c "$work/nginx.conf" -g 'daemon off; master_process off;' >"$work/nginx.log" 2>&1 &
pids+=("$!")
"${stunnel[@]}" "$work/stunnel.conf" >"$work/stunnel.log" 2>&1 &
pids+=("$!")

python3 - "$nginx_port" "$stunnel_port" "$client_port" "$backend_port" <<'PY'
import socket
import sys
import time

ports = [int(port) for port in sys.argv[1:]]
for port in ports:
    for _ in range(40):
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=0.2):
                break
        except OSError:
            time.sleep(0.1)
    else:
        sys.exit(f"A test listener did not start on loopback port {port}.")
PY

tls_probe() {
  local name=$1 port=$2 hostname=$3
  shift 3
  printf 'GET / HTTP/1.1\r\nHost: %s\r\nConnection: close\r\n\r\n' "$hostname" |
    timeout 10 openssl s_client -connect "127.0.0.1:$port" -servername "$hostname" \
      -verify_hostname "$hostname" -verify_return_error -CAfile "$root" -CApath "$work/crl-store" -no-CAstore -crl_check_all \
      -tls1_3 -ciphersuites TLS_AES_256_GCM_SHA384 -brief -ign_eof "$@" \
      >"$work/$name.http" 2>"$work/$name.tls"
}

verify_negotiation() {
  local name=$1 expected_body=$2
  grep -Fx "$expected_body" "$work/$name.http" >/dev/null
  local log="$work/$name.tls"
  grep -F 'TLSv1.3' "$log"
  grep -F 'TLS_AES_256_GCM_SHA384' "$log"
  grep -Ei '^([Pp]eer )?signature type: *(mldsa87|ML-DSA-87)$' "$log"
  grep -Ei 'group: *MLKEM1024' "$log"
  grep -F 'Verification: OK' "$log"
}

expect_denied() {
  local case_name=$1
  if tls_probe "$@"; then
    printf 'Unexpected TLS success: %s\n' "$case_name" >&2
    exit 1
  fi
  grep -Ei 'alert|verification error|certificate verify failed' "$work/$case_name.tls" >/dev/null
  printf 'Denied: %s\n' "$case_name"
}

expect_stunnel_denied() {
  local case_name=$1 server_message=$2
  shift 2
  local lines
  lines=$(wc -l <"$work/stunnel.log")
  if tls_probe "$case_name" "$@"; then
    printf 'Unexpected TLS success: %s\n' "$case_name" >&2
    exit 1
  fi
  [[ ! -s "$work/$case_name.http" ]]
  tail -n "+$(( lines + 1 ))" "$work/stunnel.log" | grep -Fi "$server_message"
  printf 'Denied: %s\n' "$case_name"
}

if [[ "$mode" == --expect-revoked ]]; then
  expect_denied nginx-revoked "$nginx_port" pqc-test.altasci.com -groups MLKEM1024 -sigalgs mldsa87
  grep -F 'certificate revoked' "$work/nginx-revoked.tls"
  lines=$(wc -l <"$work/stunnel.log")
  if curl -qfsS --noproxy '*' --max-time 10 "http://127.0.0.1:$client_port/" -o "$work/stunnel-revoked.http" \
    2>"$work/stunnel-revoked.curl"; then
    printf 'Unexpected stunnel success with a revoked server certificate\n' >&2
    exit 1
  fi
  tail -n "+$(( lines + 1 ))" "$work/stunnel.log" | grep -Fi 'Pre-verification error: certificate revoked'
  printf 'Denied: stunnel-revoked-server\n'
  exit 0
fi

printf '\nNginx HTTPS\n'
tls_probe nginx "$nginx_port" pqc-test.altasci.com -groups MLKEM1024 -sigalgs mldsa87
verify_negotiation nginx nginx-pqc-ok
expect_denied nginx-classical "$nginx_port" pqc-test.altasci.com -groups X25519 -sigalgs mldsa87
expect_denied nginx-hybrid "$nginx_port" pqc-test.altasci.com -groups X25519MLKEM768 -sigalgs mldsa87
expect_denied nginx-non-pqc-signature "$nginx_port" pqc-test.altasci.com -groups MLKEM1024 -sigalgs ecdsa_secp256r1_sha256
expect_denied nginx-hostname "$nginx_port" wrong.altasci.com -groups MLKEM1024 -sigalgs mldsa87

printf '\nstunnel mTLS\n'
tls_probe stunnel "$stunnel_port" mtls-test.altasci.com -groups MLKEM1024 -sigalgs mldsa87 \
  -cert "$probe/mtls-client.pem" -key "$probe/mtls-client.key" -cert_chain "$ca/intermediates-v3/mtls-v3.pem"
verify_negotiation stunnel stunnel-pqc-mtls-ok
lines=$(wc -l <"$work/stunnel.log")
curl -qfsS --noproxy '*' --max-time 10 "http://127.0.0.1:$client_port/" -o "$work/stunnel-to-stunnel.http"
grep -Fx 'stunnel-pqc-mtls-ok' "$work/stunnel-to-stunnel.http"
tail -n "+$(( lines + 1 ))" "$work/stunnel.log" >"$work/stunnel-to-stunnel.log"
grep -F 'TLS connected: new session negotiated' "$work/stunnel-to-stunnel.log"
grep -F 'TLS accepted: new session negotiated' "$work/stunnel-to-stunnel.log"
[[ $(grep -cF 'TLSv1.3 ciphersuite: TLS_AES_256_GCM_SHA384' "$work/stunnel-to-stunnel.log") == 2 ]]
[[ $(grep -cF 'Locally installed certificate matched' "$work/stunnel-to-stunnel.log") == 2 ]]
expect_stunnel_denied stunnel-no-client 'peer did not return a certificate' "$stunnel_port" mtls-test.altasci.com \
  -groups MLKEM1024 -sigalgs mldsa87
expect_stunnel_denied stunnel-https-as-client 'unsuitable certificate purpose' "$stunnel_port" mtls-test.altasci.com \
  -groups MLKEM1024 -sigalgs mldsa87 \
  -cert "$probe/https.pem" -key "$probe/https.key" -cert_chain "$ca/intermediates-v3/https-v3.pem"
expect_denied stunnel-classical "$stunnel_port" mtls-test.altasci.com -groups X25519 -sigalgs mldsa87
expect_denied stunnel-hybrid "$stunnel_port" mtls-test.altasci.com -groups X25519MLKEM768 -sigalgs mldsa87
