# AltasCI-PQC 运维与智能体协作指南

本指南覆盖仓库。重建期间以 [TASK.md](TASK.md) 的阶段和验收条件为依据。先确认本轮的范围是仓库更新、只读盘点、隔离演练或已批准的生产变更。现有脚本与实验代码须按目标版本和新体系参数重新评估。产品无关的参考配置放在 [public/](public/README.md)。

## 核对实际版本和环境

历史实验基线使用 OpenBao 2.7.4，官方二进制对应提交 `d4c90227aed1b223f313500d5aaccef7c39fdc3f`。实际操作前从目标服务器读回版本、构建日期、初始化和封存状态、存储类型。在 Web CLI 可读取 `sys/seal-status`。本地 `bao version` 用于识别客户端或实验二进制。[OpenBao 2.7.4 发布](https://github.com/openbao/openbao/releases/tag/v2.7.4) · [Seal 状态接口](https://openbao.org/docs/api/system/seal-status/)

在 Bash 中设置已确认的 OpenBao HTTPS 管理地址和可信管理端 PEM，仅输出核对字段。

```bash
set -o pipefail
: "${BAO_URL:?填入已确认的 OpenBao HTTPS 管理地址}"
: "${BAO_CA:?填入管理端可信 PEM 的路径}"
[[ "$BAO_URL" == https://* ]] || { printf 'BAO_URL 必须使用 HTTPS\n' >&2; exit 2; }
curl -qfsS --noproxy '*' --max-time 10 --cacert "$BAO_CA" \
  "${BAO_URL%/}/v1/sys/seal-status" |
  jq -e '{version,commit_date,initialized,sealed,storage_type,type,t,n}'
```

- 操作前核对目标集群、命名空间、挂载类型、PKI 插件版本和具体对象。对 issuer、角色、key 或证书分别使用已核对的 UUID、名称或序列号。生产管理端的信任文件、业务根和隔离实验根按用途分别验证。[挂载查询](https://openbao.org/docs/api/system/mounts/)
- 版本、构建或插件有变化时，查阅两版之间的发布说明和升级说明，核对目标 tag 或提交实际实现的端点、字段与默认值，并在隔离环境复验受影响的行为。生产快照的隔离验证需隔离 Transit 调用和证书发布目标。记录备份与恢复验收，按官方说明处理存储兼容。[OpenBao 发布列表](https://github.com/openbao/openbao/releases) · [升级指南](https://openbao.org/docs/guides/upgrade/) · [Raft 快照接口](https://openbao.org/docs/api/system/storage/raft/)

## 版本敏感的核对项

| 项目 | 核对来源 |
| --- | --- |
| CA 有效期、下级证书期限、issuer 用途与默认值 | [PKI API](https://openbao.org/docs/api/secret/pki/) · [挂载参数](https://openbao.org/docs/api/system/mounts/) · [2.7.4 普通 PKI 证书处理](https://github.com/openbao/openbao/blob/d4c90227aed1b223f313500d5aaccef7c39fdc3f/internal/builtin/logical/pki/cert_util.go) |
| CEL 角色和实际签发逻辑 | [CEL 配置说明](https://openbao.org/docs/secrets/pki/quick-start-cel/) · [2.7.4 CEL 角色源码](https://github.com/openbao/openbao/blob/d4c90227aed1b223f313500d5aaccef7c39fdc3f/internal/builtin/logical/pki/path_cel.go) · [2.7.4 签发路径](https://github.com/openbao/openbao/blob/d4c90227aed1b223f313500d5aaccef7c39fdc3f/internal/builtin/logical/pki/path_issue_sign.go) |
| 吊销、删除与静态发布 | [吊销接口](https://openbao.org/docs/api/secret/pki/#revoke-certificate) · [issuer CRL 接口](https://openbao.org/docs/api/secret/pki/#read-issuer-crl) · [Transit 密钥管理](https://openbao.org/docs/api/secret/transit/) |
| ACL、外部签名密钥与恢复 | [ACL 策略](https://openbao.org/docs/concepts/policies/) · [权限自查](https://openbao.org/docs/api/system/capabilities-self/) · [Transit 外部密钥](https://openbao.org/docs/api/system/external-keys/plugins/transit/) |
| ACME 账户签名和 TLS 协议状态 | [2.7.4 JWS 验证源码](https://github.com/openbao/openbao/blob/d4c90227aed1b223f313500d5aaccef7c39fdc3f/internal/builtin/logical/pki/acme_jws.go) · [公开标准索引](public/standards.md) |

## 运维与智能体的协作方式

- 使用 [TASK.md](TASK.md) 给出的阶段和验收条件。用户授权明确的常规操作可直接进行。实际删除、吊销或切换前，按当前生产回读核对具体对象及影响。让当前阶段的产物作为下一阶段的输入。
- 操作令牌由现场人员使用隐藏输入或受保护的本地文件提交。回显仅保留阶段需要的字段，例如状态、路径、版本、UUID、指纹和序列号。连接管理端时校验主机名和证书。敏感回显、私钥、解封材料和快照按现场规则保管。
- `403` 先核对目标、命名空间、会话与路径权限。`404` 区分空列表、对象缺失和端点差异。写入超时后先回读状态及审计记录，再决定是否重试。签发与生成密钥会产生新对象。[令牌自查](https://openbao.org/docs/commands/token/lookup/)
- 在阶段记录中说明实际版本、来源、隔离或生产环境、操作回显及未完成项。按验证范围修订文档。对外规范仅收录通用标准和产品无关配置，生产记录放在现场交接文档。
