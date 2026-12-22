# AltasCI-PQC 生产 CA 重建计划

生产 OpenBao 的旧 CA 在线清理已完成。25 年生产根证书和三个 10 年生产中间 CA 均已注册，三个独立运维账号已建立。HTTPS 和 mTLS 已完成生产签发、WSL 传输、探针吊销及 CRL 静态发布回读。日常操作见 [AltasCI-PQC 日常运维手册](OPERATIONS.md)。

在现有 OpenBao Server 内为 AltasCI Inc 建立全新的两级后量子 PKI。旧 CA、旧签发权限及其 CA 专用密钥先清查并退役，再创建新体系。重建边界是该实例内的 CA 专用对象。生产配置以实测结果为准，尽力对齐适用的 CNSA 2.0 算法选型及证书、TLS 配置要求。

## 已确定的设计

| 对象 | 要求 | 签发边界 |
| --- | --- | --- |
| 根 CA | 自签名，ML-DSA-87，证书有效期 25 个日历年 | 签署三张中间 CA 证书及根 CRL，由 CA 管理员维护 |
| mTLS 中间 CA | ML-DSA-87，证书有效期 10 个日历年，专用 PKI 挂载 | 使用独立模板签发 `serverAuth` 和 `clientAuth`，分别限制业务身份和 SAN |
| HTTPS 中间 CA | ML-DSA-87，证书有效期 10 个日历年，专用 PKI 挂载 | 仅签发受控 DNS 名的 TLS 服务端 `serverAuth` 证书 |
| 通用中间 CA | ML-DSA-87，证书有效期 10 个日历年，专用 PKI 挂载 | 每个用途明确批准的身份、SAN、KU 和 EKU 后才开放对应角色 |

