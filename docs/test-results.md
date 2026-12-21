# OpenBao 2.7.4 验收记录

测试环境为 Debian 13.8 WSL2、Linux amd64、OpenSSL 3.5.10、curl 8.14.1 和 Go 1.27.4。OpenBao 来自官方 2.7.4 镜像，发布提交为 `d4c90227aed1b223f313500d5aaccef7c39fdc3f`。实验使用临时私有根、独立实例、回环地址和 `pqc.test` 测试域。生产集群未接入本实验。[OpenBao 2.7.4 发布页](https://github.com/openbao/openbao/releases/tag/v2.7.4)

2026 年 12 月 20 日 22:37（北京时间）的完整实验以退出码 `0` 结束，记录了 28 条 `PASS`，并停止了两个实例。证书和 CRL 由实际 OpenBao 进程生成，再由 OpenSSL 独立检验。[脱敏运行日志](test-run-2026-12-20.log)

## 通过的项目

| 项目 | 实测结果 |
| --- | --- |
| 根 CA 与中间 CA | OpenBao 在独立实例内创建 ML-DSA-87 根密钥和两把 ML-DSA-65 中间密钥，`internal` 请求未返回 CA 私钥。OpenSSL 验证了根自签和两张中间证书，`pathLen` 分别为 1 和 0。 |
| CA 管理 | 导入签名后的中间证书，查询 issuer 和关联 key，显式选择默认 issuer。在线实例更换为自身 CA 签发的 HTTPS 证书，重启后经解封恢复了原签发者。 |
| 纯后量子 HTTPS | OpenSSL 报告 `TLSv1.3`、`mldsa65`、`MLKEM1024` 和 `Verification: OK`；只提供经典 X25519 的客户端握手失败。 |
| PKI API | 受限令牌完成 `issue` 和 `sign`。检查 DNS SAN、CSR 公钥一致性、完整链和 AIA/CDP 发布地址。按序列号列出、读取证书并比对 PEM。 |
| 签发限制 | 拒绝越权域名、RSA CSR、低于角色最低要求的 ML-DSA-44 CSR，分别返回 HTTP 400。签发令牌尝试调用吊销返回 HTTP 403。 |
| ACME 目录和账户 | 角色目录可用，通用目录按策略阻断，2.7.4 在该路径返回 HTTP 500 和明确的策略错误。无 EAB 的注册返回 `externalAccountRequired` 与 HTTP 401，提供 EAB 后注册成功。 |
| ACME DNS-01 与再次签发 | 同一域名用两把 ML-DSA-65 叶密钥完成两次 DNS-01 和签发。每次下载的链均含三张证书，两次叶证书序列号不同，OpenSSL 验证了域名及签名链。有效 DNS-01 配合 RSA CSR 时，最终签发返回 `badCSR` 与 HTTP 400。 |
| 叶证书吊销 | 通过 PKI API 按序列号吊销普通证书，通过原 ACME 账户吊销首张 ACME 证书。两张证书均出现在吊销列表，OpenSSL 使用同一份 ML-DSA-65 签名 CRL 拒绝两张旧证书，接受重新签发的 ACME 证书。 |
| 中间证书轮换 | 导入 v2 后 v1 继续担任默认 issuer，显式切换后新叶由 v2 签发。v1 关闭签发后仍提供原链及 CRL，未吊销的旧叶在重叠期继续通过校验。 |
| 中间 CA 吊销 | 重新启动根实例并吊销 v1，根生成 ML-DSA-87 签名 CRL 后停止。OpenSSL 使用两级 CRL 拒绝经 v1 的旧链，v2 的新链通过 `-crl_check_all`。 |

## 已核实的产品限制

| 项目 | 判定 |
| --- | --- |
| ACME 账户签名 | v2.7.4 的允许列表没有 ML-DSA。账户 JWS 必须使用此版本支持的算法，实验选择 ES256；证书公钥、证书签名及 TLS 密钥交换分别检查。 |
| OCSP | 同时启用挂载 OCSP 和签发者 `ocsp-signing` 时，使用实际 ML-DSA 叶证书构造的请求返回 HTTP 500，OpenSSL 将响应解析为 `internalError`。测试随后关闭 OCSP 并完成 CRL 验证。 |
| 生产兼容性 | 只验证 WSL 中的 2.7.4。生产 DNS、TLS 代理、HA、灾备恢复及终端信任分发需在生产同构的预发环境验收。 |

参考 [v2.7.4 ACME 签名算法列表](https://github.com/openbao/openbao/blob/v2.7.4/sdk/helper/consts/jwt.go) · [OpenBao 2.7.x 发布说明](https://openbao.org/community/release-notes/2-7-0/)。

## 运维手册复验

2026 年 12 月 20 日 22:54（北京时间），从空存储重复运行手册的主要命令，使用 Debian WSL2、OpenBao 2.7.4、两个专用 CA 实例以及一个隔离恢复实例。该次演练以退出码 `0` 结束。[运维复验日志](operations-test-2026-12-20.log)

| 新增验证 | 实测结果 |
| --- | --- |
| 初始化与权限 | 声明式审计有效。每台实例分别采用 3 份 Shamir、2 份解封门限。受限签发令牌可提交 CSR，独立吊销角色可按序列号吊销并重建 CRL。 |
| 独立发布点 | 中间证书携带外部根 AIA/CDP，叶证书携带对应 issuer 的 CDP。通过独立 HTTP 服务回读并验证 DER 和 CRL；OpenSSL 在深度 0 拒绝被吊销的叶，在深度 1 拒绝经被吊销中间 CA 的证书。 |
| 真实 ACME 客户端 | acme.sh 3.1.8 用 ES384 账户和 EAB 注册，使用 BIND 9.20.30 的 RFC 2136 更新单条 TXT，处理外部 ML-DSA-65 CSR，下载证书后清理 TXT。 |
| 轮换与回滚 | 用新 issuer 明确签发一张探针，切换默认后，受限签发令牌拿到 v2 链。默认 issuer 切回 v1 后可重新切到 v2。 |
| 备份与恢复 | 导出并检查根与在线实例的 Raft 快照。在线快照恢复到新实例后，用原集群的解封份额与令牌核对 v2 默认 issuer、叶吊销记录，并再次签发由 v2 验证通过的证书。 |
| 恢复失败条件 | 在独立试验中，恢复目标仅将声明式审计 `file_path` 改成另一个路径，日志报 `modifications to audit devices are not allowed`，节点无法进入 active。后续采用一致配置并完成恢复。 |

测试范围是单节点实例、内网 HTTP 发布和所列版本的客户端。生产 HA、Auto Unseal 及实际部署网络应按各自配置单独验收。[运维手册](operations-runbook.md) · [ACME 客户端手册](acme-operator.md)

2026 年 12 月 21 日 10:02（北京时间），再次从空存储运行 `scripts/run-lab.sh`，退出码为 `0`。重复通过 ML-DSA 签发与证书查询、角色与权限拒绝测试、ACME EAB 与 DNS-01 签发和再次签发、PKI API 与 ACME 吊销、issuer 轮换及中间 CA 吊销。该轮使用新生成的实验 CA。AltasCI 签发证书的 HTTPS 和 mTLS 回环验收另见 [AltasCI-PQC 验收记录](altasci-pqc.md#mtls-验收)。

同日复核值班操作。使用 AltasCI 签发的 HTTPS 测试叶、原 CSR 和内网发布的根与 HTTPS CRL，运行手册中的交付校验并生成两张证书组成的服务端链。在隔离的 OpenBao 2.7.4，使用仅有角色签发权限的测试身份和 OpenSSL 版 curl，经 `MLKEM1024` 提交 CSR 并提取证书及序列号。同一隔离环境的 `bao write` 收到 TLS 握手失败。管理员用 API `PATCH` 更新角色的 `issuer_ref` 后，原有允许域名、密钥参数和客户端用途约束保留。[AltasCI-PQC 值班操作手册](altasci-pqc-daily.md)
