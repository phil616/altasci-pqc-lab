# OpenBao 2.7.4 私有后量子 PKI 运维手册

AltasCI-PQC 已建环境的 Web UI 路径、挂载与角色见 [AltasCI-PQC 值班操作手册](altasci-pqc-daily.md)。

本手册覆盖两台独立的 OpenBao 2.7.4 实例。根实例只在根仪式中启动，在线实例负责业务证书。新实例按 [安装步骤](../README.md) 准备二进制。现有 2.7.4 集群可从「初始化 PKI」开始，在已接入的管理认证和 TLS 配置下创建一个专用挂载。以下命令假定目标为根命名空间，且每台实例使用 `pki` 挂载。已有同名挂载时，先核对签发者、角色和证书存量，再选用新的挂载路径并相应修改命令。

| 项目 | 本手册示例 |
| --- | --- |
| 管理地址 | 根仪式在本机回环地址进行。在线实例使用运维网段中的独立 HTTPS 地址。 |
| 证书发布点 | 独立内网静态 HTTP 服务，例如 `http://pki-pub.example.test/pki`。根证书指纹通过可信渠道校验。证书与 CRL 由各自 CA 签名，客户端仍需校验签名、有效期和 CRL 新鲜度。 |
| 业务命名 | `svc.example.test` 为示例私有后缀。`api.svc.example.test` 为示例业务证书。 |
| 证书参数 | 根 ML-DSA-87、`pathLen=1`、`43800h`。中间 ML-DSA-65、`pathLen=0`、`8760h`。叶默认 `24h`、最长 `72h`。这些是可调整的示例值。 |
| 管理权限 | 根密钥保管人与签发审批人完成根仪式。PKI 管理员处理 issuer 和 role，应用身份仅签自己的 CSR，吊销操作员处理叶吊销，发布身份写入公开证书和 CRL 目录。 |

在独立 Bash 中逐段执行。需要 Bash、OpenSSL 3.5+、使用 OpenSSL 的 curl、`jq` 和 GNU coreutils。提供的 API 函数要求目标支持 TLS 1.3 和 `MLKEM1024`。现有端点尚未启用该组时，先在专用实例演练，现网通过既有已批准的管理通道发出对应 API 请求。每次操作先确认目标 URL、信任文件、令牌归属以及变更单。`$WORK` 存放现场文件，权限为 `0700`；`$PUB_DIR` 是静态服务的发布目录，只放证书和 CRL。不同主机之间通过审批的文件交接流程传递公开文件和 CSR。[命令演练记录](operations-test-2026-12-20.log)

```bash
set -euo pipefail
umask 077
source ./scripts/pki-ops.sh
WORK=$(mktemp -d)
```

填写实际值。测试环境可将这些值指向回环地址。切换主机或角色时，同时替换这三个变量。初次 TLS 引导时 `BAO_CA` 为从可信渠道取得并核实指纹的自签名引导证书。正式 TLS 启用后改为私有根证书。`BAO_HEADER` 为权限 `0600` 的文件，内容来自实际认证返回的令牌。对已解封的实例可直接执行下段；新实例先填写 `BAO_URL` 和 `BAO_CA`，完成第 1、2 节后再写入令牌并检查 active 状态。

```bash
export BAO_URL='https://bao.example.test:8200'
export BAO_CA='/secure/trust/openbao-root.pem'
export BAO_HEADER="$WORK/operator.header"
IFS= read -rs -p 'OpenBao token: ' token; printf '\n'
printf 'X-Vault-Token: %s\n' "$token" > "$BAO_HEADER"
unset token
pki_wait_active
```

## 从空实例开始

