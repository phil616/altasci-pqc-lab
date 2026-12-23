# AltasCI-PQC 生产 CA

本仓库用于 AltasCI Inc 的生产后量子 CA 重建。先盘点并退役旧 CA，再在同一个 OpenBao Server 内建立一张 25 年根证书和三张 10 年中间 CA 证书。三个中间分别用于 mTLS、HTTPS 和通用证书，签发权限按用途划分。

- [OPERATIONS.md](OPERATIONS.md) 是值班入口，涵盖新工作目录准备、HTTPS 和 mTLS 签发、续签、吊销、CRL 回读及定期维护。
- [交互式签发](OPERATIONS.md#交互式签发)使用 `bash scripts/issue-altasci-certificate.sh` 生成 CSR、登录签发并验证证书链。
<!-- - [OPERATOR-SETUP.md](OPERATOR-SETUP.md) 逐步说明如何用 Web UI 创建独立运维账号并验收权限。 -->
- [TASK.md](TASK.md) 保存重建步骤、验收证据和待落实事项。
- [AGENTS.md](AGENTS.md) 记录运维人员与智能体的协作方式，以及 OpenBao 版本和行为的核对来源。
- [公开技术规范](public/README.md) 提供产品无关的 PKI、证书、CRL 和 TLS 参考配置。

25 年生产根证书、三个 10 年中间 CA 证书及 CRL 已通过内网发布验收。HTTPS 和 mTLS 已完成生产签发、WSL Nginx 和 stunnel 握手、探针吊销及静态 CRL 客户端拒绝测试。同版本的隔离 Raft 恢复演练验证了 CA、HTTPS 签发和吊销记录。[验收记录](TASK.md#阶段-6--生产端到端验收)

## 隔离实验

`scripts/run-lab.sh` 是独立于生产 v3 的回环实验，用于复验 OpenBao 2.7.4 的基本 PKI、ACME、OCSP 行为、issuer 轮换及整链吊销。实验使用 ML-DSA-65 中间和叶证书，ACME 账户使用 ES256，EAB 使用 HS256。生产 v3 的日常签发使用 [运维手册](OPERATIONS.md)中的角色。[OpenBao PKI 接口](https://openbao.org/docs/api/secret/pki/)

本次重跑完成了 ACME DNS-01、EAB、重签和账户授权吊销。实验中的 ML-DSA OCSP 请求在启用后返回 HTTP 500 `internalError`，随后实验恢复使用 CRL。该结果记录的是本版本及实验配置的行为。

已验证环境为 Debian WSL、OpenBao 2.7.4、Go 1.27.4 和 OpenSSL 3.5.10。`curl` 须支持 `--curves MLKEM1024`。确保实验的回环端口 `18200`、`18201`、`18210`、`18211` 和 `18553` 空闲后，运行以下命令。

```bash
BAO_BIN="$HOME/.local/share/openbao-pqc-tools/bao-2.7.4" \
  GO_BIN="$HOME/.local/share/openbao-pqc-tools/go/bin/go" bash scripts/run-lab.sh
```

实验结束会停止本次启动的节点。输出中的 `Lab state` 指向这次运行的本地目录，包含测试私钥、初始化数据和令牌。保留需要的脱敏验收结果即可。
