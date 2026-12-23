#!/usr/bin/env bash
set +vx
set -euo pipefail
umask 077
export LC_ALL=C

usage() {
  printf '用法: bash %s [--check] [--output-dir DIR] [--openssl PATH]\n' "${0##*/}"
  printf '%s\n' \
    '  --check           检查本机工具、OpenBao 和 HTTPS/mTLS 信任材料，无需登录。' \
    '  --output-dir DIR  保存签发材料的父目录，也可设置 ALTASCI_OUTPUT_DIR。' \
    '  --openssl PATH    使用指定的 OpenSSL 二进制，也可设置 OPENSSL_BIN。'
}

die() {
  printf '%s\n' "$*" >&2
  exit 1
}

check_only=false
openssl_bin=${OPENSSL_BIN:-openssl}
output_base=${ALTASCI_OUTPUT_DIR:-}
while (( $# > 0 )); do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --check) check_only=true; shift ;;
    --openssl|--output-dir)
      [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || die "$1 需要一个路径。"
      if [[ "$1" == --openssl ]]; then
        openssl_bin=$2
      else
        output_base=$2
      fi
      shift 2
      ;;
    *) die "未知选项 $1。请使用 --help 查看用法。" ;;
  esac
done

for tool in curl jq sha256sum date mktemp cmp sed stat; do
  command -v "$tool" >/dev/null || die "缺少工具 $tool。"
done
if [[ "$openssl_bin" != */* ]]; then
  openssl_bin=$(type -P -- "$openssl_bin") || die '找不到 OpenSSL。请用 --openssl 指定二进制路径。'
fi
[[ -f "$openssl_bin" && -x "$openssl_bin" ]] || die "OpenSSL 路径不可执行 $openssl_bin"
openssl_version=$("$openssl_bin" version) || die "无法运行 OpenSSL $openssl_bin"
if ! [[ "$openssl_version" =~ ^OpenSSL\ ([0-9]+)\.([0-9]+)\.([0-9]+)[[:space:]] ]] ||
   ! (( BASH_REMATCH[1] > 3 || (BASH_REMATCH[1] == 3 && BASH_REMATCH[2] >= 5) )); then
  die "需要 OpenSSL 3.5 或更高版本，当前 $openssl_bin 为 $openssl_version。请用 --openssl 指定可用版本。"
fi
algorithms=$("$openssl_bin" list -signature-algorithms) || die "无法读取 OpenSSL 的签名算法 $openssl_bin"
[[ "$algorithms" == *ML-DSA-87* ]] || die "OpenSSL $openssl_bin 的 provider 未提供 ML-DSA-87。"

bao_bin=${BAO_BIN:-"$HOME/.local/share/openbao-pqc-tools/bao-2.7.4"}
if [[ -z "${BAO_BIN:-}" && ! -x "$bao_bin" ]]; then
  bao_bin=$(command -v bao) || die '未找到 OpenBao CLI。请安装仓库固定版本，或设置 BAO_BIN。'
fi
bao_version=$("$bao_bin" version) || die "无法执行 OpenBao CLI $bao_bin"
[[ "$bao_version" == 'OpenBao v2.7.4 '* ]] || die "需要已验收的 OpenBao CLI v2.7.4，已找到 $bao_version"
printf '%s (%s)\n%s\n' "$openssl_version" "$openssl_bin" "$bao_version"

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
trust_dir=${ALTASCI_TRUST_DIR:-"$repo/artifacts/altasci-pqc"}
address=https://secret.internal.altasci.com
cluster=942150e9-70b7-26ff-f142-6c1884ae1bda
published=http://pki.internal.altasci.com/altasci-pqc

# These fingerprints come from the verified v3 deployment, independently of the ZIP.
management_pin=7a36c4038290a065ae018241b5efbb81b6d0072b9684f5bb46de85986032c9e9
root_pin=41a2dc89d863922eb0d6aed82513390bc8f39b598c98c2a7661a215d11ba88df
https_pin=00ce2f30eeb6a90d0fc20f2226d0b2827044a699e9501bd700a76957530707c4
mtls_pin=c7d898d031ca4f01ee4b09e8d547b6217e492999c3f79ccac020df8ba7f23251
https_issuer=33c82cba-5adf-64f6-191c-ed98ddb3f174
mtls_issuer=2d4ff9bf-fe4d-a21e-7ba4-dc4ec3daa196
mirrors=(
  https://github.com/phil616/altasci-trust-certs/releases/latest/download/altasci-trust-certs.zip
  https://cnb.cool/altasci/altasci-trust-certs/-/releases/latest/download/altasci-trust-certs.zip
)

work=$(mktemp -d)
mkdir -- "$work/empty-capath"
http=(curl -qsS --connect-timeout 8 --max-time 25)
bao_http=("${http[@]}" --noproxy '*' --proto '=https' --cacert "$work/management.pem" --capath "$work/empty-capath")
verify=("$openssl_bin" verify -x509_strict -no-CApath -no-CAstore)
unset password auth token
out=
sign_attempted=false
verified=false

cleanup() {
  if [[ -n "${token:-}" ]]; then
    "${bao_http[@]}" --fail --max-time 8 -X POST \
      --header @<(printf 'X-Vault-Token: %s\n' "$token") \
      "$address/v1/auth/token/revoke-self" >/dev/null ||
      printf '未能主动注销本次短期 OpenBao 令牌，请按现场流程检查会话。\n' >&2
  fi
  unset password auth token
  rm -f -- "$work/"*.{zip,pem,der,json,pub}
  rmdir -- "$work/empty-capath" "$work"
  if [[ -n "$out" && "$verified" == false ]]; then
    if [[ "$sign_attempted" == true ]]; then
      printf '此签发尚未验收，材料已保留在 %s。请按工单核对 OpenBao 签发记录后再尝试。\n' "$out" >&2
    else
      rm -f -- "$out/leaf.key" "$out/leaf.csr"
      rmdir -- "$out"
    fi
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

pinned_cert() {
  local source=$1 format=$2 pin=$3 target=$4 actual
  actual=$("$openssl_bin" x509 -inform "$format" -in "$source" -outform DER 2>/dev/null | sha256sum) || return 1
  [[ "${actual%% *}" == "$pin" ]] || return 1
  "$openssl_bin" x509 -inform "$format" -in "$source" -out "$target"
}

load_trust() {
  local name missing=() url archive_ok
  for name in "$@"; do
    [[ -s "$work/$name.pem" ]] && continue
    if ! pinned_cert "${local_base[$name]}.pem" PEM "${pins[$name]}" "$work/$name.pem" &&
       ! pinned_cert "${local_base[$name]}.der" DER "${pins[$name]}" "$work/$name.pem"; then
      missing+=("$name")
    fi
  done
  if (( ${#missing[@]} == 0 )); then
    return
  fi
  command -v unzip >/dev/null || die '本地缺少有效 CA 证书。请安装 unzip 以使用发布包。'
  for url in "${mirrors[@]}"; do
    printf '下载信任材料 %s\n' "$url"
    if ! "${http[@]}" --fail --proto '=https' --proto-redir '=https' --location --max-filesize 2097152 \
      "$url" -o "$work/trust.zip"; then
      continue
    fi
    archive_ok=true
    for name in "${missing[@]}"; do
      # Read only the named certificate member. Archive paths are never written to disk.
      if ! (unzip -p "$work/trust.zip" "${members[$name]}" | head -c 32769) > "$work/candidate.der" ||
         ! pinned_cert "$work/candidate.der" DER "${pins[$name]}" "$work/$name.pem"; then
        archive_ok=false
        printf '发布包中的 %s 缺失或指纹不符。\n' "$name" >&2
        break
      fi
    done
    if [[ "$archive_ok" == true ]]; then
      return
    fi
  done
  die '找不到与生产 v3 指纹一致的证书。请核对当前 CA 和发布包。'
}

declare -A local_base=(
  [management]="$trust_dir/openbao-management-trust" [root]="$trust_dir/root-v3"
  [https]="$trust_dir/intermediates-v3/https-v3" [mtls]="$trust_dir/intermediates-v3/mtls-v3"
)
declare -A pins=([management]=$management_pin [root]=$root_pin [https]=$https_pin [mtls]=$mtls_pin)
declare -A members=(
  [management]=certs/rsa/altasci-rsa-root-ca-6130.der
  [root]=certs/pqc/altasci-pqc-root-ca-v3.der
  [https]=certs/pqc/altasci-pqc-https-issuing-ca-v3.der
  [mtls]=certs/pqc/altasci-pqc-mtls-issuing-ca-v3.der
)
declare -A issuer_ids=([https]=$https_issuer [mtls]=$mtls_issuer)

check_crl() {
  local name=$1 signer=$2 check now date_value field
  "${http[@]}" --fail --noproxy '*' "$published/$name.crl" -o "$work/online.der" ||
    die "无法从内网静态站取得 $name.crl。"
  "$openssl_bin" crl -inform DER -in "$work/online.der" -out "$work/$name-crl.pem" ||
    die "$name.crl 的 DER 格式无效。"
  check=$("$openssl_bin" crl -in "$work/$name-crl.pem" -CAfile "$signer" -verify -noout 2>&1) ||
    die "$name.crl 签名验证失败。"
  [[ "$check" == 'verify OK' ]] || die "$name.crl 签名验证失败。"
  now=$(date -u +%s)
  for field in lastupdate nextupdate; do
    date_value=$("$openssl_bin" crl -in "$work/$name-crl.pem" -noout "-$field")
    date_value=$(date -u -d "${date_value#*=}" +%s) || die "$name.crl 缺少有效更新时间。"
    if [[ "$field" == lastupdate ]]; then
      (( date_value <= now )) || die "$name.crl 尚未生效，请检查时间同步。"
    else
      (( date_value > now )) || die "$name.crl 已过期，请先更新发布点。"
    fi
  done
}

check_issuer() {
  local ca=$1 issuer_id=${issuer_ids[$1]}
  "${bao_http[@]}" --fail "$address/v1/altasci-pqc-$ca-v3/issuer/$issuer_id/der" -o "$work/online.der" ||
    die "无法从 OpenBao 读取 $ca-v3。"
  pinned_cert "$work/online.der" DER "${pins[$ca]}" "$work/online.pem" ||
    die "OpenBao 返回的 $ca-v3 与已核对的指纹不一致。"
  "${verify[@]}" -CAfile "$work/root.pem" -crl_check -CRLfile "$work/root-v3-crl.pem" "$work/$ca.pem" ||
    die "$ca-v3 证书链验证失败。"
  check_crl "$ca-v3" "$work/$ca.pem"
  cat "$work/root-v3-crl.pem" "$work/$ca-v3-crl.pem" > "$work/$ca-crls.pem"
}

if [[ "$check_only" == true ]]; then
  load_trust management root https mtls
else
  [[ -t 0 && -t 2 ]] || die '交互签发需要终端。'
  printf '%s\n' '1) HTTPS 服务端' '2) mTLS 服务端' '3) mTLS 客户端' >&2
  IFS= read -r -p '选择证书用途 [1] ' choice
  case "${choice:-1}" in
    1) profile=https; ca=https; purpose=sslserver; eku='TLS Web Server Authentication'; default_ttl=30d ;;
    2) profile=mtls-server; ca=mtls; purpose=sslserver; eku='TLS Web Server Authentication'; default_ttl=7d ;;
    3) profile=mtls-client; ca=mtls; purpose=sslclient; eku='TLS Web Client Authentication'; default_ttl=24h ;;
    *) die '请选择 1、2 或 3。' ;;
  esac
  load_trust management root "$ca"
fi

health=$("${bao_http[@]}" --fail "$address/v1/sys/health") || die '无法通过受信 HTTPS 访问 OpenBao 管理端。'
jq -e --arg cluster "$cluster" \
  '.version == "2.7.4" and .cluster_id == $cluster and .initialized == true and .sealed == false' \
  <<<"$health" >/dev/null || die 'OpenBao 版本、集群 ID 或运行状态与生产 v3 不符。'
"${verify[@]}" -check_ss_sig -CAfile "$work/root.pem" "$work/root.pem" || die '业务根证书验证失败。'
check_crl root-v3 "$work/root.pem"
if [[ "$check_only" == true ]]; then
  check_issuer https
  check_issuer mtls
  printf 'OpenBao 集群、业务根、两个 TLS 签发者及已发布 CRL 均已验证。\n'
  exit 0
fi
check_issuer "$ca"

if [[ "$profile" == mtls-client ]]; then
  printf '输入具体 DNS 子域（多个用空格分隔），或一个 SPIFFE URI，如 spiffe://altasci.com/team/worker。\n' >&2
else
  printf '输入 DNS 子域，例如 app.team.altasci.com 或 *.team.altasci.com。多个用空格分隔。\n' >&2
fi
read -r -a identities -p 'SAN: '
(( ${#identities[@]} > 0 )) || die '至少需要一个 SAN。'
dns_label='[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?'
first_label=$dns_label
if [[ "$purpose" == sslserver ]]; then
  first_label="($dns_label|\\*)"
fi
dns_pattern="^${first_label}(\\.${dns_label})*\\.altasci\\.com$"
spiffe_pattern='^spiffe://altasci\.com(/[A-Za-z0-9_.-]+)+$'
declare -A seen=()
csr_san=
expected_san=
for identity in "${identities[@]}"; do
  dns=${identity,,}
  if [[ "$dns" =~ $dns_pattern && ${#dns} -le 253 ]]; then
    san="DNS:$dns"
  elif [[ "$profile" == mtls-client && ${#identities[@]} -eq 1 && "${#identity}" -le 2048 &&
          "$identity" =~ $spiffe_pattern && "$identity/" != *'/./'* && "$identity/" != *'/../'* ]]; then
    san="URI:$identity"
  else
    die "此用途不允许 SAN $identity"
  fi
  [[ -z "${seen[$san]:-}" ]] || die "SAN 重复 $san"
  seen[$san]=1
  csr_san+="${csr_san:+,}$san"
  expected_san+="${expected_san:+, }$san"
done

IFS= read -r -p "有效期，整数加 d/h/m/s [${default_ttl}] " duration
duration=${duration:-$default_ttl}
[[ "$duration" =~ ^([1-9][0-9]{0,7})([dhms])$ ]] || die '请输入类似 30d、24h、90m 或 300s 的有效期。'
count=${BASH_REMATCH[1]}
case "${BASH_REMATCH[2]}" in
  d) seconds=$((count * 86400)) ;;
  h) seconds=$((count * 3600)) ;;
  m) seconds=$((count * 60)) ;;
  s) seconds=$count ;;
esac
(( seconds <= 31535999 )) || die '有效期必须严格小于 365 天。'
if (( seconds <= 120 )); then
  printf '这张证书有效期很短。请确认 CA 管理员已应用短 TTL 角色更新。\n' >&2
fi
issuer_end=$("$openssl_bin" x509 -in "$work/$ca.pem" -noout -enddate)
issuer_end=$(date -u -d "${issuer_end#*=}" +%s)
(( $(date -u +%s) + seconds < issuer_end )) || die '所请求的到期时间须早于中间 CA 的到期时间。'

username="pki-$ca-operator"
role="altasci-pqc-$ca-v3/cel/sign/approved-$profile"
if [[ -z "$output_base" ]]; then
  default_output="$HOME/.local/state/altasci-pqc/issued"
  IFS= read -r -p "保存目录 [$default_output] " output_base
  output_base=${output_base:-$default_output}
fi
case "$output_base" in
  \~) output_base=$HOME ;;
  \~/*) output_base="$HOME/${output_base:2}" ;;
  /*) ;;
  *) output_base="$PWD/$output_base" ;;
esac
printf '用途 %s\nSAN %s\n有效期 %s（%s 秒）\n账号 %s\n输出目录 %s\n' \
  "$profile" "$expected_san" "$duration" "$seconds" "$username" "$output_base"
printf '脚本会在此机器生成未加密的 ML-DSA-87 私钥，权限为 0600。\n' >&2
IFS= read -r -p '确认已核对申请并签发？[y/N] ' answer
[[ "$answer" == y || "$answer" == Y ]] || exit 0

mkdir -p -- "$output_base"
out=$(mktemp -d "$output_base/$profile.XXXXXXXX")
[[ "$(stat -c '%a' -- "$out")" == 700 ]] || die '输出目录不支持 0700 权限。请改用 Linux 本地文件系统。'
"$openssl_bin" req -new -newkey ML-DSA-87 -noenc -keyout "$out/leaf.key" -out "$out/leaf.csr" \
  -subj '/O=AltasCI Inc' -addext "subjectAltName=$csr_san"
chmod 0600 -- "$out/leaf.key"
[[ "$(stat -c '%a' -- "$out/leaf.key")" == 600 ]] || die '私钥权限无法设为 0600。'
"$openssl_bin" req -in "$out/leaf.csr" -verify -noout
"$openssl_bin" req -in "$out/leaf.csr" -noout -pubkey > "$work/csr.pub"

IFS= read -rs -p "OpenBao 账号 $username 的密码: " password
printf '\n' >&2
[[ -n "$password" ]] || die '密码为空。'
auth=$(printf '%s' "$password" | jq -Rs '{password:.}' |
  "${bao_http[@]}" --fail -H 'Content-Type: application/json' --data-binary @- \
    "$address/v1/auth/altasci-pqc-ops-v3/login/$username") || die 'OpenBao 登录失败。'
unset password
token=$(jq -er '.auth.client_token | strings | select(length > 0 and test("^[A-Za-z0-9_.-]+$"))' <<<"$auth") ||
  die 'OpenBao 未返回有效的会话令牌。'
jq -e --arg policy "altasci-pqc-$ca-operator-v3" '.auth.policies | sort == ([$policy, "default"] | sort)' \
  <<<"$auth" >/dev/null || die '当前账号的策略与所选 CA 岗位不符。'
unset auth

jq -n --rawfile csr "$out/leaf.csr" --arg ttl "${seconds}s" '{csr:$csr,ttl:$ttl}' > "$work/request.json"
sign_attempted=true
if ! "${bao_http[@]}" --fail-with-body --header @<(printf 'X-Vault-Token: %s\n' "$token") \
    -H 'Content-Type: application/json' --data-binary @"$work/request.json" \
    "$address/v1/$role" -o "$work/response.json"; then
  jq -c '.errors // empty' "$work/response.json" 2>/dev/null >&2 || true
  die 'OpenBao 签发请求失败。'
fi
jq -er '.data.certificate | strings | select(startswith("-----BEGIN CERTIFICATE-----"))' \
  "$work/response.json" > "$work/leaf.pem" || die '签发响应中没有叶证书。'
serial=$(jq -er '.data.serial_number | strings | select(test("^[0-9a-fA-F]{2}(:[0-9a-fA-F]{2})*$"))' \
  "$work/response.json") || die '签发响应缺少有效序列号。'
printf 'OpenBao 已返回序列号 %s，正在核验。\n' "$serial"

"$openssl_bin" x509 -in "$work/leaf.pem" -noout -pubkey > "$work/leaf.pub"
cmp -s "$work/csr.pub" "$work/leaf.pub" || die '证书公钥与 CSR 不一致。'
openssl_serial=$("$openssl_bin" x509 -in "$work/leaf.pem" -noout -serial)
serial=${serial,,}
[[ "${openssl_serial,,}" == "serial=${serial//:/}" ]] || die '证书序列号与签发响应不一致。'
verified_chain=$("${verify[@]}" -show_chain -purpose "$purpose" -CAfile "$work/root.pem" -untrusted "$work/$ca.pem" \
  -crl_check_all -CRLfile "$work/$ca-crls.pem" "$work/leaf.pem") || die '叶证书链或吊销状态验证失败。'
[[ "$verified_chain" == *$'\ndepth=2: '* ]] || die '证书链中缺少指定的中间 CA。'
san_value=$("$openssl_bin" x509 -in "$work/leaf.pem" -noout -ext subjectAltName | sed '1d; s/^[[:space:]]*//')
eku_value=$("$openssl_bin" x509 -in "$work/leaf.pem" -noout -ext extendedKeyUsage | sed '1d; s/^[[:space:]]*//')
[[ "$san_value" == "$expected_san" && "$eku_value" == "$eku" ]] || die '签发的 SAN 或 EKU 与申请不一致。'
key_usage=$("$openssl_bin" x509 -in "$work/leaf.pem" -noout -ext keyUsage | sed '1d; s/^[[:space:]]*//')
leaf_text=$("$openssl_bin" x509 -in "$work/leaf.pem" -noout -text)
[[ "$key_usage" == 'Digital Signature' && "$leaf_text" == *'Signature Algorithm: ML-DSA-87'* &&
   "$leaf_text" == *'CA:FALSE'* ]] || die '叶证书密钥用途、签名算法或 CA 约束不符合预期。'
not_before=$("$openssl_bin" x509 -in "$work/leaf.pem" -noout -startdate)
not_after=$("$openssl_bin" x509 -in "$work/leaf.pem" -noout -enddate)
start=$(date -u -d "${not_before#*=}" +%s)
end=$(date -u -d "${not_after#*=}" +%s)
(( end - start == seconds && end < issuer_end )) || die '证书实际有效期与申请不一致。'

cp -- "$work/leaf.pem" "$work/root.pem" "$out/"
cp -- "$work/$ca.pem" "$out/issuer.pem"
cp -- "$work/$ca-crls.pem" "$out/crls.pem"
cat "$out/leaf.pem" "$out/issuer.pem" > "$out/fullchain.pem"
jq -n --arg profile "$profile" --arg issuer "${issuer_ids[$ca]}" --arg serial "$serial" \
  --arg sans "$expected_san" --argjson start "$start" --argjson end "$end" \
  '{profile:$profile,issuer_id:$issuer,serial_number:$serial,san:$sans,
    not_before:($start|todateiso8601),not_after:($end|todateiso8601)}' > "$out/issuance.json"
verified=true
printf '证书已验证并保存到 %s\n' "$out"
printf '部署使用 fullchain.pem 和 leaf.key。客户端信任根见 root.pem。\n'
cat "$out/issuance.json"
