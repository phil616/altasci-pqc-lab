# 私有后量子 CA 设计与部署手册

## 拓扑与信任边界

```mermaid
flowchart LR
    R[独立 OpenBao 根 CA<br/>ML-DSA-87]
    I[在线 OpenBao 签发 CA<br/>ML-DSA-65]
    P[内网证书与 CRL 发布点]
    C[业务证书客户端]
    A[ACME 客户端]
    I -->|传递 CSR| R
    R -->|传递中间证书和根证书| I
    R -->|离线导出根 CRL| P
    I -->|中间证书与签发 CRL| P
    C -->|受限 PKI API| I
    A -->|HTTPS ACME 加 DNS-01| I
    P -->|AIA 和 CDP| C
```

| 组件 | 实验参数 | 生产配置 |
| --- | --- | --- |
| 根 CA | 独立 OpenBao、单节点 Raft、ML-DSA-87、365 天、`pathLen=1` | 专用离线主机和独立存储，独立解封、审计与备份。根私钥保留在该实例或经过单独验证的 ML-DSA 密钥提供方。 |
| 签发 CA | 在线 OpenBao、单节点 Raft、两个 ML-DSA-65 签发者、30 天、`pathLen=0` | 专用实例、独立运行身份与存储。生产 HA、备份和恢复可单独验证。按签发用途和信任域划分挂载及权限。 |
| 叶证书 | ML-DSA-65，Web 角色默认 24 小时、上限 72 小时，允许 `pqc.test` 的具体子域名并拒绝通配符请求 | 内部专用 DNS 后缀，按用途拆分 TLS 服务器、客户端等角色，按服务分配 TTL 与 SAN 权限。 |
| 管理和 ACME HTTPS | TLS 1.3、`MLKEM1024`、ML-DSA 服务端证书；引导完成后使用本 CA 签发的证书 | 客户端预置私有信任锚，启用主机名验证。生产若部署代理或负载均衡，逐段核验 TLS 密钥交换及服务端证书。 |
| 发布与吊销 | 在线 issuer 专属 AIA/CDP，根 CRL 从离线实例导出并用 OpenSSL 本地验证 | 通过稳定的内网发布地址提供 DER 证书与 CRL，及时发布根 CRL，并在依赖方验证完整链及 CRL 更新。 |

