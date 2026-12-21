# AltasCI-PQC 部署设计与 Web UI 构建流程

AltasCI Inc 的私有 PKI 采用两级结构。一张根 CA 直接签发三张用途独立的中间 CA。在线 OpenBao 2.7.4 为每个中间 CA 使用独立挂载，分别管理角色、私钥、签发记录、吊销列表和权限。本文记录目标架构、已建 issuer 和签发验收结果。根 CA 的独立实例和停机保管属于交付检查项。

日常签发、续签、查询和吊销请从 [AltasCI-PQC 值班操作手册](altasci-pqc-daily.md) 开始。

## 证书层级

| CA | 证书 Subject 中的 CN | OpenBao 挂载 | CA 公钥 / 证书签名 | 路径长度 / 初始有效期 |
| --- | --- | --- | --- | --- |
| 离线根 | `AltasCI-PQC Root CA v1` | `altasci-pqc-root/` | ML-DSA-87 / ML-DSA-87（自签） | `1` / `43800h` |
| mTLS 中间 | `AltasCI-PQC mTLS Issuing CA v1` | `altasci-pqc-mtls/` | ML-DSA-65 / ML-DSA-87（根签） | `0` / `8760h` |
| HTTPS 中间 | `AltasCI-PQC HTTPS Issuing CA v1` | `altasci-pqc-https/` | ML-DSA-65 / ML-DSA-87（根签） | `0` / `8760h` |
| 通用中间 | `AltasCI-PQC General Issuing CA v1` | `altasci-pqc-general/` | ML-DSA-65 / ML-DSA-87（根签） | `0` / `8760h` |

