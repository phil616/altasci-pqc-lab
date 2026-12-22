# 在 OpenBao Web UI 建立 AltasCI-PQC 运维账号

这份手册从管理员登录开始，直到三个运维账号建立并完成权限回读。适用于生产 OpenBao **2.7.4**。HTTPS 和 mTLS 的三个签发角色已经注册，下面直接建立账号和授权。通用 CA 保留为备用。

## 1. 登录管理员账号并打开 Console

1. 打开[内网 OpenBao Web UI](https://secret.internal.altasci.com/ui/)，用当前管理员账号登录。
2. 点页面顶部的 **Console** 图标 `>_`。以下标为 `text` 的命令都在这个 Console 执行。每次粘贴一行，按 Enter，看到结果后再执行下一行。
3. 执行下面命令。继续前确认 `version` 为 `2.7.4`，`sealed` 为 `false`，`cluster_id` 为 `942150e9-70b7-26ff-f142-6c1884ae1bda`。

```text
read -format=json sys/seal-status
```

## 2. 建立三个 ACL 策略

在 Console 执行 `list sys/policies/acl`，看下表中哪些策略已经存在。已有策略进入详情页核对内容。对缺少的策略，在左侧打开 **Policies → ACL Policies**，点 **Create ACL policy** 或 **Create policy**。在 **Name** 填策略名，在 **Policy** 粘贴相应的整段 HCL，点 **Create policy**。三个代码块均可直接复制。

| 账号 | 策略名 | 管理范围 |
| --- | --- | --- |
| `pki-https-operator` | `altasci-pqc-https-operator-v3` | HTTPS 中间 CA |
| `pki-mtls-operator` | `altasci-pqc-mtls-operator-v3` | mTLS 中间 CA |
| `pki-general-operator` | `altasci-pqc-general-operator-v3` | 通用中间 CA，备用 |

### HTTPS 策略

**Name** 填 `altasci-pqc-https-operator-v3`。

```hcl
path "altasci-pqc-https-v3/cel/sign/approved-*" { capabilities = ["update"] }
path "altasci-pqc-https-v3/cel/roles" { capabilities = ["list"] }
path "altasci-pqc-https-v3/cel/roles/approved-*" { capabilities = ["read"] }
path "altasci-pqc-https-v3/issuer/+" { capabilities = ["read"] }
path "altasci-pqc-https-v3/certs" { capabilities = ["list"] }
path "altasci-pqc-https-v3/cert/+" { capabilities = ["read"] }
path "altasci-pqc-https-v3/revoke" {
  capabilities = ["update"]
  required_parameters = ["serial_number"]
  allowed_parameters = { "serial_number" = [] }
}
path "altasci-pqc-https-v3/crl/rotate" { capabilities = ["read"] }
```

### mTLS 策略

**Name** 填 `altasci-pqc-mtls-operator-v3`。

```hcl
path "altasci-pqc-mtls-v3/cel/sign/approved-*" { capabilities = ["update"] }
path "altasci-pqc-mtls-v3/cel/roles" { capabilities = ["list"] }
path "altasci-pqc-mtls-v3/cel/roles/approved-*" { capabilities = ["read"] }
path "altasci-pqc-mtls-v3/issuer/+" { capabilities = ["read"] }
path "altasci-pqc-mtls-v3/certs" { capabilities = ["list"] }
path "altasci-pqc-mtls-v3/cert/+" { capabilities = ["read"] }
path "altasci-pqc-mtls-v3/revoke" {
  capabilities = ["update"]
  required_parameters = ["serial_number"]
  allowed_parameters = { "serial_number" = [] }
}
path "altasci-pqc-mtls-v3/crl/rotate" { capabilities = ["read"] }
```

### 通用 CA 策略

**Name** 填 `altasci-pqc-general-operator-v3`。

```hcl
path "altasci-pqc-general-v3/cel/sign/approved-*" { capabilities = ["update"] }
path "altasci-pqc-general-v3/cel/roles" { capabilities = ["list"] }
path "altasci-pqc-general-v3/cel/roles/approved-*" { capabilities = ["read"] }
path "altasci-pqc-general-v3/issuer/+" { capabilities = ["read"] }
path "altasci-pqc-general-v3/certs" { capabilities = ["list"] }
path "altasci-pqc-general-v3/cert/+" { capabilities = ["read"] }
path "altasci-pqc-general-v3/revoke" {
  capabilities = ["update"]
  required_parameters = ["serial_number"]
  allowed_parameters = { "serial_number" = [] }
}
path "altasci-pqc-general-v3/crl/rotate" { capabilities = ["read"] }
```

保存后在 Console 再执行 `list sys/policies/acl`。看到表中的三个策略名再继续。若已有同名策略的内容不同，先核对差异及绑定该策略的身份，确认后再调整。[OpenBao ACL 策略接口](https://openbao.org/docs/api/system/policies/) · [OpenBao 2.7.4 策略表单](https://github.com/openbao/openbao/blob/d4c90227aed1b223f313500d5aaccef7c39fdc3f/ui/app/components/policy-form.hbs)

## 3. 启用独立的 Userpass 登录入口

在管理员 Console 运行以下查询。

```text
read -format=json sys/auth
```

在结果里找 `altasci-pqc-ops-v3/`。若已有该项且 `type` 为 `userpass`，继续下一步。若没有该项，执行下面一行，然后重新运行查询确认。若同名路径显示其他类型，先核对挂载用途。

```text
write sys/auth/altasci-pqc-ops-v3 type=userpass description="AltasCI-PQC v3 CA operators"
```

`altasci-pqc-ops-v3` 是登录入口。用户写入路径从 `auth/altasci-pqc-ops-v3/users/` 开始。[OpenBao 登录挂载接口](https://openbao.org/docs/api/system/auth/)

## 4. 生成密码并创建账号

先查看哪些账号已经存在。

```text
list auth/altasci-pqc-ops-v3/users
```

新挂载的用户列表为空时，Console 可能返回 404。第 3 步确认挂载存在后，可继续创建缺少的账号。已经存在的账号直接在第 5 步核对策略，避免重设密码。

每个新账号都用不同密码。用密码管理器生成并保存，或在管理员 Console 为每个新账号各执行一次下面的命令。结果里的 `data.random_bytes` 是 48 个十六进制字符。把这段字符保存到对应账号的密码条目中，然后用它替换下文的密码占位符。建立账号的请求才会把密码设到该账号上。[OpenBao 随机工具](https://openbao.org/docs/api/system/tools/#generate-random-bytes)

```text
write -format=json sys/tools/random/24 format=hex
```

Console 会显示密码生成结果和输入的命令。密码、生成结果和建号命令留在现场。需要隐藏输入时，可用仓库的[建号脚本](scripts/setup-altasci-operators-v3.sh)。

### 创建 HTTPS 账号

仅把 `HTTPS_PASSWORD` 换成 HTTPS 账号自己的密码，保留引号。

```text
write auth/altasci-pqc-ops-v3/users/pki-https-operator password="HTTPS_PASSWORD" token_policies=altasci-pqc-https-operator-v3 token_ttl=1h token_max_ttl=8h token_type=service
```

### 创建 mTLS 账号

仅把 `MTLS_PASSWORD` 换成 mTLS 账号自己的密码，保留引号。

```text
write auth/altasci-pqc-ops-v3/users/pki-mtls-operator password="MTLS_PASSWORD" token_policies=altasci-pqc-mtls-operator-v3 token_ttl=1h token_max_ttl=8h token_type=service
```

### 创建通用 CA 账号

仅把 `GENERAL_PASSWORD` 换成通用 CA 账号自己的密码，保留引号。

```text
write auth/altasci-pqc-ops-v3/users/pki-general-operator password="GENERAL_PASSWORD" token_policies=altasci-pqc-general-operator-v3 token_ttl=1h token_max_ttl=8h token_type=service
```

每次创建成功后，Console 会显示 `Success! Data written to` 和对应的账号路径。`token_ttl=1h` 和 `token_max_ttl=8h` 指登录令牌的期限。[Userpass 创建账号接口](https://openbao.org/docs/api/auth/userpass/#createupdate-user)

## 5. 管理员回读账号和策略

在管理员 Console 逐条执行。第一条应列出三个账号。逐个确认 `data.token_policies` 与第 2 步表格完全对应，并且 `token_ttl` 是 `3600` 秒、`token_max_ttl` 是 `28800` 秒。

```text
list auth/altasci-pqc-ops-v3/users
read -format=json auth/altasci-pqc-ops-v3/users/pki-https-operator
read -format=json auth/altasci-pqc-ops-v3/users/pki-mtls-operator
read -format=json auth/altasci-pqc-ops-v3/users/pki-general-operator
```

## 6. 用运维账号登录并核对分权

保留管理员窗口，另开一个独立浏览器会话，进入[内网 OpenBao Web UI](https://secret.internal.altasci.com/ui/)。选择 **Username**。在 **Mount path** 输入 `altasci-pqc-ops-v3`，然后输入账号名及其密码。若界面显示自定义登录入口 `altasci-pqc-ops-v3`，可直接选择该入口。[OpenBao 2.7.4 登录选项](https://github.com/openbao/openbao/blob/d4c90227aed1b223f313500d5aaccef7c39fdc3f/ui/app/templates/components/auth-form-options.hbs)

用 **HTTPS 账号**登录后，在该账号的 Console 执行下面一行。HTTPS 签发路径应为 `update`，mTLS 签发路径和根 CA 签发路径应为 `deny`。

```text
write -format=json sys/capabilities-self paths=altasci-pqc-https-v3/cel/sign/approved-https,altasci-pqc-mtls-v3/cel/sign/approved-mtls-server,altasci-pqc-root-v3/issuer/root-v3/sign-intermediate
```

用 **mTLS 账号**重新登录后执行下面一行。两个 mTLS 签发路径应为 `update`，HTTPS 签发路径和根 CA 签发路径应为 `deny`。

```text
write -format=json sys/capabilities-self paths=altasci-pqc-mtls-v3/cel/sign/approved-mtls-server,altasci-pqc-mtls-v3/cel/sign/approved-mtls-client,altasci-pqc-https-v3/cel/sign/approved-https,altasci-pqc-root-v3/issuer/root-v3/sign-intermediate
```

通用 CA 作为备用，以第 5 步的账号与策略回读为验收依据。把管理员的**账号列表、三个 `token_policies` 回读、HTTPS 和 mTLS 的权限查询结果**放到 `tmp` 或发给负责验收的人。下一步可用[运维签发验收脚本](scripts/test-altasci-operator-issuance-v3.sh)签发 HTTPS 和 mTLS 测试证书。[OpenBao 权限自查接口](https://openbao.org/docs/api/system/capabilities-self/)

### 常见卡点

| 现象 | 检查方法 |
| --- | --- |
| Console 建号返回 `403` | 回到步骤 1 的管理员会话，核对当前登录身份及集群，再重试当前命令。 |
| 建号返回找不到此路径 | 回读 `sys/auth`，确认 `altasci-pqc-ops-v3/` 为 `userpass`，并核对命令中的 `auth/altasci-pqc-ops-v3/users/`。 |
| 用户已经存在 | 按步骤 5 回读账号。遗失密码时由管理员通过该账号的 `/password` 接口重设。 |
| 密码正确但登录失败 | 核对 **Mount path** 为 `altasci-pqc-ops-v3`，用户名为表里的账号名。检查管理员用户列表是否包含该账号。 |
| 签发路径的回读权限有差异 | 用正在验收的运维会话重跑步骤 6。随后由管理员回读该账号策略，检查是否有额外的身份组授权。 |