已有初始化记录或已存在数据时，执行状态核对和解封即可。根与在线实例使用独立数据目录、独立 Raft 节点标识和独立初始化材料。[OpenBao 初始化 API](https://openbao.org/docs/api/system/init/) · [解封 API](https://openbao.org/docs/api/system/unseal/)

### 1. 建立管理 HTTPS

在实例的专用服务用户下运行。为每台实例生成独立的短期引导证书，`API_HOST` 填入运维实际连接的 DNS 名，`API_SAN` 填写匹配的 `DNS:名称` 或 `IP:地址`。以下方案用于独立单节点 Raft。生产已有服务和配置管理时，将验证过的地址、路径和 TLS 参数纳入该服务，在线实例的绑定地址限于实际管理网。根实例将 `BIND_IP` 设为回环地址，并从本机进入根仪式。

```bash
# 由部署人填写，STATE 须是服务用户可写的专用目录
STATE='/var/lib/openbao-pqc'
NODE_ID='pqc-issuing-01'
API_HOST='bao.example.test'
API_SAN='DNS:bao.example.test'
BIND_IP='127.0.0.1'
PORT=8200
CLUSTER_PORT=$((PORT + 1))
install -d -m 0700 "$STATE" "$STATE/raft" "$STATE/tls"

openssl genpkey -algorithm ML-DSA-65 -provparam ml-dsa.output_formats=seed-only \
  -out "$STATE/tls/server.key"
openssl req -new -x509 -key "$STATE/tls/server.key" -out "$STATE/tls/server.pem" -days 7 \
  -subj "/CN=$API_HOST" -addext "subjectAltName=$API_SAN" \
  -addext 'basicConstraints=critical,CA:FALSE'
openssl x509 -in "$STATE/tls/server.pem" -noout -sha256 -fingerprint

cat > "$STATE/bao.hcl" <<EOF
api_addr = "https://$API_HOST:$PORT"
cluster_addr = "https://$BIND_IP:$CLUSTER_PORT"
ui = false
storage "raft" {
  path = "$STATE/raft"
  node_id = "$NODE_ID"
}
listener "tcp" {
  address = "$BIND_IP:$PORT"
  cluster_address = "$BIND_IP:$CLUSTER_PORT"
  tls_cert_file = "$STATE/tls/server.pem"
  tls_key_file = "$STATE/tls/server.key"
  tls_min_version = "tls13"
  tls_max_version = "tls13"
  tls_key_exchange_preferences = ["MLKEM1024"]
}
audit "file" "pki-audit" {
  options { file_path = "$STATE/audit.log" }
}
EOF
bao version
bao server -config="$STATE/bao.hcl"
```

前台启动用于首次检查，后续通过该主机已有的服务管理器运行并设置受控重启。若从另一台机器连接，需要将 `BIND_IP` 改成目标接口，并用能解析到该接口的 `API_HOST`。确认 OpenBao 输出版本为 `v2.7.4`，从管理机比对引导证书 SHA-256 指纹并完成验证握手。根实例可长期使用受控分发的独立引导证书，线上服务的 TLS 证书在完成 CA 初始化后替换为正式叶证书。[TCP listener](https://openbao.org/docs/configuration/listener/tcp/) · [声明式审计](https://openbao.org/docs/configuration/audit/)

### 2. 初始化与解封

在另一终端设置 `BAO_URL` 和 `BAO_CA`，并加载手册开头的 Bash 函数。每台全新实例执行一次初始化。本例演练用 3 份、门限 2。先准备接收密钥份额和初始 root token 的保管渠道，`init.json` 同时包含全部初始秘密，完成交接后按现场保密流程清理工作副本。对已有实例保留既有门限与认证方式。

```bash
pki_public sys/init | jq -e '.initialized == false'
printf '%s' '{"secret_shares":3,"secret_threshold":2}' |
  pki_public sys/init --request PUT --header 'Content-Type: application/json' \
    --data-binary @- > "$WORK/init.json"
jq -e '(.keys_base64 | length) == 3 and (.root_token | length) > 0' "$WORK/init.json" >/dev/null
```

每位保管人分别在受控终端执行。第一份应显示 `sealed=true` 且 `progress=1`，达到门限后应显示 `sealed=false`。根与在线集群使用各自份额。不要开启 Shell xtrace。

```bash
read -rs -p 'OpenBao unseal share: ' share; printf '\n'
printf '%s' "$share" | pki_unseal
unset share
```

达到门限后核对实例健康与审计，以现有管理员凭据进入下一节。新环境仅在引导期间使用初始 root token，岗位分权后用本组织已验收的登录方式取得角色令牌。

```bash
pki_wait_active
pki_api GET sys/audit | jq -e '(.data["pki-audit/"] // .["pki-audit/"]).type == "file"'
```

## 初始化 PKI

### 3. 根实例生成根证书

在根终端设置自己的 `BAO_URL`、`BAO_CA`、`BAO_HEADER`。`PUB_URL` 为静态目录外部地址，末尾不带斜杠。同一根证书与根 CRL 的文件名保持固定。

```bash
PUB_URL='http://pki-pub.example.test/pki'
printf '%s' '{"type":"pki","config":{"max_lease_ttl":"43800h"}}' | pki_write sys/mounts/pki
jq -n --arg url "$PUB_URL" '{issuing_certificates:[($url+"/root-v1.der")],
  crl_distribution_points:[($url+"/root-v1.crl")]}' | pki_write pki/config/urls >/dev/null
printf '%s' '{"expiry":"720h","ocsp_disable":true}' | pki_write pki/config/crl >/dev/null
printf '%s' '{"common_name":"Private PQC Root CA v1","issuer_name":"root-v1",
  "key_name":"root-v1-key","key_type":"mldsa","key_bits":87,"ttl":"43800h",
  "max_path_length":1,"exclude_cn_from_sans":true}' |
  pki_write pki/root/generate/internal > "$WORK/root.json"
jq -e '.data.private_key == null' "$WORK/root.json" >/dev/null
jq -er '.data.certificate' "$WORK/root.json" > "$WORK/root.pem"
openssl verify -check_ss_sig -no-CApath -no-CAstore -CAfile "$WORK/root.pem" "$WORK/root.pem"
openssl x509 -in "$WORK/root.pem" -noout -sha256 -fingerprint -ext basicConstraints
```

留存根指纹并核对 `CA:TRUE, pathlen:1`。通过 `openssl x509 -text` 核实公钥和签名均为 `ML-DSA-87`。只有公开根证书进入信任分发清单。

### 4. 在线实例生成 CSR，根实例签发

在在线实例设置自己的目标和令牌，启用 `pki` 并生成中间私钥和 CSR。`ISSUER_NAME` 用作后续的文件名和受控 issuer 名称，每次换钥使用新值。

```bash
ISSUER_NAME='issuing-v1'
printf '%s' '{"type":"pki","config":{"max_lease_ttl":"9000h"}}' | pki_write sys/mounts/pki
jq -n --arg name "$ISSUER_NAME" '{common_name:("Private PQC " + $name),
  key_name:($name+"-key"),key_type:"mldsa",key_bits:65,exclude_cn_from_sans:true}' |
  pki_write pki/intermediate/generate/internal > "$WORK/$ISSUER_NAME-csr.json"
jq -e '.data.private_key == null' "$WORK/$ISSUER_NAME-csr.json" >/dev/null
jq -er '.data.csr' "$WORK/$ISSUER_NAME-csr.json" > "$WORK/$ISSUER_NAME.csr"
sha256sum "$WORK/$ISSUER_NAME.csr"
```

只将 CSR 交给根保管人。根保管人核对申请人、摘要和 CSR 内容，确认公钥为 ML-DSA-65，再在根实例签发。根侧的 `$WORK` 应已包含经核对的 CSR 和 `root.pem`。

```bash
openssl req -in "$WORK/$ISSUER_NAME.csr" -noout -verify -subject
openssl req -in "$WORK/$ISSUER_NAME.csr" -noout -text | grep -F 'Public Key Algorithm: ML-DSA-65'
jq -n --rawfile csr "$WORK/$ISSUER_NAME.csr" --arg name "$ISSUER_NAME" \
  '{csr:$csr,common_name:("Private PQC " + $name),ttl:"8760h",
    max_path_length:0,exclude_cn_from_sans:true}' |
  pki_write pki/root/sign-intermediate | jq -er '.data.certificate' > "$WORK/$ISSUER_NAME.pem"
openssl verify -no-CApath -no-CAstore -CAfile "$WORK/root.pem" "$WORK/$ISSUER_NAME.pem"
openssl x509 -in "$WORK/$ISSUER_NAME.pem" -noout -ext basicConstraints,authorityInfoAccess,crlDistributionPoints
cmp <(openssl req -in "$WORK/$ISSUER_NAME.csr" -noout -pubkey) \
    <(openssl x509 -in "$WORK/$ISSUER_NAME.pem" -noout -pubkey)
```

验收中间证书 `pathlen:0`、AIA 指向 `root-v1.der`、CDP 指向 `root-v1.crl`。把根证书和中间证书交回在线运维。按「发布与刷新 CRL」导出初始根 CRL，保存根实例快照和变更记录，随后停止根服务。

### 5. 在线导入、启用和发布

在在线实例合并签发结果及可信根，导入后要看到一个中间 issuer 与现有 key 绑定。使用中间证书唯一名称配置长期稳定的 AIA/CDP。轮换时复用本节导入步骤，在新旧链验证通过前保留当前默认 issuer。

```bash
cat "$WORK/$ISSUER_NAME.pem" "$WORK/root.pem" > "$WORK/$ISSUER_NAME-import.pem"
jq -n --rawfile certificate "$WORK/$ISSUER_NAME-import.pem" '{certificate:$certificate}' |
  pki_write pki/intermediate/set-signed > "$WORK/$ISSUER_NAME-import.json"
ISSUER_ID=$(jq -er '[.data.mapping | to_entries[] | select(.value != "" and .value != null)]
  | if length == 1 then .[0].key else error("expected one issuer with an internal key") end' \
  "$WORK/$ISSUER_NAME-import.json")
jq -n --arg name "$ISSUER_NAME" --arg url "$PUB_URL" \
  '{issuer_name:$name,leaf_not_after_behavior:"err",usage:"read-only,issuing-certificates,crl-signing",
    issuing_certificates:[($url+"/"+$name+".der")],
    crl_distribution_points:[($url+"/"+$name+".crl")]}' | pki_write "pki/issuer/$ISSUER_ID" >/dev/null
pki_api GET "pki/issuer/$ISSUER_ID" | jq -e --arg name "$ISSUER_NAME" \
  '.data | .issuer_name == $name and (.key_id | length > 0)'
```

首次安装时设置默认 issuer。若导入结果已产生 issuer 但后续失败，先查询 `pki/issuers` 和 `pki/keys`，使用原 CSR 对应的 issuer 继续配置。

```bash
jq -n --arg id "$ISSUER_ID" '{default:$id,default_follows_latest_issuer:false}' |
  pki_write pki/config/issuers >/dev/null
pki_api GET pki/config/issuers | jq -e --arg id "$ISSUER_ID" \
  '.data.default == $id and (.data.default_follows_latest_issuer | not)'
printf '%s' '{"expiry":"72h","auto_rebuild":true,"auto_rebuild_grace_period":"24h","ocsp_disable":true}' |
  pki_write pki/config/crl >/dev/null
```

### 6. 发布与刷新 CRL

根和中间各执行一次初始发布。此后根仪式定期手动更新根 CRL，在线节点可自动生成 CRL，但向独立静态服务投送仍需要运行发布任务。在吊销后及日常刷新时按本节顺序操作。根的 `PUBLISH_NAME=root-v1`、`ISSUER_REF=root-v1`、`SIGNER_PEM=$WORK/root.pem`；中间使用自己的 issuer 名称、ID 和证书。`PUB_DIR` 是发布端负责写入且 Web 服务已有读取权限的专用目录。每次只允许一个发布任务更新同一文件名。

```bash
PUBLISH_NAME="$ISSUER_NAME"
ISSUER_REF="$ISSUER_ID"
SIGNER_PEM="$WORK/$ISSUER_NAME.pem"
pki_api GET pki/crl/rotate | jq -e '.data.success == true' >/dev/null
pki_public "pki/issuer/$ISSUER_REF/crl/der" > "$WORK/$PUBLISH_NAME.crl"
openssl crl -inform DER -in "$WORK/$PUBLISH_NAME.crl" -noout \
  -verify -CAfile "$SIGNER_PEM" -lastupdate -nextupdate
openssl x509 -in "$SIGNER_PEM" -outform DER -out "$WORK/$PUBLISH_NAME.der"

# 在发布机执行，WORK 中是交接来的两份公开文件
pki_publish "$WORK/$PUBLISH_NAME.der" "$PUB_DIR/$PUBLISH_NAME.der"
pki_publish "$WORK/$PUBLISH_NAME.crl" "$PUB_DIR/$PUBLISH_NAME.crl"
curl -qfsS --noproxy '*' "$PUB_URL/$PUBLISH_NAME.crl" -o "$WORK/published-$PUBLISH_NAME.crl"
cmp "$WORK/$PUBLISH_NAME.crl" "$WORK/published-$PUBLISH_NAME.crl"
openssl crl -inform DER -in "$WORK/published-$PUBLISH_NAME.crl" -noout \
  -verify -CAfile "$SIGNER_PEM" -lastupdate -nextupdate
curl -qfsS --noproxy '*' "$PUB_URL/$PUBLISH_NAME.der" -o "$WORK/published-$PUBLISH_NAME.der"
cmp "$WORK/$PUBLISH_NAME.der" "$WORK/published-$PUBLISH_NAME.der"
```

对照当前 UTC 时间记录 `lastUpdate` 和 `nextUpdate`。根 CRL 示例有效期 30 天，安排根仪式在到期前至少 7 天更新；在线 CRL 示例有效期 72 小时，发布任务应定期从独立客户端读取实际 HTTP 地址并检查过期时间、签名和内容。应用客户端须明确配置 CRL 校验策略。有缓存时，从实际消费方路径复查最新 CRL。

## 日常签发与查询

### 7. 创建角色和签发权限

`ZONE` 填写受控业务后缀。下列角色接受非通配符的子域名、禁止 IP SAN、启用服务端认证、保留签发记录。生产多租户为不同应用单独建角色并收窄允许的名称；下面的读写策略用于一个受控签发者。

```bash
ZONE='svc.example.test'
jq -n --arg zone "$ZONE" '{issuer_ref:"default",key_type:"mldsa",key_bits:65,
  ttl:"24h",max_ttl:"72h",allowed_domains:[$zone],allow_subdomains:true,allow_bare_domains:false,
  allow_localhost:false,allow_wildcard_certificates:false,allow_ip_sans:false,no_store:false,
  key_usage:["DigitalSignature"],server_flag:true,client_flag:false}' | pki_write pki/roles/web >/dev/null
jq -n --arg policy 'path "pki/sign/web" { capabilities = ["create", "update"] }' '{policy:$policy}' |
  pki_write sys/policies/acl/pki-web-sign >/dev/null
jq -n --arg policy 'path "pki/revoke" { capabilities = ["update"] }
path "pki/certs/revoked" { capabilities = ["list"] }
path "pki/crl/rotate" { capabilities = ["read", "sudo"] }' '{policy:$policy}' |
  pki_write sys/policies/acl/pki-revoke >/dev/null
```

将策略绑定到已有的工作负载或值班身份。在演练中可由管理员创建一个 15 分钟的签发令牌。签发时令 `BAO_HEADER` 指向该角色的令牌文件。管理员终端继续保留自己的目标和凭据。

```bash
printf '%s' '{"policies":["pki-web-sign"],"no_default_policy":true,"ttl":"15m"}' |
  pki_write auth/token/create | jq -er '.auth.client_token | "X-Vault-Token: \(.)"' > "$WORK/web.header"
```

### 8. 从业务端 CSR 签发

客户端本地生成私钥并只将 CSR 交给签发权限。下面从一个专用工作目录产生新文件，续签时使用另一个新目录，并复验链与 SAN 后由业务部署任务切换证书。CA 侧 `key_bits=65` 是 CSR 最低参数集，示例明确生成 ML-DSA-65。

```bash
LEAF_DNS="api.$ZONE"
openssl genpkey -algorithm ML-DSA-65 -provparam ml-dsa.output_formats=seed-only -out "$WORK/leaf.key"
openssl req -new -key "$WORK/leaf.key" -out "$WORK/leaf.csr" \
  -subj "/CN=$LEAF_DNS" -addext "subjectAltName=DNS:$LEAF_DNS"
jq -n --rawfile csr "$WORK/leaf.csr" '{csr:$csr,ttl:"24h"}' |
  BAO_HEADER="$WORK/web.header" pki_write pki/sign/web > "$WORK/leaf.json"
jq -er '.data.certificate' "$WORK/leaf.json" > "$WORK/leaf.pem"
jq -er '.data.issuing_ca' "$WORK/leaf.json" > "$WORK/leaf-issuer.pem"
openssl verify -no-CApath -no-CAstore -CAfile "$WORK/root.pem" -untrusted "$WORK/leaf-issuer.pem" \
  -purpose sslserver -verify_hostname "$LEAF_DNS" "$WORK/leaf.pem"
cmp <(openssl req -in "$WORK/leaf.csr" -noout -pubkey) <(openssl x509 -in "$WORK/leaf.pem" -noout -pubkey)
openssl x509 -in "$WORK/leaf.pem" -noout -serial -issuer -dates -ext subjectAltName,crlDistributionPoints
cat "$WORK/leaf.pem" "$WORK/leaf-issuer.pem" > "$WORK/leaf-fullchain.pem"
```

服务端安装 `leaf-fullchain.pem` 和本地 `leaf.key`，客户端受控分发 `root.pem`。对需要让 OpenBao 生成叶密钥的场景，单独授权 `pki/issue/web`，对同一角色提交 `{"common_name":"api.svc.example.test","ttl":"24h"}`，以 `0600` 保存输出中的 `.data.private_key`，同样验证 `.data.certificate`、`.data.issuing_ca` 和公钥匹配。常用运维账户可查询挂载、默认 issuer、关联 key、角色及证书记录。

```bash
pki_api GET sys/mounts | jq -e '(.data["pki/"] // .["pki/"]).type == "pki"'
pki_api GET pki/config/issuers | jq '.data'
pki_api LIST pki/issuers | jq '.data'
pki_api LIST pki/keys | jq '.data'
pki_api GET pki/roles/web | jq '.data | {issuer_ref,key_type,key_bits,allowed_domains,max_ttl}'
pki_api LIST pki/certs | jq '.data.keys'
LEAF_SERIAL=$(pki_serial "$WORK/leaf.pem")
pki_api GET "pki/cert/$LEAF_SERIAL" | jq -er '.data.certificate' > "$WORK/leaf-inventory.pem"
cmp "$WORK/leaf.pem" "$WORK/leaf-inventory.pem"
```

在线 OpenBao 自身的 HTTPS 证书用单独的 `listener` 角色签发。将该角色的 `allowed_domains` 设置为唯一的 OpenBao DNS 名，并设置 `allow_bare_domains:true`、`allow_subdomains:false`。按本节 CSR 流程生成该 DNS 名的叶证书，先验证链、服务端用途以及 CSR 公钥，再备份旧 TLS 文件并更换 `server.pem` 为叶加中间的链、`server.key` 为配对的 seed-only 私钥。随后由服务管理器重启，客户端改用私有根信任，按第 2 节解封并核对握手。在线根切换后首次进行操作前，确认证书链中间签发者仍在服务期内。

```bash
openssl s_client -connect "$API_HOST:$PORT" -servername "$API_HOST" -verify_hostname "$API_HOST" \
  -CAfile "$BAO_CA" -no-CApath -no-CAstore -verify_return_error -tls1_3 -groups MLKEM1024 -brief </dev/null
```

## 吊销与换发 CA

### 9. 吊销叶证书

从正在使用的证书取序列号，核对 issuer、签发记录与变更单。使用吊销角色提交。之后按第 6 节发布该叶实际 issuer 的 CRL，在独立客户端从该地址获取 CRL 并检查。吊销后的叶不能靠切回默认 issuer 恢复，业务应换新证书和必要的密钥。

```bash
jq -n --arg serial "$LEAF_SERIAL" '{serial_number:$serial}' | pki_write pki/revoke |
  jq -e '.data.revocation_time > 0'
pki_api LIST pki/certs/revoked | jq -e --arg serial "$LEAF_SERIAL" '.data.keys | index($serial) != null'
```

完成第 6 节并回读最新 CRL 后，在验证端执行以下检查，预期输出 `certificate revoked`。

```bash
openssl crl -inform DER -in "$WORK/published-$PUBLISH_NAME.crl" -out "$WORK/issuer-current-crl.pem"
if result=$(openssl verify -no-CApath -no-CAstore -CAfile "$WORK/root.pem" -untrusted "$WORK/leaf-issuer.pem" \
    -crl_check -CRLfile "$WORK/issuer-current-crl.pem" "$WORK/leaf.pem" 2>&1); then
  printf 'Expected revoked certificate to fail verification\n' >&2
  exit 1
fi
grep -F 'certificate revoked' <<< "$result"
```

### 10. 轮换中间 CA 并保留回滚窗口

1. 记录当前 `pki/config/issuers` 与 `pki/config/acme` 响应，盘点固定 `issuer_ref` 的各角色，以及旧 issuer 上未到期证书和服务端链。暂停自动化签发任务的窗口由变更单指定。
2. 以 `issuing-v2` 执行第 4、5 节。沿用现有挂载，生成新密钥和 CSR，跳过再次创建挂载。此时执行第 6 节发布 v2 的文件，同时保持 v1 的原发布地址。
3. 可用管理员通过 `pki/issuer/<新ID>/sign/web` 给已批准的探针 CSR 签一张短期新链，核对 AIA/CDP 和完整链；该路径允许指定 issuer，常规应用只保留 `pki/sign/web`。继续测试从发布点下载 v1 和 v2 的 CRL。
4. 用第 5 节的默认 issuer 命令切换到 v2。对固定了 issuer 的待迁移角色，将其 `issuer_ref` 改为 v2 的 UUID，保留其它角色约束，再读取核对。用 Web UI 编辑角色或对 `/pki/roles/<角色>` 使用 JSON Patch，避免在已有角色上用只带 `issuer_ref` 的 POST。ACME 已启用时同时按照 ACME 一节更新允许列表，再用各真实调用路径签发探针。对旧链持续检查，应用证书部署任务应搭载与新叶匹配的中间链。OpenBao listener 证书若沿用 v1，在吊销 v1 前也要换到 v2 并完成管理端握手验收。[角色更新 API](https://openbao.org/docs/api/secret/pki/#create-update-role)
5. 重叠期内若出现新链兼容性问题，将默认 issuer、ACME 允许列表和已改动的固定角色恢复为切换前的值，再重新签发并部署必要的 v1 证书。已存在的 v2 叶仍使用 v2 链和 CRL。确认不再需要回滚后，为 v1 移除 `issuing-certificates` usage，保留 `read-only,crl-signing` 和原 URL。修改 issuer 的 `POST` 会重写字段，使用第 5 节完整配置并替换 `usage`。

第 4 步的 API 示例适用于固定 issuer 的角色。`NEW_ISSUER_ID` 是已经导入、发布并通过探针验收的 v2 UUID。逐个执行并核对原有 DNS、EKU 和 TTL 约束。

```bash
jq -n --arg issuer "$NEW_ISSUER_ID" '{issuer_ref:$issuer}' |
  pki_api PATCH pki/roles/web --header 'Content-Type: application/merge-patch+json' --data-binary @-
pki_api GET pki/roles/web | jq -e --arg issuer "$NEW_ISSUER_ID" '.data.issuer_ref == $issuer'
```

### 11. 吊销中间 CA

用于密钥事件或经审批的退出。先准备替代链、发布和受影响服务清单。用根实例令牌对旧中间证书的序列号调用根挂载的 `pki/revoke`，再用第 6 节生成并发布根 CRL。在线旧 issuer 同时停止签发。用旧叶和新叶各验证一次，旧验证应报告 `certificate revoked`，新验证应报告 `OK`。根 CRL 和各叶所用签发者 CRL 合并为 PEM 才能用 OpenSSL 做两级检查。

```bash
OLD_CA_SERIAL=$(pki_serial "$WORK/issuing-v1.pem")
jq -n --arg serial "$OLD_CA_SERIAL" '{serial_number:$serial}' | pki_write pki/revoke |
  jq -e '.data.revocation_time > 0'
```

根 CRL 更新后，从发布点下载根 CRL 以及被验叶证书所用中间 CA 的 CRL。对于下面的新链示例，`published-issuing-v2.crl` 与 `leaf-issuer.pem` 必须匹配。验证旧链时另取 v1 的 CRL 和中间链。

```bash
openssl crl -inform DER -in "$WORK/published-root-v1.crl" -out "$WORK/root-crl.pem"
openssl crl -inform DER -in "$WORK/published-issuing-v2.crl" -out "$WORK/new-issuer-crl.pem"
cat "$WORK/root-crl.pem" "$WORK/new-issuer-crl.pem" > "$WORK/full-crl.pem"
openssl verify -no-CApath -no-CAstore -CAfile "$WORK/root.pem" -untrusted "$WORK/leaf-issuer.pem" \
  -crl_check_all -CRLfile "$WORK/full-crl.pem" "$WORK/leaf.pem"
```

## ACME

### 12. 启用角色目录

管理员确认在线端点已换成私有 CA 签发的 HTTPS 证书。`DNS_RESOLVER` 填 OpenBao 容器或进程能访问的内网 DNS 地址与端口；`ISSUER_ID` 为此目录当前使用的 issuer。将 ACME 目录配置为仅允许 `web`，通用目录禁用，账户注册要求 EAB。该角色仍使用自身的 `issuer_ref` 选择实际签发者，变更默认 issuer 或 role 时要一并检查。已配置其它响应头时，先读取挂载配置并合并指定的 ACME 响应头。

```bash
jq -n --arg path "${BAO_URL%/}/v1/pki" '{path:$path}' | pki_write pki/config/cluster >/dev/null
printf '%s' '{"allowed_response_headers":["Last-Modified","Replay-Nonce","Link","Location"]}' |
  pki_write sys/mounts/pki/tune >/dev/null
jq -n --arg resolver "$DNS_RESOLVER" --arg id "$ISSUER_ID" '{enabled:true,allowed_roles:["web"],
  allowed_issuers:[$id],default_directory_policy:"forbid",eab_policy:"always-required",
  dns_resolver:$resolver}' | pki_write pki/config/acme >/dev/null
pki_public pki/roles/web/acme/directory | jq -e '.meta.externalAccountRequired and (.newOrder | startswith("https://"))'
printf '%s' '{}' | pki_write pki/roles/web/acme/new-eab | jq -ce '.data | {id,key}' > "$WORK/eab.json"
```

按每个 ACME 客户端单独提供一份 EAB，使用保密渠道交付，客户完成注册后保管账户密钥。DNS-01 需要从 OpenBao 的解析器视角看到 TXT 记录。生产 DNS 的权限收窄到允许的 `_acme-challenge.<名称>` TXT 记录，且 DNS 凭据与 OpenBao 签发权限分别管理。客户端端到端命令见 [ACME DNS-01 客户端手册](acme-operator.md)。[OpenBao ACME API](https://openbao.org/docs/api/secret/pki/#acme-certificate-issuance)

## 值班与恢复

| 情况 | 下一步 |
| --- | --- |
| `sealed=true` | 确认目标实例、当前 TLS 证书和节点状态，按门限解封。已有实例无需重新初始化。 |
| `403 permission denied` | 确认请求用的令牌文件、挂载路径、命名空间与角色权限；签发身份不承担吊销。 |
| 签发返回域名或算法错误 | 读 `pki/roles/web`，核对 CSR 的 SAN 和 ML-DSA 参数集，按审批流程纠正 CSR 或角色。 |
| ACME 订单停在 `pending` | 从 OpenBao 所在网络向所配置的解析器查 `_acme-challenge.<域名>` 的 TXT；复查 EAB 绑定的目录、角色及 `Replay-Nonce` 响应头。通用目录被策略禁用时本版本会返回 HTTP 500 和策略错误。 |
| 旧证书客户端突然失败 | 检查服务端所送中间链、证书内原始 CDP、从客户端取到的 CRL 与 `nextUpdate`，核对是否确已吊销。切换默认 issuer 不会修改已签发证书。 |
| ML-DSA OCSP 返回 500 | 2.7.4 实测 OCSP 签名失败，保留 `ocsp_disable:true`，使用客户端已验收的 CRL 流程。 |

### 13. Raft 快照与恢复验收

用具备 `sys/storage/raft/snapshot` 读权限的岗位身份分别备份根和在线实例。健康的单节点或当前活动节点上执行。使用独立、受保护的备份目标，单独保存配置、TLS 密钥材料和解封份额的保管记录。快照含 CA 存储状态，按秘密材料归档。超时时检查状态和存储，留存失败记录后重试。

```bash
SNAPSHOT="$WORK/raft-$(date -u +%Y%m%dT%H%M%SZ).snap"
BAO_REQUEST_TIMEOUT=300 pki_api GET sys/storage/raft/snapshot --output "$SNAPSHOT"
tar -tzf "$SNAPSHOT"
sha256sum "$SNAPSHOT" > "$SNAPSHOT.sha256"
sha256sum -c "$SNAPSHOT.sha256"
```

恢复演练使用独立、隔离的目标。确认目标的地址、TLS 指纹与快照来源，保留源集群的解封份额或原 Auto Unseal 能力。初始化恢复目标前，复制源的声明式审计设备定义，**设备名和 `file_path` 必须相同**，并在恢复主机上提前建立该可写路径。演练曾在审计路径不一致时出现 `modifications to audit devices are not allowed`，此时实例无法进入 active；应匹配源定义后重启解封。隔离主机可以使用相同绝对路径、独立文件系统。[声明式审计](https://openbao.org/docs/configuration/audit/)

恢复到用临时份额初始化的空集群时，`snapshot-force` 会绕过密钥匹配检查。下列命令只针对隔离目标。恢复完成后重启该目标，使用**源**集群的解封份额和来源匹配的认证凭据。按快照时点核对默认 issuer、证书、吊销列表和一次受限签发结果；再从发布点核对 CRL，避免把快照之后已发生的吊销当作已恢复数据。[Raft 快照 API](https://openbao.org/docs/api/system/storage/raft/)

```bash
# 仅针对已确认的隔离练习目标，BAO_URL、BAO_CA、BAO_HEADER 均指向该目标
sha256sum -c "$SNAPSHOT.sha256"
BAO_REQUEST_TIMEOUT=300 pki_api POST sys/storage/raft/snapshot-force --data-binary "@$SNAPSHOT"
```

### 14. 交班记录

记录当前默认 issuer、每个仍服务的 issuer、根与在线 CRL 的 `nextUpdate`、快照摘要与时间、最近一次测试序列号、根仪式下次窗口和未完成的业务换发。每次变更保留实际客户端验链输出和发布点回读结果。正式接流前以生产同构的客户端、代理、DNS 解析和发布服务重复该链路。
