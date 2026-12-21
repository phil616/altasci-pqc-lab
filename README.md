# OpenBao 2.7.4 私有后量子 CA

本仓库包含两级 CA 的部署设计，以及一套可以在 Debian WSL 上从零运行的集成实验。根 CA 使用 ML-DSA-87，签发 CA 和实验叶证书使用 ML-DSA-65。OpenBao HTTPS 端点仅允许 TLS 1.3 和纯 ML-KEM-1024 密钥交换。两台实验 OpenBao 各自初始化，各自维护单节点 Raft 存储，只绑定 WSL 回环地址。

OpenBao 2.7.4 可以通过 ACME 签发纯 ML-DSA 证书。此版本的 ACME 账户 JWS 算法列表未包含 ML-DSA，实验账户使用 ES256。因此，若验收范围包含每一个认证签名，自动化应走受限的 PKI API，ACME 作为独立的互操作验证。吊销状态通过 ML-DSA 签名的 CRL 验证。OpenBao 2.7.x 的 ML-DSA 签发者缺少 OCSP 支持。[2.7.x 发布说明](https://openbao.org/community/release-notes/2-7-0/) · [v2.7.4 ACME 签名算法实现](https://github.com/openbao/openbao/blob/v2.7.4/sdk/helper/consts/jwt.go)

## 在 Debian WSL 运行

以下命令在 Debian shell 内执行。当前工作区在 `/mnt/c/Workspace/OpenBao-PQC`。需要运行中的 Docker、Bash、OpenSSL 3.5 或更新版本、链接 OpenSSL 的 curl、`jq` 和 Linux Go 1.27 或更新版本。Docker 用户需有读写 Docker daemon 的权限，安装脚本必要时使用 `sudo docker`。首次安装拉取镜像，首次构建下载已锁版本的 Go 依赖。

```bash
cd /mnt/c/Workspace/OpenBao-PQC
bash scripts/install-bao.sh
bash scripts/run-lab.sh
```

若 Go 1.27 安装在独立目录，可设置 `GO_BIN`。若已有官方 2.7.4 二进制，可跳过镜像安装并设置 `BAO_BIN`。

```bash
GO_BIN="$HOME/.local/share/openbao-pqc-tools/go/bin/go" bash scripts/run-lab.sh
```

安装脚本从固定摘要的官方镜像提取 `/usr/bin/bao` 到用户目录。测试脚本以当前 Linux 用户直接运行该二进制，退出时停止自己启动的进程。运行使用 `127.0.0.1:18200/18201`、`18210/18211` 和 `18553/UDP`，可重复运行。每次运行生成新的根和专用状态目录，默认在 `~/.local/state/openbao-pqc-lab/run.*`。该目录含实验私钥、EAB、初始化凭据和审计日志，权限为 `0700`。仓库内仅保存代码、文档和脱敏运行记录。

- [值班运维手册](docs/operations-runbook.md)
- [AltasCI-PQC 日常值班操作手册](docs/altasci-pqc-daily.md)
- [AltasCI-PQC 架构与 Web UI 构建流程](docs/altasci-pqc.md)
- [ACME DNS-01 客户端手册](docs/acme-operator.md)
- [公开实践文档草稿](docs/public-practice-draft.md)
- [架构与生产部署设计](docs/design.md)
- [验收结果](docs/test-results.md)
- [集成实验脚本](scripts/run-lab.sh)