实验以关闭根进程模拟离线窗口。根进程需要签发或发布新 CRL 时才启动，此过程在同一个 WSL 内完成。生产应在隔离主机间只搬运 CSR、公开证书和签名后的 CRL。根证书通过可信渠道分发并校验指纹，生产工作负载应使用专用信任库。ML-DSA 用于 X.509 公钥、证书和 CRL 签名，ML-KEM 用于 TLS 密钥建立。[RFC 9881](https://www.rfc-editor.org/rfc/rfc9881.html) · [OpenBao TCP Listener](https://openbao.org/docs/configuration/listener/tcp/)

## 初始化和签发

1. 分别初始化根与在线实例，为每台实例单独配置声明式审计、存储和解封。实验使用一份测试解封密钥，生产应在演练后确定份额、门限、保管人和恢复流程。管理端接入短生命周期令牌及分权策略。[声明式审计配置](https://openbao.org/docs/configuration/audit/)
2. 根实例调用 `POST /v1/pki/root/generate/internal`，指定 `key_type=mldsa`、`key_bits=87`、`max_path_length=1`。保留公开的根证书与根 CRL，并独立校验根自签名、公钥算法和路径长度。
3. 在线实例调用 `POST /v1/pki/intermediate/generate/internal`，使用 `mldsa` 和 `65`。在根实例审查 CSR 的用途、参数和公钥后，用 `POST /v1/pki/root/sign-intermediate` 签名。签发中间证书时设置 `max_path_length=0` 和合理的 TTL。生产在根签发前配置中间证书内的根 AIA/CDP，URL 应由在线可达的分发服务承接。
4. 在线实例调用 `POST /v1/pki/intermediate/set-signed` 导入中间证书与根链，确认中间 issuer 绑定生成 CSR 的内部 key。通过 `pki/config/issuers` 显式选定默认 issuer 并关闭 `default_follows_latest_issuer`。配置各 issuer 的 AIA/CDP，使用稳定的 issuer ID 避免切换默认值后旧证书指到新 issuer 的 CRL。生产可直接复用这些公开数据发布到独立分发点。
5. 使用保留证书的角色，即 `no_store=false`，便于按序列号查询与吊销。给常规签发者授予 `pki/issue/<role>` 或 `pki/sign/<role>`。前者由 OpenBao 生成并返回叶私钥，接收方需妥善处理响应。后者签署客户端持有私钥的 CSR。`key_bits=65` 在 OpenBao 2.7.4 的 ML-DSA CSR 策略中表示最低参数集。生产若要求固定参数集，需另行实施精确校验。[OpenBao PKI API](https://openbao.org/docs/api/secret/pki/) · [v2.7.4 CSR 校验实现](https://github.com/openbao/openbao/blob/v2.7.4/internal/builtin/logical/pki/cert_util.go)

### 在线 TLS 配置

部署时先用短期 ML-DSA 自签名证书引导，客户端显式固定其信任，签发 CA 就绪后安装专用叶证书和中间链。OpenSSL 生成供 Go 1.27 TLS 使用的私钥时可指定 `-provparam ml-dsa.output_formats=seed-only`。实验用 API 签发启用最终 HTTPS 的证书。生产将续签任务放在管理通路中，并在旧证书过期前验证替换与回退流程。

```hcl
listener "tcp" {
  address = "127.0.0.1:18210"
  tls_cert_file = "/path/to/leaf-plus-intermediate.pem"
  tls_key_file = "/path/to/leaf-key.pem"
  tls_min_version = "tls13"
  tls_max_version = "tls13"
  tls_key_exchange_preferences = ["MLKEM1024"]
}
```

## ACME

在签发挂载上配置 `pki/config/cluster.path` 为客户端可用的 HTTPS `…/v1/pki` 基础 URL。允许 `Replay-Nonce`、`Link` 和 `Location` 响应头。将 `allowed_roles` 限为专用角色，`allowed_issuers` 设为指定 issuer，`default_directory_policy=forbid`，`eab_policy=always-required`。从 `pki/roles/<role>/acme/new-eab` 按目录授权一次性 EAB 给各客户端。角色自身的 `issuer_ref` 也要纳入权限管理，OpenBao 允许被授权角色选择 `allowed_issuers` 之外的 issuer。使用 `…/v1/pki/roles/<role>/acme/directory` 作为客户端目录。[OpenBao ACME API](https://openbao.org/docs/api/secret/pki/#acme-certificate-issuance)

实验 DNS 服务仅在回环地址上提供客户端当前订单所需的 DNS-01 TXT 记录，ACME 验证器通过 `dns_resolver` 查询。生产以受限权限更新内网验证域的 TXT 记录，验证视角和业务 DNS 需分别核对。客户端为证书生成 ML-DSA CSR，账户使用 ES256 JWS，EAB 使用 HS256。RFC 9964 已为 JOSE 定义 ML-DSA，但 2.7.4 的 ACME 账户允许列表尚未实现。若上线门槛禁止经典账户签名，使用受限 PKI API 进行自动签发，ACME 继续作为兼容性测试项。[RFC 8555](https://www.rfc-editor.org/rfc/rfc8555.html) · [RFC 9964](https://www.rfc-editor.org/rfc/rfc9964.html) · [v2.7.4 ACME JWS 实现](https://github.com/openbao/openbao/blob/v2.7.4/internal/builtin/logical/pki/acme_jws.go)

## 轮换、吊销与恢复

- **签发者轮换**：先生成并导入新中间证书，验证新链、TTL、AIA/CDP 和 CRL，再同时审查默认 issuer、角色引用及 ACME 允许列表。切换后新证书由新 issuer 签发。旧 issuer 在存量证书退出前保留旧链与 CRL，可移除 `issuing-certificates` usage。只有业务退出完成或响应密钥事件时才由父 CA 吊销旧中间证书。
- **叶证书吊销**：运维通过 `POST pki/revoke` 按序列号吊销，ACME 证书也可由原账户通过 ACME 吊销。开启 `auto_rebuild`，配置 CRL 有效期和提前重建窗口。需要立即发布时，吊销后调用 `GET pki/crl/rotate`，核验 issuer 专属 CRL 已包含序列号，随后发布并观察客户端刷新。对签发者吊销，必须同步发布父 CA 的 CRL，并以验证整链的客户端验收。[OpenBao PKI API](https://openbao.org/docs/api/secret/pki/#rotate-crls) · [RFC 5280](https://www.rfc-editor.org/rfc/rfc5280.html)
- **客户端行为**：使用支持 ML-DSA 证书和 CRL 的工具。OpenSSL 可用 `verify -crl_check` 校验叶，用 `-crl_check_all` 逐级校验。正常的 TLS 握手与主动 CRL 检查是两个独立验收项。面向需要 OCSP 或 stapling 的客户端时，先核对其是否能执行并接受 CRL 策略。[OpenBao PKI 注意事项](https://openbao.org/docs/secrets/pki/considerations/)
- **恢复**：生产演练使用隔离的副本与受控的 Raft 快照，分别管理根和在线节点备份以及解封材料。恢复后比对根指纹、默认 issuer、密钥关联、最近签发记录和吊销状态，并用客户端完成端到端签发及 CRL 验证。先完成恢复、ACL、审计和发行点演练，再引入业务信任。
