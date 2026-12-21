# 用 OpenBao 2.7.4 搭建私有后量子 CA

公开实践稿。面向负责内部证书、自动化签发和吊销运维的平台团队。文中的域名与地址是示例，实验数据来自独立测试实例。

OpenBao 2.7.4 可以在同一套私有 PKI 中完成 ML-DSA 根与中间 CA 管理、叶证书签发、自动化发证和 CRL 吊销。我们在 Debian WSL 上运行两个同版实例，用 OpenSSL 3.5.10 从客户端独立验证。根和中间 CA 的密钥均由 OpenBao 内部生成。证书链使用 ML-DSA，管理端的 TLS 1.3 密钥建立仅允许 `MLKEM1024`。[OpenBao 2.7.x 发布说明](https://openbao.org/community/release-notes/2-7-0/) · [TLS Listener 配置](https://openbao.org/docs/configuration/listener/tcp/)

## 从两个独立实例开始

根实例的 Raft 存储、解封材料和审计与在线实例独立。根实例生成 ML-DSA-87 自签根并限制 `pathLen=1`。在线实例生成 ML-DSA-65 中间密钥及 CSR，根实例审核并签发 `pathLen=0` 的中间证书。完成签名后，在线实例导入公开证书链并显式选择默认签发者。根服务关闭，在线实例继续签发。

| 操作 | OpenBao API | 验收 |
| --- | --- | --- |
| 根实例生成根 | `POST /v1/pki/root/generate/internal` | OpenSSL 验证自签名，核对公钥算法、指纹和路径长度。 |
| 生成中间 CSR | `POST /v1/pki/intermediate/generate/internal` | 记录 CSR 摘要并验证其公钥算法。 |
| 根签发中间证书 | `POST /v1/pki/root/sign-intermediate` | 验证根链及中间证书的 AIA、CDP 和 `pathLen=0`。 |
| 在线导入和启用 | `POST /v1/pki/intermediate/set-signed`、`POST /v1/pki/config/issuers` | 检查 issuer 与内部 key 关联，并确认默认 issuer。 |
| 业务签发 | `POST /v1/pki/sign/<role>` 或 `POST /v1/pki/issue/<role>` | 验证叶的公钥、SAN 和证书链。CSR 方式让私钥保留在申请端。 |

在线 HTTPS 可先使用短期 ML-DSA 自签名证书引导。运维端先校验证书指纹，签发 CA 就绪后换成该 CA 签发的服务端证书，重启解封，以私有根重新验证 TLS。测试握手报告 `TLSv1.3`、`mldsa65` 和 `MLKEM1024`，只提供 X25519 的客户端握手失败。私有根通过可信渠道单独分发。示例中的 `ML-DSA-65` 是叶公钥参数集，`MLKEM1024` 是 TLS 密钥交换组。[RFC 9881](https://www.rfc-editor.org/rfc/rfc9881.html) · [OpenBao PKI API](https://openbao.org/docs/api/secret/pki/)

## 把吊销流程跑到客户端

签发角色保留证书记录，吊销岗位以序列号定位叶。运维提交 `pki/revoke` 后，调用 `pki/crl/rotate` 重建 CRL，从 issuer 专用端点取出 DER，验证签名和过期时间，再发布到独立内网静态服务。客户端从证书扩展中的地址取数据，结合正确的中间证书和根证书执行 CRL 检查。

轮换中间 CA 时，先发布新链和新 CRL，再切换默认 issuer。保留旧证书原来指向的路径，使旧叶在过渡期仍能被正确验证。关闭旧 issuer 的签发权限后，该 issuer 仍能提供原链及 CRL。需要吊销中间 CA 时，由根实例吊销中间证书序列号并发布新的根 CRL。测试中，OpenSSL 用 `-crl_check_all` 拒绝了经由被吊销中间 CA 的旧链，同时接受了新链。[PKI 轮换操作](https://openbao.org/docs/secrets/pki/rotation-primitives/) · [RFC 5280](https://www.rfc-editor.org/rfc/rfc5280.html)

## ACME 能签发 ML-DSA 证书，账户仍使用 ES256

为签发挂载配置一个角色限定的 HTTPS 目录，并要求 External Account Binding（EAB）。客户端生成 ML-DSA CSR，完成 DNS-01，下载服务器证书和中间链。实验对同一域名使用两把叶密钥完成两次签发，再以原 ACME 账户吊销首张证书。OpenSSL 使用 CRL 拒绝了被吊销证书，第二张继续通过验证。

OpenBao 2.7.4 的 ACME 账户 JWS 列表未纳入 ML-DSA。原集成实验使用 ES256 和 HS256 EAB。运维演练另用 acme.sh 3.1.8 的 ES384 账户和 BIND 9 RFC 2136 更新实际 DNS，并使用外部生成的 ML-DSA-65 CSR 完成签发。若业务要求账户认证也避免传统公钥签名，受限 PKI API 是本次验证过的自动签发入口。ML-DSA 签发者启用 OCSP 后实测返回 `internalError`，证书撤销在本方案中通过 CRL 处理。[客户端操作步骤](acme-operator.md) · [v2.7.4 账户签名算法列表](https://github.com/openbao/openbao/blob/v2.7.4/sdk/helper/consts/jwt.go) · [RFC 8555](https://www.rfc-editor.org/rfc/rfc8555.html) · [RFC 9964](https://www.rfc-editor.org/rfc/rfc9964.html)

## 在服务端和客户端实测 mTLS

为两端分别建立只含 `serverAuth` 或 `clientAuth` 的签发角色。每端加载自己的叶证书和中间证书，单独配置可信根。对共享同一根的多个中间 CA，验证对端证书时同时匹配预期 SAN 和允许的中间签发者。先验证两级 CRL，再在真实 TLS 终止点检查协商结果和吊销策略。

使用 Go 1.27.4 在回环地址实测，双方使用 ML-DSA-65 身份并协商 TLS 1.3 和 `MLKEM1024`，应用返回 HTTP 200。省略客户端证书、使用错误 EKU、仅提供 X25519 或请求错误主机名均被拒绝。用 OpenSSL 3.5.10 的 `s_client` 访问同一个 Go 服务，可以验证服务端证书，但配置了客户端证书的测试连接仍收到 `certificate required`。部署前应以实际客户端和 TLS 终止软件的组合进行双向验收。[OpenSSL s_client](https://docs.openssl.org/3.5/man1/openssl-s_client/)

## 复现实验

在 Debian WSL 或兼容 Linux 上准备 Docker、OpenSSL 3.5+、使用 OpenSSL 的 curl、`jq` 和 Go 1.27+。从本仓库运行下列命令。安装脚本从固定摘要的官方镜像提取 OpenBao 2.7.4，测试从空存储创建两个回环实例。每次生成独立信任锚，退出时停止实验进程。初始化材料及测试私钥留在本机专用目录。

```bash
bash scripts/install-bao.sh
bash scripts/run-lab.sh
```

从概念验证进入上线时，先用实际客户端重复握手、证书验证和 CRL 刷新，再演练中间 CA 轮换与快照恢复。生产根的离线主机、管理网络、DNS 更新权限、静态发布服务的可用性与恢复时间以部署方批准的范围为准。实验结果和可执行命令见 [验收记录](test-results.md) 与 [运维手册](operations-runbook.md)。

快照恢复演练中，恢复目标的声明式审计设备使用了不同的 `file_path`，节点在解封后无法成为 active。匹配源实例的审计配置后，隔离目标成功恢复了默认 issuer 和吊销记录，并且能够重新签发。实际值班交接应包含源审计配置、快照摘要和解封保管记录。[复验日志](operations-test-2026-12-20.log)