四张 CA 证书均设置 `O=AltasCI Inc`，CA CN 从 SAN 排除。根 issuer 命名为 `root-v1`，中间 issuer 分别为 `mtls-v1`、`https-v1`、`general-v1`，内部 key 名加 `-key`。示例 TTL 约为根 5 年、中间 1 年；首次切换前核对组织的证书期限。根使用独立实例及解封和备份材料，平时停机。三个中间可以共用在线实例，分别生成并保留内部私钥，通过 CSR 和公开签发链与根交接。[OpenBao PKI API](https://openbao.org/docs/api/secret/pki/) · [RFC 9881](https://www.rfc-editor.org/rfc/rfc9881.html)

构建记录。OpenSSL 已验证操作方回传的 `root-v1` 公开证书自签名、ML-DSA-87 公钥、`CA:TRUE, pathlen:1` 以及证书签发与 CRL 签发用途。其有效期截至 `2031-12-19 15:13:18 UTC`，SHA-256 指纹为 `9A:40:D9:AD:C0:75:FD:58:F5:ED:9A:02:B5:F2:EB:72:28:5E:F9:F3:DB:84:C0:D7:07:39:FB:C0:64:90:01:B2`。

HTTPS CSR 的验收以 DER SHA-256 `6ee7f7098eb38b85475b726f9efd28f69782cd795f9b52ccf0899d5bbe379b6b` 为准。对应 key ID `aa83a4b1-60ed-0fdc-cdcd-e166262dfa85`，CSR 的公钥和自签名均为 ML-DSA-65，主体含 `O=AltasCI Inc`。同名的另一份 RSA-2048 CSR 对应 key ID `7ad17f7a-a808-9670-17d6-aadc492b0f71`，排除在本批根签发之外。

HTTPS 中间证书签发后已用 OpenSSL 验证：根签名为 ML-DSA-87、公钥与审核的 ML-DSA-65 CSR 相同、`CA:TRUE, pathlen:0`，包含上线的根 AIA 和 CDP。序列号为 `669108DD8A700095011E19BD1E6F614D81095F49`，SHA-256 指纹为 `A8:26:B2:B5:E6:D4:EF:FC:0C:DA:4E:6C:41:DB:4B:A2:A5:D1:E6:7C:CC:87:23:42:1A:74:DE:EF:C2:3F:80:E2`。在线导入结果确认 issuer `a4f8a114-96ba-16c8-9afb-0b35dbf6b56f` 已绑定至内部 key `aa83a4b1-60ed-0fdc-cdcd-e166262dfa85`。同一挂载同时导入了公开根证书用于构建证书链。

| 通过自签名验证的 CSR | 对应内部 key ID | CSR 的 DER SHA-256 |
| --- | --- | --- |
| `mtls-v1.csr`，ML-DSA-65 | `3545e9f5-a1b3-32f6-33db-93cfd06df33a` | `a7b4e6a8b9df00f8178c485b9cf4662fe800a2116391e922183a1b4f73fe5a09` |
| `general-v1.csr`，ML-DSA-65 | `79e06eca-4e51-6085-bbfb-6278b82ee2e4` | `f361b92b673a772d5c627a3e9cddcde3e7ae2937c551a0b3a067af9738da7cd2` |

两张中间证书签发后均通过 OpenSSL 验证。两把 ML-DSA-65 公钥与各自审核的 CSR 一致，根签名为 ML-DSA-87，`pathlen:0`，并携带正式根 AIA/CDP。使用回读并验签的根 CRL 分别验证了两张证书。两份在线导入请求分别包含该中间证书及公开根证书。

| 中间 CA | 序列号 | 证书 DER SHA-256 |
| --- | --- | --- |
| `mtls-v1` | `13F2B6E141CC7EB970C7BE23844210B667276C8E` | `9f3c4585f515f9b176daa453d094fe9b52beee455168007d720c6efdb74ba80c` |
| `general-v1` | `0AE7D4C8D26466B88030E9338A3645B24D4FFA89` | `3196f1a3afd74c6dba055cc443ed49aa6fe51ab67d703fa433c5110c8cb7003c` |

在线导入核对通过。`mtls-v1` 的 issuer UUID 为 `ab4ba549-dc21-9e85-6f2b-760ccaeca4c1`，绑定 `3545e9f5-a1b3-32f6-33db-93cfd06df33a`。`general-v1` 的 issuer UUID 为 `28731e87-f508-137d-c463-8ba1833dc5f8`，绑定 `79e06eca-4e51-6085-bbfb-6278b82ee2e4`。两个 issuer 分别使用自己的证书和 CRL 地址。保存的 issuer 配置显示，通用 CA 的 usage 为 `read-only,crl-signing`，等待具体证书用途获批后再开启签发。

在线发布验收通过。`mtls-v1.der`、`mtls-v1.crl`、`general-v1.der`、`general-v1.crl` 均直接返回 HTTP 200。两张中间证书的指纹匹配，OpenSSL 用各自中间证书验签两份 CRL，`nextUpdate` 分别为 `2026-12-24 01:49:22 UTC` 与 `2026-12-24 01:49:35 UTC`。

```mermaid
flowchart TD
    ROOT[AltasCI-PQC Root CA v1]
    ROOT --> M[AltasCI-PQC mTLS Issuing CA v1]
    ROOT --> H[AltasCI-PQC HTTPS Issuing CA v1]
    ROOT --> G[AltasCI-PQC General Issuing CA v1]
    M --> MC[mTLS 客户端身份]
    M --> MS[mTLS 服务端身份]
    H --> HS[纯 PQC HTTPS 服务端]
    G --> GC[经审批的专用用途证书]
```

## 签发与验证策略

| 中间 CA | 初始角色与用法 | SAN、TTL 和授权 |
| --- | --- | --- |
| mTLS | `mtls-client` 仅 `clientAuth`；需要为服务端发证时，用 `mtls-server` 仅 `serverAuth`。叶 `key_type=mldsa`、`key_bits=65`、`key_usage=DigitalSignature`。 | 客户端使用明确允许的身份 SAN；采用 URI 身份时先确定信任域和工作负载授权。服务端使用被批准的 DNS SAN。建议默认 12 小时、上限 24 小时。 |
| HTTPS | `https-server` 仅 `serverAuth`。叶 `key_type=mldsa`、`key_bits=65`、`key_usage=DigitalSignature`。 | 只签被批准的业务 DNS SAN。默认拒绝通配符和 IP SAN。建议默认 24 小时、上限 72 小时。凭据走受限的 `sign/https-server`，叶私钥由终端生成。 |
| 通用 | 先完成中间证书和 CRL 发布，issuer 初始 usage 为 `read-only,crl-signing`。 | 收到已批准的用途后创建专门角色，明确 SAN、EKU、期限与调用身份，再启用签发。仍使用 ML-DSA。 |

每个角色显式设置 `server_flag`、`client_flag`、`code_signing_flag` 和 `email_protection_flag`，清理未用的 `ext_key_usage`、`ext_key_usage_oids`。业务令牌只授予所在挂载的指定 `sign/<role>`，固定 issuer UUID，禁止业务使用 `sign-verbatim` 和显式覆盖 issuer 的签发路由。OpenBao 2.7.4 在 CSR 签发时将 `key_bits=65` 视为最低 ML-DSA 参数集。需要精确锁定参数集时将其列入 CSR 校验。开启签发之前确认具体 DNS 后缀和 URI 身份规则；如需将 DNS 约束写进中间 CA 证书，在根签署 CSR 之前定稿。[OpenBao 角色配置](https://openbao.org/docs/api/secret/pki/#create-update-role) · [v2.7.4 CSR 校验实现](https://github.com/openbao/openbao/blob/v2.7.4/internal/builtin/logical/pki/cert_util.go)

三个中间共用一个信任锚。mTLS 验证端除了验证完整链、`clientAuth`、SAN 身份和吊销状态，还要检查实际签发者是否在 mTLS 允许列表。轮换期间按批准的窗口同时接受旧、新 mTLS 签发者。对 HTTPS 和 mTLS 的纯 PQC 验收，在服务实际 TLS 终止点检查 ML-DSA 证书链、TLS 1.3 和仅允许 `MLKEM1024` 的密钥交换组。统一检查实际客户端、代理和两端的 mTLS 支持。OpenBao 2.7.4 的 ACME 账户 JWS 未支持 ML-DSA，严格模式使用受限 PKI API 自动签发；吊销使用 ML-DSA 签名的 CRL。[OpenBao TCP listener](https://openbao.org/docs/configuration/listener/tcp/) · [本仓库的同版本验收](test-results.md)

## 发布和生命周期

- 选定独立可用的内网发布基址后，根证书和根 CRL 使用 `root-v1.der`、`root-v1.crl`。三个中间分别使用对应的 `mtls-v1.*`、`https-v1.*`、`general-v1.*`。在根签署中间 CSR 之前写入根的 AIA/CDP。每个中间 issuer 配置自己的 AIA/CDP，轮换后保留旧地址直至对应证书退出。
- 轮换时在原挂载生成下一版中间密钥，回根签名，导入和发布之后才更新角色的 issuer 引用与挂载默认 issuer。既有叶使用原签发者的 CRL。中间 CA 的吊销由离线根发布新的根 CRL，客户端按完整证书链验收。
- mTLS、HTTPS、通用的签发、吊销、审计读取按挂载分权。根、在线分别保管 Raft 快照和解封材料；恢复演练保留与源一致的声明式审计配置。[值班运维手册](operations-runbook.md)

### AltasCI 内网发布点建议

建议在内网 DNS 建立 `pki.internal.altasci.com`，让 `http://pki.internal.altasci.com/altasci-pqc/` 指向常驻的静态服务。若已有内网反向代理，可在同一服务上创建独立虚拟主机。证书与 CRL 是已签名的公开材料，根的可信分发仍依靠预置根和指纹校验，CRL 还须校验签名和新鲜度。将静态发布从 OpenBao 管理域名拆开可在离线根关机时继续提供文件，也避免客户端为取得撤销状态而先验证发布站点的 TLS 证书。现有 `secret.internal.altasci.com` 和 `secret.altasci.com` 用于各自的管理或业务接入。[RFC 5280 安全考虑](https://www.rfc-editor.org/rfc/rfc5280.html#section-8) · [RFC 2585 文件格式及媒体类型](https://www.rfc-editor.org/rfc/rfc2585.html#section-4)

Nginx 静态虚拟主机示例。把 `192.0.2.10` 改成发布机的实际内网 IP，DNS 指向同一地址。文件置于 `/srv/altasci-pki/altasci-pqc/`。示例已在本地 Debian 上通过 `nginx -t`、根证书 GET/HEAD 和 MIME 检查。部署后仍需从实际客户端网络回读两份 DER 文件并校验根 CRL。[Nginx HTTP Core](https://nginx.org/en/docs/http/ngx_http_core_module.html)

```nginx
server {
    listen 192.0.2.10:80;
    server_name pki.internal.altasci.com;
    root /srv/altasci-pki;

    location ~ ^/altasci-pqc/(?:root|mtls|https|general)-v[1-9][0-9]*\.(?:der|crl)$ {
        types {
            application/pkix-cert der;
            application/pkix-crl crl;
        }
        default_type application/octet-stream;
        limit_except GET { deny all; }
        try_files $uri =404;
    }

    location / { return 404; }
}
```

首先发布 `root-v1.der` 与 `root-v1.crl`。在根实例 Web CLI 可用 `read -field=crl altasci-pqc-root/issuer/root-v1/crl` 读取根 CRL 的 PEM，也可从根实例的 `/v1/altasci-pqc-root/issuer/root-v1/crl/der` 取得 DER。确认内网可读取两个文件后，在根 Web CLI 写入中间证书要携带的根 AIA/CDP。[OpenBao CRL 读取接口](https://openbao.org/docs/api/secret/pki/#read-issuer-crl)

发布验收记录。首轮检查发现 HTTP 跳转与根证书文件缺失。修正后，WSL 从两个正式 HTTP 地址均直接取得 `200`。根证书 DER 指纹与预置根一致，OpenSSL 验证了发布 CRL 的根签名与当前有效期，`nextUpdate` 为 `2027-01-19 15:19:22 UTC`。

```text
write altasci-pqc-root/config/urls issuing_certificates=http://pki.internal.altasci.com/altasci-pqc/root-v1.der crl_distribution_points=http://pki.internal.altasci.com/altasci-pqc/root-v1.crl
read -format=json altasci-pqc-root/config/urls
```

## Web UI 构建顺序

浏览器登录 OpenBao，使用顶部终端图标打开 **Web CLI**。每条命令独立一行。内置控制台可用 `read`、`list` 和 `write`；菜单中创建 Secrets Engine，复杂 JSON 或多行 PEM 使用控制台的 `api <过滤词>` 进入 API Explorer。在同一个 UI 会话里，先用版本与挂载检查确认实例、命名空间和操作权限。浏览器的管理会话与业务 TLS 监听器分别验收。[v2.7.4 控制台实现](https://github.com/openbao/openbao/blob/v2.7.4/ui/app/lib/console-helpers.ts) · [v2.7.4 API Explorer 接入](https://github.com/openbao/openbao/blob/v2.7.4/ui/app/components/console/ui-panel.js)

### 阶段 0 · 只读盘点

在当前在线实例执行。若已经有独立根实例，也在该实例分别执行并标记输出来源。

```text
read -format=json sys/seal-status
read -format=json sys/mounts
```

回传节点的 `version`、`initialized` 和 `sealed`，以及是否已有上述四个目标挂载。`sys/mounts` 若返回 HTTP 403，直接报告错误码，可用左栏 **Secrets Engines** 查看当前身份可见的目标挂载。回传当前命名空间及根实例准备情况即可。令牌、解封份额、恢复密钥和私钥应留在本地受控渠道。

### 阶段 1 至 5 · 根据回传逐段执行

| 阶段 | UI 操作与验收 |
| --- | --- |
| 1. 根挂载和根证书 | 独立根实例上从 **Secrets Engines → Enable new engine → PKI Certificates** 建立 `altasci-pqc-root/`，设置足够的最大 TTL。随后在 Web CLI 用 `write altasci-pqc-root/root/generate/internal` 提交 `common_name`、`organization`、`key_type=mldsa`、`key_bits=87`、`max_path_length=1` 等显式参数。验收 issuer ID、公开证书指纹、`CA:TRUE` 和 `pathlen:1`。 |
| 2. 在线生成中间 CSR | 在在线实例用同一 UI 入口分别建立三个 PKI 挂载。逐个在 Web CLI 调用 `<mount>/intermediate/generate/internal`，明确 ML-DSA-65、名称、公司名和内部 key 名。保留 CSR 摘要与 key ID，用于下一阶段对照。 |
| 3. 根签署三张中间证书 | 确认发布基址与名称约束后设置根的 AIA/CDP，在根 Web CLI 输入 `api sign-intermediate`。在 `POST /altasci-pqc-root/root/sign-intermediate` 中提交经审核的 CSR，明确 `pathLen=0`。验收组织名、ML-DSA-65 公钥、ML-DSA-87 签名以及 AIA/CDP。根完成 CRL 发布后关闭服务。 |
| 4. 导入、发布与角色 | 在线实例用 API Explorer 调用对应 `<mount>/intermediate/set-signed`，提交中间 PEM 后接根 PEM。核对 issuer 与 CSR 的内部 key 一一对应；显式选择默认 issuer，关闭自动追随，配置独立的 AIA/CDP、CRL 和角色。通用挂载先保持禁签。 |
| 5. 验收 | 各角色使用已批准的探针 CSR。验证 SAN、EKU、路径、签名、拒绝跨角色申请、CRL 吊销和实际 TLS 协商。归档四张 CA 公共指纹、四套证书与 CRL 发布地址，以及三个在线挂载的 issuer ID。 |

PEM 文件通过 Web UI 的文件上传或 API Explorer JSON 请求体传递。使用 JSON 时以 JSON 字符串保留 PEM 换行；Web CLI 控制台用于单行键值参数。已有 issuer 或 key 时先查看状态和指纹，再确定续跑位置。[v2.7.4 PKI 表单模型](https://github.com/openbao/openbao/blob/v2.7.4/ui/app/models/pki/action.js)

签署 `pqc-test.altasci.com` 的叶 CSR 时，可从在线实例的 **Secrets Engines → altasci-pqc-https → Roles → https-test → Sign Certificate** 进入角色签署表单，填入公开 CSR、CN 与 PEM 格式，采用角色的 24 小时 TTL。API Explorer 按规范路径做文本筛选，查找角色签发接口可用 `api altasci-pqc-https/sign/`，再在参数 `name` 中填入 `https-test`。[v2.7.4 签署入口](https://github.com/openbao/openbao/blob/v2.7.4/ui/lib/pki/addon/components/page/pki-role-details.hbs) · [v2.7.4 API Explorer 筛选实现](https://github.com/openbao/openbao/blob/v2.7.4/ui/lib/open-api-explorer/addon/components/swagger-ui.js)

首张测试叶证书的序列号为 `5C23EF8D84C3F49112CFA6BAE6501096F99CFF85`。该叶缺少 AIA/CDP。确认 HTTPS issuer 的发布配置后，使用原 CSR 重新签发，第二张序列号为 `7A2F9D4DA1A25C371C594F5BBC917F244E0C0AEE`，有效期截至 `2026-12-22 01:30:55 UTC`。

OpenSSL 验证了第二张叶证书的 ML-DSA-65 公钥和签名、唯一 DNS SAN `pqc-test.altasci.com`、`serverAuth`、私钥匹配和完整链。其 AIA、CDP 分别指向上线的 `https-v1.der` 与 `https-v1.crl`。通过 HTTP 取得并验签两级 CRL 后，`-crl_check_all` 验证成功。WSL 回环 HTTPS 服务实测 TLS 1.3、`MLKEM1024`、`mldsa65` 和 HTTP 200，仅支持 X25519 的客户端及错误主机名均被拒绝。已打包第二张叶证书和 HTTPS 中间证书供服务端加载。

## mTLS 验收

2026 年 12 月 21 日，通过 `altasci-pqc-mtls` 的两个独立测试角色签发叶证书。Web UI 入口为 **Secrets Engines → altasci-pqc-mtls → Roles → 目标角色 → Sign Certificate**。每张证书使用对应的本地 ML-DSA-65 CSR。

| 角色 | 唯一 DNS SAN | 唯一 EKU | 序列号 | 有效期截至（UTC） |
| --- | --- | --- | --- | --- |
| `mtls-test-server` | `mtls-server.pqc.test` | `serverAuth` | `4581C365EE0654F3CAE4763861C3DEB593947A05` | 2026-12-21 13:57:29 |
| `mtls-test-client` | `mtls-client.pqc.test` | `clientAuth` | `541EA98E11E13CEBCBFD8834A47DA92C35A2621D` | 2026-12-21 13:56:45 |

OpenSSL 3.5.10 验证了两张证书的 SAN、用途、ML-DSA-65 公钥和签名、CSR 及本地私钥匹配。AIA/CDP 指向发布的 `mtls-v1.der` 和 `mtls-v1.crl`。从内网发布点回读根与 mTLS 中间的 CRL，验签并核对有效期后，两张叶证书都通过了 `openssl verify -crl_check_all`。公钥链打包为 `artifacts/altasci-pqc/mtls-server.pqc.test-fullchain.pem` 和 `artifacts/altasci-pqc/mtls-client.pqc.test-fullchain.pem`，顺序为叶证书、中间证书。根作为单独的信任锚下发。

复验时，在 Bash 中进入包含两张测试叶和 `mtls-v1.pem` 的目录，将 `trusted_root` 设为通过信任分发取得并核对过指纹的根 PEM。先确认两份 CRL 均显示 `verify OK`，且当前 UTC 时间处于各自的 `lastUpdate` 和 `nextUpdate` 之间，再检查两张叶。

```bash
set -e
: "${trusted_root:?先设置为可信根 PEM 的绝对路径}"
distribution=http://pki.internal.altasci.com/altasci-pqc
crl_work=$(mktemp -d)
for issuer in root-v1 mtls-v1; do
  ca_pem=mtls-v1.pem
  if [[ "$issuer" == root-v1 ]]; then ca_pem=$trusted_root; fi
  curl -fsS --max-time 10 "$distribution/$issuer.crl" -o "$crl_work/$issuer.der"
  openssl crl -inform DER -in "$crl_work/$issuer.der" -CAfile "$ca_pem" \
    -verify -noout -lastupdate -nextupdate
  openssl crl -inform DER -in "$crl_work/$issuer.der" -outform PEM >> "$crl_work/chain.pem"
done
for peer in server client; do
  name=mtls-$peer.pqc.test
  openssl verify -no-CApath -no-CAstore -CAfile "$trusted_root" -untrusted mtls-v1.pem \
    -purpose "ssl$peer" -verify_hostname "$name" -crl_check_all \
    -CRLfile "$crl_work/chain.pem" "$name.pem"
done
```

在 Debian WSL 回环地址，两端使用 Go 1.27.4 协商 TLS 1.3 和 `MLKEM1024`，客户端和服务端均验证对端证书链经过指定的 mTLS issuer。服务端确认客户端 DNS SAN 为 `mtls-client.pqc.test`，请求返回 HTTP 200。缺少客户端证书、强制将仅有 `serverAuth` 的证书作为客户端证书、仅提供 `X25519`、请求错误的服务端主机名，这四种情况均被拒绝。吊销状态由握手前的独立 CRL 检查验证，握手探针本身未接入 CRL。

OpenSSL 3.5.10 的 `s_client` 能完成服务端证书校验并协商 `MLKEM1024`。指定客户端证书、私钥和中间链后，Go 服务端仍返回 `certificate required`。额外提供根证书或显式指定 ML-DSA 签名算法后仍得到相同结果。该客户端组合尚未通过双向认证验收。[OpenSSL s_client](https://docs.openssl.org/3.5/man1/openssl-s_client/)

业务代理、客户端和实际 TLS 终止点需单独走同样的正反向验收。ACME 签发、叶及中间 CA 吊销、轮换和快照恢复的复验记录见 [OpenBao 2.7.4 验收记录](test-results.md)。