- 根私钥由同一 OpenBao 实例内的专用 Transit 挂载持有，根 PKI 通过外部密钥关联调用它。三个中间私钥分别由自己的 PKI 挂载持有。issuer、角色及签发元数据由 OpenBao 持久化。公开证书、CRL 和信任指纹可以分发给依赖方。
- 根和中间证书以批准的 UTC `NotBefore`、`NotAfter` 为验收依据。25 年和 10 年以日历年计算，按目标到期日核算 TTL。根证书到期日在 2050 年或之后时，验证 `GeneralizedTime` 编码。中间证书的时间窗落在根的有效期内，叶证书的时间窗落在所用中间 CA 的有效期内。[RFC 5280 有效期](https://www.rfc-editor.org/rfc/rfc5280.html#section-4.1.2.5) · [OpenBao 挂载参数](https://openbao.org/docs/api/system/mounts/)
- 证书及 CRL 使用 RFC 9881 的纯 ML-DSA-87 编码。根证书省略 `pathLenConstraint`，中间 CA 使用 `pathLenConstraint=0`。根和中间 CA 使用 SHA-384 派生 SKI，动态角色的叶证书沿用 OpenBao 2.7.4 的 SHA-1 派生 SKI。生产叶证书有效期严格小于 365 天，并受签发者剩余有效期约束。[RFC 9881](https://www.rfc-editor.org/rfc/rfc9881.html) · [RFC 7093 §2](https://www.rfc-editor.org/rfc/rfc7093.html#section-2) · [CNSA 2.0 PKIX 草案 -08](https://datatracker.ietf.org/doc/html/draft-jenkins-cnsa2-pkix-profile-08)
- 业务 HTTPS 和 mTLS 的目标为 TLS 1.3、独立 `MLKEM1024`、`mldsa87` 握手签名和 `TLS_AES_256_GCM_SHA384`。以实际 TLS 终止点验收，并注明 OpenBao 管理、登记和代理各段的覆盖范围。TLS 扩展的草案及注册状态在实施时重查。CNSA 2.0 的符合程度以适用要求逐项记录，产品、部署及认证状态独立评估。[公开技术规范](public/README.md) · [CNSA 2.0 TLS 草案 -07](https://datatracker.ietf.org/doc/html/draft-becker-cnsa2-tls-profile-07)

## 阶段 0 · 只读盘点与确定范围

- [x] 核对生产集群为 `942150e9-70b7-26ff-f142-6c1884ae1bda`，OpenBao 2.7.4、Raft 和 Shamir 3/5。升级时按仓库协作指南复核运行中的插件版本与实际行为。[版本核对](AGENTS.md#核对实际版本和环境)
- [x] 旧体系退役清单包含两个根 PKI 挂载 `altasci-pqc-root`、`altasci-pqc-root-v2`，三个中间挂载 `altasci-pqc-https`、`altasci-pqc-mtls`、`altasci-pqc-general`，专用 Transit 挂载 `altasci-pqc-root-signing` 的 `root-v2-key`，以及外部密钥配置 `altasci-pqc-root-v2`。HTTPS 挂载另有一把无 issuer 关联的 CSR 密钥。
- [x] 现场确认旧链曾签发验收探针，未用于实际业务。管理入口经回读使用独立的 `AltasCI Root CA 6130` 信任链。
- [x] 确定 HTTPS、mTLS 的 SAN、有效期上限和分权账号。内网 CRL 发布点已验收，通用 CA 保持备用。
- [ ] 现场补录签发与 CRL 发布的责任人、可用性目标、备份周期和恢复目标时间。
- [ ] 确认“删除”的范围包含生产在线对象、可恢复的软删除记录与哪些历史快照。任何包含旧 CA 密钥的备份都必须按批准的保留或销毁决定单独处理。删除在线对象与从历史存储清除是两个可分别验证的交付项。

本阶段记录 CA 对象及依赖、删除边界、生产入口、用途参数和备份处置。回传脱敏摘要，密钥、令牌和解封份额留在现场。

## 阶段 1 · 同版本隔离验证和生产方案定稿

- [x] 在隔离的 OpenBao 2.7.4 中复验 25 个日历年的根、10 个日历年的中间和生产角色严格小于 365 天的叶证书边界。
- [x] 选择同实例 Transit 持有根密钥，复验根和中间证书字段、两级 CRL、连接器受限授权及按 accessor 续期。隔离 Raft 恢复的结果见阶段 6。
- [x] 复验普通 PKI 实验角色和生产所用 CEL 角色的签发、到期限制和吊销。隔离环境验证三类账号分权，生产由 HTTPS 和 mTLS 运维账号完成实际探针。
- [x] 固定 v3 的挂载和 issuer 名、发布 URI 及身份策略。按阶段 3 至 6 保存配置与验证版本。

本阶段交付对应版本的实验验证记录、生产参数表及删除与重建步骤。当前仓库的历史脚本如需复用，应先核对其 CA 名称、TTL、测试端点和根密钥模式。

## 阶段 2 · 生产退役与删除旧 CA

- [x] 按阶段 0 的清单确认在线退役对象，复核独立管理入口在切换期间可用。
- [x] 移除旧 PKI 挂载及其 issuer、PKI key、孤立 CSR 密钥、旧角色和挂载内根副本。删除专用外部密钥配置、实际 Transit 根签名密钥、Transit 挂载及五条旧 CA 专用 ACL 策略。[PKI 删除 issuer 与 key](https://openbao.org/docs/api/secret/pki/#delete-issuer) · [挂载管理](https://openbao.org/docs/api/system/mounts/) · [Transit 密钥管理](https://openbao.org/docs/api/secret/transit/)
- [x] 通过授权后的挂载、外部密钥配置和策略列表复核在线 OpenBao。管理端 TLS 和健康接口复核通过。
- [ ] 由现场核对外部发布站、依赖方信任库、历史备份及单独保管的旧凭据是否已按各自保留规则处置。

本阶段交付按 UUID 或密钥名核对的删除清单、公开信任退役记录、管理端健康回读和历史存储处置结果。恢复旧快照可能重新引入其中的旧对象，回退按阶段 0 批准的处置方式执行。

2026-12-22 用隔离的 OpenBao 2.7.4 复验了专用 PKI 挂载退役。删除挂载后，以原路径重建空挂载，原 issuer、绑定密钥及孤立密钥均已消失。外部密钥配置的删除和实际 Transit 签名密钥的硬删除分别验证。

2026-12-22 约 11:00（北京时间），生产 Web CLI 回读确认五个旧 PKI 挂载及 `altasci-pqc-root-signing` 已移除，`altasci-pqc-root-v2` 外部密钥配置及其底层 `root-v2-key` 删除成功。策略列表已无 `altasci-pqc-` 前缀的旧 CA 专用策略。OpenBao 2.7.4 管理 API 返回已初始化、未密封、活动节点。该验收记录覆盖的是生产 OpenBao 的在线状态。

## 阶段 3 · 在 OpenBao 建立新根 CA

- [x] 建立生产 PKI 挂载 `altasci-pqc-root-v3`，将 `max_lease_ttl` 设为 `220000h` 并回读为 `792000000` 秒。建立同实例专用 Transit 挂载 `altasci-pqc-root-signing-v3`。回读 `root-v3-key` 为 `mldsa-87` 第 1 版，`exportable=false`、`allow_plaintext_backup=false`、`derived=false`。
- [x] 生成并验签生产根证书。公钥与 Transit 密钥第 1 版一致，公钥与签名算法均为 ML-DSA-87。已核对日期、SHA-384 派生 SKI、根 `pathLenConstraint` 省略，以及关键的 `keyCertSign`、`cRLSign`。
- [x] 将生产根证书关联 PKI 与持久化签名密钥，设置默认 issuer 和专用连接器授权，生成并验签初始根 CRL。中间 CA 签发在阶段 4 验证。
- [x] 将 DER 根证书和 CRL 发布到内网静态站，从 WSL 内网客户端取得实际文件并验签。根指纹已在本阶段记录，实际业务信任分发在接入时核对。
- [ ] 验证重新登录后能重复执行根级维护。采用 Transit 时，记录关联地址、授权保管、续期监测与恢复验证方法。

本阶段留存新根公开证书、指纹与 CRL、根密钥的非敏感状态以及 25 年有效期回读。

2026-12-22，隔离的 OpenBao 2.7.4 原生 `root/generate/internal` 会忽略 `skid`。同版本演练通过 [根证书签名工具](scripts/sign-altasci-root.go) 调用同实例 Transit 自签，验证 25 个日历年、`GeneralizedTime`、SHA-384 派生 SKI 和省略根 `pathLenConstraint`，随后导入 PKI 并验签 CRL。生产已完成相同根证书验收。[Transit 外部密钥配置](https://openbao.org/docs/api/system/external-keys/plugins/transit/) · [PKI API](https://openbao.org/docs/api/secret/pki/)

### 生成生产根证书

先核对根密钥元数据来自生产集群的 `read -format=json altasci-pqc-root-signing-v3/keys/root-v3-key`，将该 JSON 保存为 `artifacts/altasci-pqc/root-v3-transit-public.json`。本次已从生产回显提取所需公钥元数据。使用 Debian WSL 的 Go 1.27.4 与 OpenSSL 3.5.10。管理员令牌通过终端隐藏输入。只有签名和自签验签均成功才保留根证书。

```bash
cd /mnt/c/Workspace/OpenBao-PQC
(
  set -euo pipefail
  umask 077
  f=artifacts/altasci-pqc
  if [[ -e "$f/root-v3.pem" ]]; then
    printf 'root-v3.pem 已存在，请先核对现有证书\n' >&2
    exit 1
  fi
  staged=$(mktemp "$f/.root-v3.XXXXXXXX")
  trap 'rm -f -- "$staged"' EXIT
  IFS= read -rs -p 'OpenBao admin token: ' token
  printf '\n'
  printf '%s\n' "$token" |
    "$HOME/.local/share/openbao-pqc-tools/go/bin/go" run scripts/sign-altasci-root.go \
      -addr https://secret.internal.altasci.com \
      -ca-file "$f/openbao-management-trust.pem" \
      -key-record "$f/root-v3-transit-public.json" \
      -transit-mount altasci-pqc-root-signing-v3 -transit-key root-v3-key \
      -common-name 'AltasCI-PQC Root CA v3' -years 25 > "$staged"
  unset token
  openssl verify -check_ss_sig -CAfile "$staged" "$staged"
  mv -- "$staged" "$f/root-v3.pem"
  openssl x509 -in "$f/root-v3.pem" -noout -subject -dates -sha256 -fingerprint \
    -ext basicConstraints,subjectKeyIdentifier
)
```

核对签名成功、主题 `AltasCI-PQC Root CA v3`、组织 `AltasCI Inc`、`CA:TRUE`、SKI 与 SHA-256 指纹，并确认 UTC 到期日与起始日相隔 25 个日历年。将最终验签和证书字段回显交给下一步注册。

2026-12-22，已用 OpenSSL 严格模式验签生产 `root-v3.pem`。`NotBefore` 为 `2026-12-22T03:27:22Z`，`NotAfter` 为 `2051-12-22T03:27:22Z`，到期字段为 `GeneralizedTime`。SHA-256 指纹为 `41:A2:DC:89:D8:63:92:2E:B0:D6:AE:D8:25:13:39:0B:C8:F3:9B:59:8C:98:C2:A7:66:1A:21:5D:11:BA:88:DF`，SKI 为 `F9:15:60:6F:71:B5:44:C3:67:52:A7:DD:D4:88:C1:7C:F0:C7:48:CB`。

### 注册已验签的生产根

收到 `root-v3.pem` 后，核对根主题、自签、有效期、SKI 和 SHA-256 指纹。由 CA 管理员在 WSL 运行下列命令。脚本校验管理端 HTTPS、版本和集群 ID，创建范围限于根签名密钥的连接器令牌，关联根 PKI，导入并设定默认 issuer，然后验签和导出初始 CRL。脚本使用隐藏输入读取管理员令牌。重复执行前先读回生产状态，首次注册脚本会在发现已有连接器、PKI issuer、PKI 密钥或本地 accessor 时退出。

```bash
cd /mnt/c/Workspace/OpenBao-PQC
bash scripts/register-altasci-root-v3.sh \
  https://secret.internal.altasci.com \
  artifacts/altasci-pqc/openbao-management-trust.pem \
  942150e9-70b7-26ff-f142-6c1884ae1bda \
  artifacts/altasci-pqc/root-v3.pem \
  http://pki.internal.altasci.com/altasci-pqc
```

- 回传 issuer UUID、PKI key ID、CRL 验签和更新时间，并核对两个导出文件的 SHA-256。按实际发布站配置上传 `root-v3.der`、`root-v3.crl`，并从客户端网络重新下载、比较指纹和验签。中间证书签发前验证嵌入的这两个 URL。
- Windows 工作目录内的 `artifacts/altasci-pqc/root-v3-connector.accessor` 交由 CA 管理员保管。连接器使用 30 天周期令牌。每周由 CA 管理员用 Web CLI 运行 `write -format=json auth/token/renew-accessor accessor=<实际值>` 并确认 `renewable=true`、续期后租期 `2592000` 秒。根 CRL 同样为 30 天，建议每两周重新签发、验签并发布，监控实际发布文件的 `nextUpdate`。[按 accessor 续期](https://openbao.org/docs/api/auth/token/#renew-a-token-accessor)
- 已在隔离的 OpenBao 2.7.4 实跑注册脚本，验证根默认 issuer、根 CRL 签名及按 accessor 续期。[根注册脚本](scripts/register-altasci-root-v3.sh)

2026-12-22，生产默认 `root-v3` issuer UUID 为 `dc79482d-4d93-d752-5d83-e7a22e45c181`，PKI key ID 为 `67a5ef7c-151f-a565-6b8c-d62258ad78fd`。从 OpenBao HTTPS 管理端重新下载了 DER 根证书和 DER 根 CRL，均与注册脚本导出的文件逐字节一致。CRL 经根证书验签，`lastUpdate` 为 `2026-12-22T03:29:24Z`，`nextUpdate` 为 `2027-01-21T03:29:24Z`，SHA-256 为 `2d7bd22bf8bd4a495ccc5f9021d200a43a3d2342c8750b113221ac4763debcda`。静态站发布后，两个 v3 URL 均从 WSL 直接返回 HTTP 200，文件哈希与 OpenBao 一致，下载的 CRL 验签通过。

### 从客户端网络验收静态发布

将 `artifacts/altasci-pqc/root-v3.der` 与 `artifacts/altasci-pqc/root-v3.crl` 上传到静态站对应 `/altasci-pqc/` 的目录。从能够解析内网域名的客户端运行以下命令，确认 HTTP 地址直接提供预期文件。

```bash
(
  set -euo pipefail
  f=artifacts/altasci-pqc
  pub=http://pki.internal.altasci.com/altasci-pqc
  check=$(mktemp -d)
  trap 'rm -f -- "$check/root-v3.der" "$check/root-v3.crl"; rmdir -- "$check"' EXIT
  for file in root-v3.der root-v3.crl; do
    status=$(curl -qfsS --noproxy '*' --max-time 15 --output "$check/$file" \
      --write-out '%{http_code}' "$pub/$file")
    test "$status" = 200
    cmp "$check/$file" "$f/$file"
    sha256sum "$check/$file"
  done
  openssl crl -inform DER -in "$check/root-v3.crl" -CAfile "$f/root-v3.pem" \
    -verify -noout -lastupdate -nextupdate
)
```

## 阶段 4 · 建立三个 10 年中间 CA

- [x] 为 mTLS、HTTPS 和通用 CA 分别建立专用 PKI 挂载和内部 ML-DSA-87 密钥。分别生成 CSR，由新根签发。三个签发者均已验证精确 10 个日历年的有效期、`pathLenConstraint=0`、SHA-384 派生 SKI、根 AKI、AIA/CDP、证书签名与 CSR 公钥一致。
- [x] 分别导入证书和根链，核对 issuer 与内部密钥绑定，显式选定各挂载的默认 issuer。已从生产 OpenBao 回读三个默认证书和三个初始 CRL，验证 DER 内容和签名。
- [x] 发布各自的证书与初始 CRL，从 WSL 内网客户端逐个确认 HTTP 200、文件字节一致、证书链和 CRL 签名有效。通用 CA 作为备用，按明确用途开启叶证书签发。

本阶段留存三张中间证书和 CRL、issuer UUID 与挂载对应表，以及 10 年有效期和信任链回读。

2026-12-22，OpenBao 2.7.4 的原生 `sign-intermediate` 在实际构建证书时使用服务器当前时间减去回溯时长，即使请求提交了绝对 `not_before`。为精确控制 10 个日历年的起止时间，已在隔离的同版本环境用 [签名工具](scripts/sign-altasci-root.go) 校验三个 PKI 内部生成的 ML-DSA-87 CSR，并调用同实例根 Transit 签名。三个证书均通过有效期、链、CRL、AIA/CDP、路径长度和公钥核对，导入到各自的中间挂载。替换或停用中间 CA 时，由根管理员在根挂载按完整 PEM 执行 `revoke`。已在隔离环境用该方式吊销 HTTPS 中间证书，并验证根 CRL 使客户端拒绝该证书。[2.7.4 证书签名实现](https://github.com/openbao/openbao/blob/d4c90227aed1b223f313500d5aaccef7c39fdc3f/sdk/helper/certutil/helpers.go) · [PKI 吊销接口](https://openbao.org/docs/api/secret/pki/#revoke-certificate)

### 建立生产挂载

由 CA 管理员在 OpenBao Web CLI 分行运行。每个挂载都拥有自己的密钥、issuer、证书和后续签发权限。`90000h` 是挂载有效期上限，中间 CA 证书以实际起止时间验收。

```text
write sys/mounts/altasci-pqc-mtls-v3 type=pki description="AltasCI-PQC mTLS Issuing CA v3"
write sys/mounts/altasci-pqc-mtls-v3/tune max_lease_ttl=90000h
write sys/mounts/altasci-pqc-https-v3 type=pki description="AltasCI-PQC HTTPS Issuing CA v3"
write sys/mounts/altasci-pqc-https-v3/tune max_lease_ttl=90000h
write sys/mounts/altasci-pqc-general-v3 type=pki description="AltasCI-PQC General Issuing CA v3"
write sys/mounts/altasci-pqc-general-v3/tune max_lease_ttl=90000h
```

### 签发并注册三个中间 CA

在 WSL 使用与根注册相同的管理入口与管理端信任文件。脚本回读已发布的根文件及三个生产挂载，创建各自的 ML-DSA-87 内部密钥，签署并导入证书，验收默认 issuer、证书链和初始 CRL。运行时在提示处输入管理员令牌。

```bash
cd /mnt/c/Workspace/OpenBao-PQC
bash scripts/register-altasci-intermediates-v3.sh \
  https://secret.internal.altasci.com \
  artifacts/altasci-pqc/openbao-management-trust.pem \
  942150e9-70b7-26ff-f142-6c1884ae1bda \
  artifacts/altasci-pqc \
  http://pki.internal.altasci.com/altasci-pqc
```

脚本在 `artifacts/altasci-pqc/intermediates-v3/` 留存 PEM、CSR、用于发布的 DER 证书和 CRL。回传三个 issuer UUID、PKI key ID、有效期、CRL 验签和文件哈希。若中途失败，保留该目录，按报错和生产回读定位后再恢复。隔离环境重复执行时复用了原有三个密钥、证书与 issuer UUID，并刷新了 CRL。该脚本用于建立阶段，日常 CRL 刷新使用专用维护步骤。[中间 CA 注册脚本](scripts/register-altasci-intermediates-v3.sh)

每个中间 CA 的初始 CRL 有效期为 7 天，OpenBao 在到期前 24 小时进入自动重建窗口。静态站的文件需要独立刷新，并监控对外文件的 `nextUpdate`。三个中间 CA 的六个 DER 文件验收后，再开启阶段 5 的业务签发角色。通用 CA 先保留可管理的 issuer，按批准用途开通签发。[OpenBao CRL 配置](https://openbao.org/docs/api/secret/pki/#set-crl-configuration)

2026-12-22 生产注册与回读结果。每个 issuer 的证书和 CRL 均与 WSL 本地导出逐字节一致。证书已验证链与根 CRL，三个中间 CRL 各用对应中间证书验签。

| 默认 issuer | Issuer UUID | PKI key ID | 证书到期 UTC | 初始 CRL 到期 UTC |
| --- | --- | --- | --- | --- |
| `mtls-v3` | `2d4ff9bf-fe4d-a21e-7ba4-dc4ec3daa196` | `403846f0-2d0e-cb54-e2f5-685ee159a7d9` | `2036-12-22T03:49:48Z` | `2026-12-29T03:50:26Z` |
| `https-v3` | `33c82cba-5adf-64f6-191c-ed98ddb3f174` | `bbc6a3a4-42e3-d7cd-4ad2-47f0126071d1` | `2036-12-22T03:49:52Z` | `2026-12-29T03:50:30Z` |
| `general-v3` | `5b05cbdd-58c7-69cc-8929-3d2509688639` | `2e296757-c99b-728e-f1ab-f3e8c715a1c2` | `2036-12-22T03:49:56Z` | `2026-12-29T03:50:34Z` |

### 发布中间 CA 证书和初始 CRL

从 `artifacts/altasci-pqc/intermediates-v3/` 上传 `mtls-v3.der`、`mtls-v3.crl`、`https-v3.der`、`https-v3.crl`、`general-v3.der`、`general-v3.crl` 到同一个 `/altasci-pqc/` 静态目录。按根发布验收的方法逐个确认 HTTP 200 和文件哈希，并用相应的 `$issuer.pem` 验证中间 CRL 签名。

首次发布后，在拥有静态目录写权限的主机上，设置 `BAO_CA` 为管理端根 PEM、`ROOT_PEM` 为 `root-v3.pem`、`PUB_DIR` 为现有静态目录的实际路径，运行 `bash scripts/publish-altasci-crl.sh <issuer>`。脚本支持 `root-v3`、`mtls-v3`、`https-v3`、`general-v3`，校验 OpenBao 源文件、CRL 时间与序号后原子替换并回读。四个 issuer 已在同版本隔离实例和测试静态站完成更新与回读。中间 CRL 需在实际吊销后及时发布，并定期检查静态文件的有效期。[CRL 发布脚本](scripts/publish-altasci-crl.sh)

## 阶段 5 · 配置并验收分权签发

OpenBao 可以用独立 PKI 挂载、按路径授权的 ACL 策略及签发角色做到这项分权。岗位授权时核对人员继承的全部策略。具有其他挂载签发权限的身份会保留那些权限，根级管理身份需要单独保管。[OpenBao ACL 策略](https://openbao.org/docs/concepts/policies/) · [权限自查 API](https://openbao.org/docs/api/system/capabilities-self/)

| 身份示例 | 允许的范围 | 需要实测的拒绝场景 |
| --- | --- | --- |
| `pki-mtls-operator` | mTLS 的批准角色，分别签发服务端和客户端证书，并管理该挂载的叶证书和 CRL | HTTPS、通用 CA 和根级操作 |
| `pki-https-operator` | HTTPS 的批准服务端角色，以及该挂载的叶证书和 CRL | mTLS、通用 CA、客户端 EKU 和根级操作 |
| `pki-general-operator` | 通用挂载的查询、叶证书管理和 CRL。批准用途后由管理员开通角色 | HTTPS、mTLS、未经批准的用途和根级操作 |
| 根级管理员 | 管理所有 CA，包括根、中间 CA 轮换、签发模板与权限 | 用独立运维身份复验管理路由不可访问 |

三个岗位分别使用独立登录身份，并绑定各自挂载的 ACL。可使用 OpenBao `userpass`，也可通过既有身份源将人员或组映射到对应策略。在 OpenBao 中，内置 `root` 策略拥有全系统权限。生产运维身份的有效权限需同时核对其身份组和其他已绑定策略。[Userpass API](https://openbao.org/docs/api/auth/userpass/) · [Root 策略](https://openbao.org/docs/concepts/policies/#root-policy)

- [x] ACL 授予本挂载已批准的 CSR 签发路径、必要查询、按序列号吊销和 CRL 刷新。签发模板绑定 issuer UUID、算法、SAN、KU、EKU 和有效期。模板修改、角色授权、issuer 或密钥管理、CRL 策略修改与根级操作归管理员。由依赖方网络读取的静态 CRL 发布按阶段 0 交接的主机权限执行。
- [x] 已用生产的 HTTPS 与 mTLS 运维账号回读有效权限，本挂载可签发，跨挂载、根签发和 Transit 签名受限。两账号完成生产探针签发。算法、SAN、用途和 `8759h59m59s` 有效期边界已在同版本隔离环境验证。通用账号由现场管理员确认建立，通用 CA 保持备用。[PKI API](https://openbao.org/docs/api/secret/pki/) · [CEL 签发](https://openbao.org/docs/secrets/pki/quick-start-cel/)

本阶段交付 ACL 与身份映射、每个岗位的权限和请求验收矩阵、批准的叶证书期限表。共用根的 TLS 依赖方按用途验证受信的中间签发者及业务身份。

2026-12-22，在隔离的 OpenBao 2.7.4 中，用一个根和三个 ML-DSA-87 中间 CA 及三个独立 `userpass` 登录复验。mTLS 服务端和客户端、HTTPS 及通用用途角色均完成 CSR 签发、证书查询、按序列号吊销和 CRL 复验。跨挂载签发、吊销和刷新 CRL，修改角色及 CRL 策略，使用其他签发路由，根签署及卸载挂载的请求均返回 HTTP 403。生产建号与授权按本阶段的后续记录执行。

### 生产账号与签发范围

已在专用 Userpass 挂载 `altasci-pqc-ops-v3` 建立 `pki-mtls-operator`、`pki-https-operator`、`pki-general-operator`，账号各绑定对应中间 CA 的运维策略。登录令牌初始 1 小时，最长 8 小时。[Web UI 建号手册](OPERATOR-SETUP.md)是现场建号入口。下面的第一条命令是空环境的 WSL 建号方式，第二条用于安装或更新生产签发角色。

```bash
cd /mnt/c/Workspace/OpenBao-PQC
bash scripts/setup-altasci-operators-v3.sh \
  https://secret.internal.altasci.com \
  artifacts/altasci-pqc/openbao-management-trust.pem \
  942150e9-70b7-26ff-f142-6c1884ae1bda userpass
bash scripts/install-altasci-tls-roles-v3.sh \
  https://secret.internal.altasci.com \
  artifacts/altasci-pqc/openbao-management-trust.pem \
  942150e9-70b7-26ff-f142-6c1884ae1bda \
  artifacts/altasci-pqc/root-v3.pem
```

建号脚本对三条 ACL、三个账号及其令牌期限执行回读。角色安装脚本重新读取实际默认 issuer 的 UUID 和证书，验证链后安装并回读三个角色。现有配置存在差异时先检查生产实际状态。Web UI 使用 Username 登录，在 Mount path 填 `altasci-pqc-ops-v3`。[Userpass API](https://openbao.org/docs/api/auth/userpass/) · [OpenBao 2.7.4 Web 登录模板](https://github.com/openbao/openbao/blob/d4c90227aed1b223f313500d5aaccef7c39fdc3f/ui/app/templates/components/auth-form-options.hbs)

### 在 Web UI 手工建立运维账号

三套完整 ACL、登录入口、账号创建和权限验收见 [Web UI 建号手册](OPERATOR-SETUP.md)。

| 签发路径 | CSR 的身份与用途 |
| --- | --- |
| `altasci-pqc-https-v3/cel/sign/approved-https` | `altasci.com` 任意深度子域的 DNS SAN，支持单个最左端通配符，`serverAuth` |
| `altasci-pqc-mtls-v3/cel/sign/approved-mtls-server` | 同样的服务端 DNS SAN 范围，`serverAuth` |
| `altasci-pqc-mtls-v3/cel/sign/approved-mtls-client` | `altasci.com` 子域的具体 DNS SAN，或一个 `spiffe://altasci.com/` 下的 URI SAN，`clientAuth` |
| 通用 CA | 保留运维账号和挂载作为备用，明确用途后启用签发角色 |

每笔 HTTPS 或 mTLS 申请提交 ML-DSA-87 CSR 和正数 `ttl`，上限严格低于 `8760h`，证书到期日严格早于所用 issuer 到期日。`*.team.altasci.com` 可匹配该层主机，`*.*.altasci.com` 会被拒绝。用户可请求多条符合角色的服务端 DNS SAN，SPIFFE 客户端使用单一 URI 作为身份。[RFC 9525 §6.3](https://www.rfc-editor.org/rfc/rfc9525.html#section-6.3) · [SPIFFE ID 规范](https://spiffe.io/docs/latest/spiffe-specs/spiffe-id/)

在 OpenBao 2.7.4 中，动态角色的叶证书使用内置 SHA-1 派生 SKI，证书签名和主体密钥保持 ML-DSA-87，根和中间 CA 的 SKI 使用 SHA-384。叶证书若需要 SHA-384 SKI，CA 管理员可用同一 [角色生成工具](scripts/prepare-altasci-tls-role.py) 的固定 CSR 模式，同时绑定 CSR 公钥和 SAN。动态叶的 SKI 是当前与 CNSA 2.0 PKIX 草案的差异。[OpenBao 2.7.4 SKI 实现](https://github.com/openbao/openbao/blob/d4c90227aed1b223f313500d5aaccef7c39fdc3f/sdk/helper/certutil/helpers.go) · [CNSA 2.0 PKIX 草案 -08](https://datatracker.ietf.org/doc/html/draft-jenkins-cnsa2-pkix-profile-08)

同版本的隔离环境以实际 HTTPS、mTLS 运维账号验证了 `8759h59m59s`、多级子域、指定范围的单星号与 SPIFFE。`8760h` 及更长有效期、多重通配符、域外 DNS 或 SPIFFE、ML-DSA-65 均被拒绝。生产已回读三个签发角色，分别指向本阶段对应的 HTTPS 和 mTLS 中间 issuer UUID。2026-12-22，生产的 HTTPS 和 mTLS 运维账号登录、权限回读和 24 小时叶证书签发均通过。

原版动态角色会把生效时间向前拨 60 秒，因此申请期限在 60 秒以内时，证书可能在签发时已经过期。新版对 120 秒及以下的请求从当前时间计算有效期。在隔离环境验证了 30 秒请求和原有 365 天上限，安装脚本只自动更新完全匹配原版的角色。生产用 [本阶段的角色安装命令](#生产账号与签发范围)重新运行，看到三条 `Role verified` 后即可验收该更新。

### 运维人员用 CSR 签发

请按[日常运维手册](OPERATIONS.md#签发和交付证书)检查 CSR、签发、验链和交付。续签、吊销及 CRL 发布也使用该手册。

## 阶段 6 · 生产端到端验收

- [x] 在生产 OpenBao 为 HTTPS、mTLS 服务端和 mTLS 客户端分别签发 24 小时测试叶，确认 CSR 公钥、序列号、有效期、用途、SAN、链和 CRL。通用 CA 保持备用。
- [x] 使用生产签发的探针证书，在 WSL 回环上实际运行 Nginx 和 stunnel。验证严格 TLS 参数及传统组、混合组、错误签名、错误服务端名称、缺少客户端证书和错误客户端用途的拒绝。
- [x] 使用两类生产运维账号吊销三个测试探针，刷新并从 OpenBao 回读 HTTPS、mTLS 两份签名 CRL。用回读的 CRL 验证三个探针均被拒绝。
- [x] 将更新的两份 CRL 发布到静态站，比较公开下载的字节并验证客户端使用公开 CRL 拒绝已吊销探针。
- [ ] 将 CRL 定时更新和时效告警接入发布主机，按批准范围演练生产快照的隔离恢复并验收中间 CA。ACME 或 OCSP 按单独选定的范围验证其认证算法和版本支持。

本阶段记录生产签发、权限、握手、吊销和恢复的验收结果，以及每个范围内的通过和未通过项。

### 生产签发探针和 WSL 传输结果

2026-12-22，生产账号签出以下三个探针，起止时间为 `2026-12-22T08:02:08Z` 和 `2026-12-23T08:02:08Z`。本批探针在 WSL 的 `~/.local/state/altasci-pqc/v3-probes/run.ZfkY3Ywl`，私钥由本地运维会话保管。

| 探针 | SAN | 序列号 |
| --- | --- | --- |
| HTTPS | `pqc-test.altasci.com` | `46:97:b7:fc:33:8b:00:bd:01:e7:06:c1:fd:99:3d:24:62:36:92:78` |
| mTLS 服务端 | `mtls-test.altasci.com` | `66:12:d4:2c:57:9e:fa:ca:46:25:98:96:64:b9:ca:a0:e4:c5:02:67` |
| mTLS 客户端 | `spiffe://altasci.com/test/pqc-v3-client` | `22:e3:a0:a4:c4:cb:cf:96:33:be:ba:c4:20:70:23:5a:89:c6:39:38` |

由 WSL 运行 [传输验收脚本](scripts/test-altasci-transports-v3.sh)。准备支持本配置的 `nginx`、`stunnel4` 和 OpenSSL，stunnel 若在自定义位置可设置 `ALTASCI_STUNNEL` 指向可执行文件。脚本在回环启动临时监听。正常握手验收的 `PROBE_DIR` 使用本次签发脚本打印的有效探针目录。复验已吊销探针时，在命令末尾加 `--expect-revoked`，并使用当次已吊销的探针目录和当前已发布的 CRL。

```bash
cd /mnt/c/Workspace/OpenBao-PQC
: "${PROBE_DIR:?设为此次探针签发脚本打印的目录}"
bash scripts/test-altasci-transports-v3.sh \
  "$PROBE_DIR" \
  artifacts/altasci-pqc \
  http://pki.internal.altasci.com/altasci-pqc
```

| 验收项 | 实测结果 |
| --- | --- |
| Nginx 1.26.3 HTTPS | OpenSSL 3.5.10 观察到 TLS 1.3、`MLKEM1024`、`mldsa87`、`TLS_AES_256_GCM_SHA384`。链、CRL 和主机名验证通过，应用返回 `nginx-pqc-ok`。 |
| stunnel 5.74 mTLS | OpenSSL 对服务端的握手测得同一套 TLS 参数。stunnel 客户端到服务端实际转发成功，两端均记录新的 TLS 1.3 会话及 `TLS_AES_256_GCM_SHA384`，经过链验证、CRL 检查和已配置对端证书匹配。 |
| 阴性用例 | Nginx 和 stunnel 均拒绝仅 `X25519` 或 `X25519MLKEM768` 的连接。另验证 Nginx 拒绝传统握手签名和错误主机名，stunnel 拒绝缺少客户端证书与 `serverAuth` 的 HTTPS 证书充当客户端。 |

stunnel 测试用证书绑定方式是将经过 URI SAN 核对的客户端证书配置为允许的对端。测试包编译时使用 OpenSSL 3.4.0，WSL 实际动态链接 OpenSSL 3.5.10。验收覆盖 WSL 中的实际 Nginx 与 stunnel TLS 终止点，业务主机接入时按其版本、证书和身份规则复验。通过的 TLS 回显、临时配置和服务日志位于 `run.ZfkY3Ywl/transport.xgxzxCAT/`。[Nginx OpenSSL 参数](https://nginx.org/en/docs/http/ngx_http_ssl_module.html#ssl_conf_command) · [Debian stunnel 5.74 手册](https://manpages.debian.org/trixie/stunnel4/stunnel.8.en.html)

### 生产吊销与重新发布

HTTPS、mTLS 运维账号分别以序列号吊销上表中所属挂载的探针，随后刷新各自的 CRL。2026-12-22，生产回显确认三条吊销记录和两次 CRL 刷新，OpenBao 的两份新 CRL 均验签和回读通过。用它们检查三个探针均返回 `certificate revoked`。

| 文件 | CRL 序号 | 更新 UTC | 到期 UTC | SHA-256 |
| --- | --- | --- | --- | --- |
| `https-v3.crl` | `0x05` | `2026-12-22T08:08:12Z` | `2026-12-29T08:08:12Z` | `b229528364a256d41332ac9dc5b116bca55b389d74035110eabe0bb1b1fffe31` |
| `mtls-v3.crl` | `0x05` | `2026-12-22T08:09:49Z` | `2026-12-29T08:09:49Z` | `795394cf91afbe1cc70d5ceb6b9c15449670b54d64dde7e0cb7f8e05b705d560` |

管理员将验签后的两份 CRL 同名更新到内网静态站 `/altasci-pqc/`。2026-12-22，WSL 从生产静态站下载，两份文件均与表中哈希及 OpenBao 的版本一致。传输脚本使用 `--expect-revoked` 验证三张探针全部被拒绝，实际 Nginx HTTPS 客户端与 stunnel 客户端均因服务端证书已吊销而终止连接。证据目录为 `run.ZfkY3Ywl/transport.c1nv41W0/`。本地工作目录的 `intermediates-v3/` 保存核对后的最新版本，值班时以生产回读为准。[OpenSSL 证书验证](https://docs.openssl.org/3.5/man1/openssl-verify/)

文档复核时重新从生产 OpenBao 的四个默认 issuer 和内网静态站读取证书、CRL，确认版本一致、证书链有效、CRL 签名正确且 `nextUpdate` 尚未到达。静态站四份证书的类型均为 `application/x-x509-ca-cert`，四份 CRL 均为 `application/octet-stream`。本次 OpenSSL 验证按 DER 内容完成。公开参考配置规定的 HTTP 媒体类型为 `application/pkix-cert` 和 `application/pkix-crl`，现场发布站的响应类型待统一。[RFC 2585 §4](https://www.rfc-editor.org/rfc/rfc2585.html#section-4)

同日，用 OpenBao 2.7.4 在 WSL 隔离的单节点 Raft 环境完成一次模拟快照恢复。新建目标数据目录后恢复源快照，以源环境的 Shamir 解封份额启动，验证集群 ID、根证书、Transit 公钥和三张中间 CA 的 issuer UUID 保持一致。恢复后的根 PKI 通过同实例 Transit 签发新的 CRL，且由原根证书验签通过。HTTPS 运维账号恢复后可登录并签发新证书，快照前已吊销的测试叶仍被拒绝。[OpenBao Raft 快照命令](https://openbao.org/docs/commands/operator/raft/)

## 阶段 7 · 新体系交班

- [ ] [Web UI 建号手册](OPERATOR-SETUP.md)和[日常运维手册](OPERATIONS.md)已建立，记录签发分权、CRL 发布、公开信任材料及隔离恢复验证。交班时补录现场故障联系人、备份位置和恢复验收记录。已核实的公开标准继续维护在 [public/](public/README.md)。
- [ ] 交班人员从新工作目录按文档复现签发、查询、吊销与 CRL 回读，核对 HTTPS 和 mTLS 接入与 CA 轮换安排。生产变更记录只提交脱敏信息。

一个阶段完成后，记录执行日期、版本、批准的参数、实际回显及未完成项，再进入下一阶段。
