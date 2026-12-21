# AltasCI-PQC 值班操作手册

适用于已经建好的 AltasCI-PQC。运维人员从内网 [OpenBao Web UI](https://secret.internal.altasci.com/) 登录，使用组织分配的岗位身份。浏览器与命令行应信任运维团队分发的管理端证书。验证业务叶证书时，使用单独分发并核对过指纹的 AltasCI-PQC 根证书 `root-v1.pem`。两种信任材料各有用途。[CA 指纹与部署记录](altasci-pqc.md#证书层级)

## 1. 值班检查

| 申请用途 | 在线挂载 | 已验收的角色和名称 | 预期签发者及用途 |
| --- | --- | --- | --- |
| HTTPS | `altasci-pqc-https` | `https-test`，`pqc-test.altasci.com` | `https-v1`，`serverAuth` |
| mTLS 服务端 | `altasci-pqc-mtls` | `mtls-test-server`，`mtls-server.pqc.test` | `mtls-v1`，`serverAuth` |
| mTLS 客户端 | `altasci-pqc-mtls` | `mtls-test-client`，`mtls-client.pqc.test` | `mtls-v1`，`clientAuth` |
| 通用用途 | `altasci-pqc-general` | 依业务审批新建专用角色 | `general-v1` 当前仅有读取与 CRL 签名用途 |

测试角色仅用于表中名称。业务申请先确认本业务的角色、批准的 SAN 和用途。值班员需要具备对应挂载和角色的读取及 CSR 签发权限。吊销、CRL 刷新和静态文件发布由获授权的岗位处理。若界面中看不到挂载或签发按钮，先核对命名空间与 ACL。专用自动化身份可仅有对应 `sign/<role>` 的签发权限。[角色配置和签发接口](https://openbao.org/docs/api/secret/pki/#sign-certificate)

从 Web UI 顶栏打开 **Web CLI**，逐条执行。下列为 HTTPS 示例，mTLS 用表中挂载、issuer 和角色替换。

```text
read -format=json sys/seal-status
read -format=json altasci-pqc-https/config/issuers
read -format=json altasci-pqc-https/issuer/https-v1
read -format=json altasci-pqc-https/roles/https-test
read -format=json altasci-pqc-https/config/crl
```

要求实例已初始化且 `sealed=false`。核对 issuer 未吊销、`usage` 包含 `issuing-certificates`、AIA/CDP 指向对应版本的文件，并检查角色 `issuer_ref` 指向预期 issuer。角色使用 `default` 时，按 `config/issuers` 返回的 UUID 确认实际签发者。核对角色的 SAN 范围、TTL、EKU、`key_type=mldsa` 和 `key_bits=65`。需要签发后按序列号查找的证书，角色须保留记录（`no_store=false`）。发现实例密封、签发者不匹配或角色范围不符时，联系对应管理员处理。

## 2. 签发与续签

1. 记录工单、业务身份、批准的 SAN、证书用途和有效期。在工作负载或指定的密钥保管环境内生成密钥与 CSR。每次签发在新的专用目录执行。工单与 Web UI 只接收公开 CSR。

   ```bash
   umask 077
   name=pqc-test.altasci.com
   openssl genpkey -algorithm ML-DSA-65 -provparam ml-dsa.output_formats=seed-only -out leaf.key
   openssl req -new -key leaf.key -out leaf.csr -subj "/CN=$name" \
     -addext "subjectAltName=DNS:$name"
   openssl req -in leaf.csr -verify -noout -text
   ```

2. 在 **Secrets Engines → 对应挂载 → Roles → 对应角色 → Sign Certificate** 上传或粘贴 `leaf.csr`。填写批准的 CN，格式选 PEM，TTL 使用已核对过的角色默认值或工单批准值。保存返回的叶证书为 `leaf.pem`，记录签发序列号。提交超时后先查询已有记录再决定是否重试，每次成功签发会产生新的序列号。[2.7.4 Web UI 签发入口](https://github.com/openbao/openbao/blob/v2.7.4/ui/lib/pki/addon/components/page/pki-role-details.hbs)

   若 API Explorer 显示 `No operations defined in spec!`，可用前述角色页面，或用下面的 HTTPS API 签发。命令适用于根命名空间，其他命名空间使用现场配置的命名空间请求头。提前将 `BAO_CA` 设为经核对的管理端信任 PEM。管理端若配置了仅允许 `MLKEM1024`，先设置 `export PQC_ONLY=1`，使用支持该组的 OpenSSL 版 curl。OpenBao 2.7.4 的本地 `bao write` 在仅允许该组的隔离节点上未能完成握手。

   ```bash
   (
     set -euo pipefail
     umask 077
     : "${BAO_CA:?先设置为可信管理端 PEM 路径}"
     bao_url=https://secret.internal.altasci.com
     name=pqc-test.altasci.com
     tls_options=()
     if [[ "${PQC_ONLY:-0}" == 1 ]]; then
       tls_options=(--tlsv1.3 --tls-max 1.3 --curves MLKEM1024)
     fi
     header=$(mktemp)
     trap 'rm -f -- "$header"' EXIT
     IFS= read -rs -p 'OpenBao 签发令牌: ' token
     printf '\n'
     printf 'X-Vault-Token: %s\n' "$token" > "$header"
     unset token
     jq -n --rawfile csr leaf.csr --arg name "$name" '{csr:$csr,common_name:$name,format:"pem"}' |
       curl -qfsS --noproxy '*' --max-time 30 --cacert "$BAO_CA" "${tls_options[@]}" \
         --header "@$header" --header 'Content-Type: application/json' --data-binary @- \
         "$bao_url/v1/altasci-pqc-https/sign/https-test" > leaf.json
     jq -er '.data.certificate' leaf.json > leaf.pem
     jq -er '.data.serial_number' leaf.json
   )
   ```

   [PKI 签发 API](https://openbao.org/docs/api/secret/pki/#sign-certificate)

3. 按下节验收并部署新证书。续签按同一流程申请新证书，确认服务实际加载新序列号和新中间链后，按变更窗口退出旧证书。因私钥泄露换发时，使用新私钥，并按吊销流程处置旧证书。

## 3. 验证与交付

在含 `leaf.pem`、`leaf.csr` 和可信 `root-v1.pem` 的工作目录中运行以下命令。示例使用 HTTPS 角色。mTLS 使用相应的 `name`、`issuer`，客户端角色还应将 `purpose` 设为 `sslclient`。如已轮换，使用叶证书实际 AIA/CDP 所对应的 issuer，核对变更记录中的指纹。

```bash
(
  set -euo pipefail
  name=pqc-test.altasci.com
  issuer=https-v1
  purpose=sslserver
  base=http://pki.internal.altasci.com/altasci-pqc

  curl -qfsS --max-time 10 "$base/$issuer.der" -o issuer.der
  openssl x509 -inform DER -in issuer.der -out issuer.pem
  openssl x509 -in issuer.pem -noout -sha256 -fingerprint
  curl -qfsS --max-time 10 "$base/root-v1.crl" -o root.crl
  curl -qfsS --max-time 10 "$base/$issuer.crl" -o issuer.crl
  openssl crl -inform DER -in root.crl -CAfile root-v1.pem -verify -noout -lastupdate -nextupdate
  openssl crl -inform DER -in issuer.crl -CAfile issuer.pem -verify -noout -lastupdate -nextupdate
  openssl crl -inform DER -in root.crl -outform PEM -out chain-crls.pem
  openssl crl -inform DER -in issuer.crl -outform PEM >> chain-crls.pem

  openssl req -in leaf.csr -noout -pubkey > csr.pub.pem
  openssl x509 -in leaf.pem -noout -pubkey > leaf.pub.pem
  cmp csr.pub.pem leaf.pub.pem
  openssl verify -no-CApath -no-CAstore -CAfile root-v1.pem -untrusted issuer.pem \
    -purpose "$purpose" -verify_hostname "$name" -crl_check_all -CRLfile chain-crls.pem leaf.pem
  openssl x509 -in leaf.pem -noout -serial -issuer -dates \
    -ext subjectAltName,extendedKeyUsage,keyUsage,authorityInfoAccess,crlDistributionPoints
  openssl x509 -in leaf.pem -noout -text | grep -E 'Public Key Algorithm|Signature Algorithm'
  cat leaf.pem issuer.pem > leaf-fullchain.pem
)
```

交付前须看到两份 CRL 均为 `verify OK` 且在有效期内，证书验证输出 `leaf.pem: OK`。逐项对照签发者指纹、全部 SAN、唯一 EKU、ML-DSA-65 公钥和签名、AIA/CDP 及有效期。在密钥保管端用 `openssl pkey -in leaf.key -pubout | cmp - leaf.pub.pem` 核对实际部署私钥。服务端或 mTLS 客户端加载 `leaf-fullchain.pem` 及配对的私钥，根通过独立渠道作为信任锚分发。从实际业务连接验证 TLS 1.3、`MLKEM1024`、对端身份和 CRL 策略，再记录部署后观察到的序列号。[AltasCI-PQC TLS 验收记录](altasci-pqc.md#mtls-验收)

## 4. 查询、吊销和发布 CRL

1. 从在用证书或签发记录取得冒号分隔的十六进制序列号，并确认原签发挂载。在 Web CLI 把下列命令中的 `<serial>` 替换为该序列号，核对返回证书的序列号、SAN、issuer 和工单。若查不到，先确认挂载、签发记录保留和证书来源。

   ```text
   read -format=json altasci-pqc-https/cert/<serial>
   ```

2. 获授权的吊销操作员使用原挂载提交吊销。下列是 HTTPS 示例。预期响应带有 `revocation_time`，随后可在吊销清单中看到该序列号。因吊销不可逆，提交前再次对照工单和在用序列号。

   ```text
   write -format=json altasci-pqc-https/revoke serial_number=<serial>
   list altasci-pqc-https/certs/revoked
   read -format=json altasci-pqc-https/crl/rotate
   ```

3. 确认刷新返回 `data.success=true`。在已验证管理端 HTTPS 的浏览器中，从 `https://secret.internal.altasci.com/v1/altasci-pqc-https/issuer/https-v1/crl/der` 下载 DER 文件。示例针对 `https-v1`，轮换后按被吊销叶实际指向的 issuer 选择 URL。用已核对过的中间证书执行 `openssl crl -inform DER -in https-v1.crl -CAfile https-v1.pem -verify -noout -lastupdate -nextupdate`。由发布岗位在静态站点原子更新叶 CDP 对应文件。[刷新 CRL](https://openbao.org/docs/api/secret/pki/#rotate-crls) · [读取 issuer CRL](https://openbao.org/docs/api/secret/pki/#read-issuer-crl) · [原子发布步骤](operations-runbook.md#6-发布与刷新-crl)

4. 从独立客户端按原 CDP 回读并比对新文件。用上一节的根和中间 CRL 做整链验证，被吊销叶应报告 `certificate revoked`，一张未吊销的对照叶仍应返回 `OK`。归档序列号、发布文件摘要、`nextUpdate` 和客户端复验结果。

首次交班时指定每个 CRL 的刷新和发布责任人。在线 CRL 按 `nextUpdate` 排期，在到期前完成刷新、发布和回读。静态站点文件需要独立发布，即使 OpenBao 已生成新 CRL。根 CRL 由根保管岗位按根仪式排期刷新。通用 CA 即使暂不签发，也应监测已发布 CRL 的新鲜度。

## 5. CA 管理与交接

- **角色管理**：由 PKI 管理员记录变更前配置，按照业务用途建立专用角色并验收允许与拒绝样例。更新已有角色时，使用 Web UI 编辑后重新读取完整配置，或使用 API `PATCH` 更新指定字段。CLI `bao write` 使用 POST，未带的配置字段可能回到默认值。[修改 PKI 角色](https://openbao.org/docs/api/secret/pki/#create-update-role)
- **中间 CA 轮换**：先在原挂载生成 v2 密钥与 CSR，由根签发，导入并发布 v2，再切换固定 `issuer_ref` 和需要切换的挂载默认 issuer。对新链和旧链分别验收，保留旧证书所引用的 CRL 路径。回滚前确认旧 issuer 仍有效且允许签发。[中间 CA 轮换及回滚](operations-runbook.md#10-轮换中间-ca-并保留回滚窗口)
- **根操作与恢复**：根保管岗位负责根 CRL、签署或吊销中间 CA、根实例及解封资料。备份与恢复岗位负责各 Raft 实例的独立快照和隔离恢复演练。[中间 CA 吊销](operations-runbook.md#11-吊销中间-ca) · [快照与恢复](operations-runbook.md#13-raft-快照与恢复验收)

正式排班前，由一名值班人员使用自己的岗位身份完成一次短期测试证书的签发、部署、查询、吊销及静态 CRL 发布回读，记录管理入口、已分配角色、业务名称、发布路径及交接人。现有验收覆盖 OpenBao 2.7.4 隔离环境的吊销与轮换，以及 AltasCI 签发证书、静态发布与 WSL 回环握手。正式值班身份、实际业务 TLS 终止点和根保管流程需现场确认。严格纯 PQC 签发自动化使用受限 PKI API，2.7.4 的 ACME 账户仍使用该版本支持的传统签名算法。[验收记录](test-results.md) · [ACME 客户端手册](acme-operator.md)
