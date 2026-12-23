# AltasCI-PQC 日常运维手册

内网管理端运行 OpenBao **2.7.4**。本手册覆盖日常签发、证书查询、吊销和 CRL 发布。首次创建运维账号见 [Web UI 建号手册](OPERATOR-SETUP.md)。执行管理操作从[内网 OpenBao Web UI](https://secret.internal.altasci.com/ui/)进入。

## 常用场景入口

| 遇到的情况 | 按哪一节操作 | 完成后应看到 |
| --- | --- | --- |
| Nginx 新增内网 HTTPS 域名 | [交互式签发](#交互式签发)，选择 HTTPS 服务端 | 域名写入 DNS SAN，证书用途为 `serverAuth`，应用拿到新证书与中间链 |
| 两个服务通过 stunnel 双向认证 | [为 mTLS 两端签证书](#为-mtls-两端签证书) | 服务端和客户端各自的证书、私钥和用途匹配，两端建立经过身份校验的会话 |
| 证书即将到期或需要换私钥 | [到期续签和换钥](#到期续签和换钥) | 新证书有新的序列号，应用已经切换到新证书和对应私钥 |
| 证书归属不明或私钥泄露 | [查询、吊销和刷新 CRL](#查询吊销和刷新-crl)，再[从客户端验证吊销](#从客户端验证吊销) | 吊销记录已保存，新 CRL 已发布，客户端显示 `certificate revoked` |
| 检查 CRL 时效或维护根 CA | [定期维护](#定期维护) | 从客户端能取回有效 CRL，根连接器和证书的剩余有效期已检查 |

## 首次接手工作目录

在 Debian WSL 准备 OpenBao 2.7.4 CLI、支持 ML-DSA 的 OpenSSL（已验证 3.5.10）、`curl` 和 `jq`。本手册的命令从仓库根目录执行。CLI 可用仓库的[固定版本安装脚本](scripts/install-bao.sh)从 OpenBao 容器镜像提取，使用 Docker 时先确认能运行 `docker info`。

`artifacts/` 是本地工作目录，新检出时需要补齐信任材料。先由管理端负责人通过受信渠道交付并核对管理端信任 PEM，保存为 `artifacts/altasci-pqc/openbao-management-trust.pem`。业务根证书及三个中间证书可运行下列命令，从内网静态站恢复到运维脚本所需的位置。四个 SHA-256 值对应已验收的 v3 证书。

```bash
(
  set -euo pipefail
  trust="$PWD/artifacts/altasci-pqc"
  pub=http://pki.internal.altasci.com/altasci-pqc
  work=$(mktemp -d)
  trap 'rm -f -- "$work"/*; rmdir -- "$work"' EXIT
  for issuer in root-v3 https-v3 mtls-v3 general-v3; do
    curl -qfsS --noproxy '*' --max-time 15 "$pub/$issuer.der" -o "$work/$issuer.der"
  done
  (cd "$work" && sha256sum -c <<'SUMS'
41a2dc89d863922eb0d6aed82513390bc8f39b598c98c2a7661a215d11ba88df  root-v3.der
00ce2f30eeb6a90d0fc20f2226d0b2827044a699e9501bd700a76957530707c4  https-v3.der
c7d898d031ca4f01ee4b09e8d547b6217e492999c3f79ccac020df8ba7f23251  mtls-v3.der
0787fe1614f07645496f72033702beaee19588031a6655b316a454ad19909bcc  general-v3.der
SUMS
  )
  for issuer in root-v3 https-v3 mtls-v3 general-v3; do
    openssl x509 -inform DER -in "$work/$issuer.der" -out "$work/$issuer.pem"
  done
  openssl verify -x509_strict -check_ss_sig -CAfile "$work/root-v3.pem" \
    "$work/root-v3.pem" "$work/https-v3.pem" "$work/mtls-v3.pem" "$work/general-v3.pem"
  mkdir -p "$trust/intermediates-v3"
  install -m 0644 "$work/root-v3.der" "$work/root-v3.pem" "$trust/"
  for issuer in https-v3 mtls-v3 general-v3; do
    install -m 0644 "$work/$issuer.der" "$work/$issuer.pem" "$trust/intermediates-v3/"
  done
)
```

看到四个校验均为 `OK` 后，使用自己的运维账号开始操作。CRL 从内网发布点按需拉取。根连接器 accessor 单独交给 CA 管理员保管，日常叶证书签发不需要该值。[内网 CA 验收记录](TASK.md#阶段-4--建立三个-10-年中间-ca)

## 选账号和签发角色

| 用途 | 运维账号 | 签发路径 | CSR 的 SAN |
| --- | --- | --- | --- |
| HTTPS 服务端 | `pki-https-operator` | `altasci-pqc-https-v3/cel/sign/approved-https` | `altasci.com` 下任意深度的 DNS 子域，如 `app.team.altasci.com` 或 `*.team.altasci.com` |
| mTLS 服务端 | `pki-mtls-operator` | `altasci-pqc-mtls-v3/cel/sign/approved-mtls-server` | 同样的服务端 DNS 子域和单个最左端通配符 |
| mTLS 客户端 | `pki-mtls-operator` | `altasci-pqc-mtls-v3/cel/sign/approved-mtls-client` | `altasci.com` 下的具体 DNS 子域，或一个 `spiffe://altasci.com/` 下的 URI |
| 通用 CA | `pki-general-operator` | 备用 | 有明确用途时由 CA 管理员建立签发角色 |

运维人员负责本挂载的签发、查询、按序列号吊销和 CRL 刷新。CA 管理员负责根及中间 CA、账号、权限、模板和恢复。各运维账号通过 `altasci-pqc-ops-v3` 登录，常规登录令牌初始有效期为 1 小时。

## 交互式签发

在能访问内网 OpenBao 和 CRL 发布点的受信 Linux 或 Debian WSL 主机上，从仓库根目录运行。首次接手可先执行 `--check`，确认本机工具、生产集群及两条签发链可用。

```bash
bash scripts/issue-altasci-certificate.sh --check
bash scripts/issue-altasci-certificate.sh
```

系统自带的 OpenSSL 版本较低时，使用 `--openssl` 指定支持 ML-DSA-87 的 OpenSSL 3.5 或更高版本。可用 `--output-dir` 预设证书和私钥的保存目录。

```bash
bash scripts/issue-altasci-certificate.sh --check --openssl /opt/openssl-3.5/bin/openssl
bash scripts/issue-altasci-certificate.sh \
  --openssl /opt/openssl-3.5/bin/openssl \
  --output-dir "$HOME/AltasCI Certificates"
```

1. 选择 HTTPS 服务端、mTLS 服务端或 mTLS 客户端，按工单填写 SAN。多个 DNS 名称用空格分隔。mTLS 客户端也可填一个 `spiffe://altasci.com/team/worker` 格式的 URI。
2. 填写有效期，例如 `30d` 或 `24h`，必须严格短于 365 天。默认值依次为 30 天、7 天和 24 小时。未预设保存目录时，在交互提示中输入路径或回车使用默认目录。核对汇总并输入 `y`。
3. 脚本在当前机器生成 ML-DSA-87 私钥和 CSR，再隐藏输入对应岗位账号的密码。密码只用于本次登录，脚本退出时尝试注销临时会话。账号使用[上表](#选账号和签发角色)中的名称。
4. 看到“证书已验证并保存”后，从打印的目录取用 `fullchain.pem` 和配对的 `leaf.key`。目录默认位于 `~/.local/state/altasci-pqc/issued/`，同时保留 `leaf.csr`、`leaf.pem`、`issuer.pem`、`root.pem`、`crls.pem` 和签发记录 `issuance.json`。部署时按客户端配置分发业务信任根及 CRL。输出中的 CRL 是签发时的快照，部署端仍需更新 CRL。私钥只交给获授权的部署方。若应用方自行保管私钥并提交 CSR，按[手动流程](#签发和交付证书)签发。

可用 `OPENSSL_BIN` 和 `ALTASCI_OUTPUT_DIR` 设置常用路径，命令行选项优先。保存目录须支持 Linux 文件权限，脚本会为每次签发创建独立的 `0700` 子目录。可用 `BAO_BIN` 指定 OpenBao CLI，用 `ALTASCI_TRUST_DIR` 指定同布局的本地信任目录。

脚本优先使用 `artifacts/altasci-pqc/` 下与生产指纹一致的证书。材料缺失或指纹不符时，从 GitHub 下载公开 ZIP，失败或包内证书核验失败则尝试 CNB。安装 `unzip` 后可直接从新检出的仓库运行。脚本分别核对 RSA 管理端根与后量子业务根的固定 SHA-256 指纹，使用本次从内网取得的 CRL 校验证书链。[公开证书包来源](https://github.com/phil616/altasci-trust-certs) · [CNB 发布页](https://cnb.cool/altasci/altasci-trust-certs/-/releases)

若签发请求发出后失败，脚本保留本次 CSR 和私钥，并提示该目录尚未验收。先从 OpenBao 核对该工单对应的签发记录，再决定是否重试。脚本限定当前生产 v3 集群和 OpenBao 2.7.4，版本升级或轮换 CA 时按[版本核对说明](AGENTS.md#版本敏感的核对项)复验并更新脚本。

## 签发和交付证书

1. 记录申请人、用途、SAN、期限和工单。选择上表中对应的角色。证书使用 **ML-DSA-87** CSR，TTL 必须为正且严格小于 `8760h`。例如 `720h` 是 30 天。叶证书到期日须早于所用中间 CA 的到期日。
2. 申请人在应用环境生成密钥并保管私钥，只交付 CSR。下面是一张 HTTPS CSR 的生成示例。按实际申请替换 DNS 名称。

   ```bash
   umask 077
   openssl req -new -newkey ML-DSA-87 -noenc \
     -keyout app.key -out app.csr \
     -subj '/O=AltasCI Inc' \
     -addext 'subjectAltName=DNS:app.team.altasci.com'
   ```

3. 运维人员在 Debian WSL 将 CSR 保存为 `~/.local/state/altasci-pqc/requests/app.csr`。在签发前先用以下命令检查 CSR 自签、主体与 SAN，并与工单核对。

   ```bash
   openssl req -in "$HOME/.local/state/altasci-pqc/requests/app.csr" -verify -noout -text
   ```

4. 按申请改 `profile` 和 `ttl`，然后执行下面的签发命令。HTTPS 例子使用 `profile=https` 和 `ttl=720h`。支持的 `profile` 是 `https`、`mtls-server` 和 `mtls-client`。登录时输入相应运维账号的密码。

   ```bash
   cd /mnt/c/Workspace/OpenBao-PQC
   (
     set -euo pipefail
     umask 077
     profile=https
     ttl=720h
     case "$profile" in
       https)       ca=https; purpose=sslserver ;;
       mtls-server) ca=mtls;  purpose=sslserver ;;
       mtls-client) ca=mtls;  purpose=sslclient ;;
       *) printf 'Unknown profile %s\n' "$profile" >&2; exit 2 ;;
     esac
     bao="$HOME/.local/share/openbao-pqc-tools/bao-2.7.4"
     work="$HOME/.local/state/altasci-pqc"
     csr="$work/requests/app.csr"
     test -s "$csr"
     trust="$PWD/artifacts/altasci-pqc"
     issuer="$trust/intermediates-v3/$ca-v3.pem"
     export BAO_ADDR=https://secret.internal.altasci.com
     export BAO_CACERT="$trust/openbao-management-trust.pem"
     export BAO_TOKEN
     BAO_TOKEN=$("$bao" login -no-store -field=token -method=userpass \
       -path=altasci-pqc-ops-v3 "username=pki-$ca-operator")
     mkdir -p "$work"
     out=$(mktemp -d "$work/issued.XXXXXXXX")
     printf 'Issuance files: %s\n' "$out"
     "$bao" write -format=json "altasci-pqc-$ca-v3/cel/sign/approved-$profile" \
       "csr=@$csr" "ttl=$ttl" > "$out/response.json"
     jq -er .data.certificate "$out/response.json" > "$out/leaf.pem"
     cmp <(openssl req -in "$csr" -pubkey -noout) <(openssl x509 -in "$out/leaf.pem" -pubkey -noout)
     openssl verify -x509_strict -no-CApath -no-CAstore -purpose "$purpose" \
       -CAfile "$trust/root-v3.pem" -untrusted "$issuer" "$out/leaf.pem"
     cat "$out/leaf.pem" "$issuer" > "$out/fullchain.pem"
     openssl x509 -in "$out/leaf.pem" -noout -dates -ext subjectAltName,extendedKeyUsage
     jq -e '.data | {serial_number,not_before,expiration}' "$out/response.json"
   )
   ```

5. 核对实际 SAN、EKU、期限和序列号。交付 `leaf.pem` 与 `fullchain.pem`，由应用使用生成 CSR 时的私钥。客户端预装[已核对的业务根](#首次接手工作目录)。Nginx 配置 `ssl_certificate` 为 `fullchain.pem`，`ssl_certificate_key` 为配对的私钥，检查配置再重载。用实际客户端以申请域名连一次并核对当前证书的序列号。[Nginx TLS 证书配置](https://nginx.org/en/docs/http/ngx_http_ssl_module.html#ssl_certificate)

动态角色签出的叶证书以 OpenBao 2.7.4 的 SHA-1 派生 SKI。证书的主体公钥和签名均为 ML-DSA-87。根和中间 CA 的 SKI 使用 SHA-384。叶证书需要 SHA-384 派生 SKI 时，由 CA 管理员使用[固定 CSR 角色工具](scripts/prepare-altasci-tls-role.py)建立专用角色。[OpenBao 2.7.4 证书实现](https://github.com/openbao/openbao/blob/d4c90227aed1b223f313500d5aaccef7c39fdc3f/sdk/helper/certutil/helpers.go)

签发 120 秒及以下的证书前，由 CA 管理员在生产[重新运行角色安装命令](TASK.md#生产账号与签发范围)，使证书从请求发生时开始生效。新版安装脚本会回读验证三个角色。

## 为 mTLS 两端签证书

1. 两端各自在部署环境生成 ML-DSA-87 私钥和 CSR。服务端用实际连接域名，例如 `DNS:mtls.team.altasci.com`。客户端用已获准的 DNS 身份，或 `URI:spiffe://altasci.com/team/worker`。生成方法与 HTTPS 示例相同，分别更换文件名和 `-addext` 的 SAN。
2. 用 `pki-mtls-operator` [签发两次](#签发和交付证书)。服务端 CSR 使用 `profile=mtls-server`，验收 `serverAuth`。客户端 CSR 使用 `profile=mtls-client`，验收 `clientAuth`，并把实际 DNS 或 SPIFFE URI 与工单逐字核对。
3. 在两端分别部署自己的 `fullchain.pem` 和对应私钥，并配置对端信任、CRL 和身份规则。客户端验证服务端 DNS。服务端验证客户端证书、签发者及获准的应用身份。若 stunnel 使用 `verifyPeer` 绑定客户端证书，切换证书时也要更新允许的对端证书。
4. 用两端实际程序发一次应用请求。确认正向连接通过，并验证没有客户端证书时连接失败。仓库已用生产签发的测试证书跑过双端 stunnel。[实测记录](TASK.md#生产签发探针和-wsl-传输结果) · [stunnel 对端验证](https://manpages.debian.org/trixie/stunnel4/stunnel.8.en.html)

## 到期续签和换钥

1. 从部署中的 `leaf.pem` 读取到期日、序列号和 SAN，确认要更换的实例和证书。下面的退出状态可在值班时检查未来 7 天是否到期。

   ```bash
   openssl x509 -in leaf.pem -noout -enddate -serial -ext subjectAltName
   openssl x509 -in leaf.pem -noout -checkend 604800
   ```

2. 用申请方的新密钥生成 CSR，走[对应角色的签发流程](#签发和交付证书)，取得有新序列号的证书。对新证书校验主体公钥、链、SAN、用途和到期时间。
3. 一起部署新私钥和新证书，必要时同步对端的证书绑定。用实际客户端连接并确认它看到新序列号，随后从业务配置中移除旧证书和旧钥。例行到期由证书有效期处理。若旧私钥已泄露或需提前阻断旧证书，按下一节吊销并发布 CRL。

## 查询、吊销和刷新 CRL

私钥泄露、证书误签或需要提前停用时，从工单或签发响应取得序列号。只有 PEM 时，用 `openssl x509 -in leaf.pem -noout -issuer -serial -dates -ext subjectAltName` 核对归属，并把序列号每两位加一个冒号。换证与吊销的先后按事件影响安排，已泄露的私钥须停止使用。

使用签发该证书的岗位账号登录 Web UI。以 HTTPS 为例，在 Console 逐条执行。将 `SERIAL_NUMBER` 替换为实际序列号。mTLS 操作用同样的命令，把三个路径中的 `altasci-pqc-https-v3` 换成 `altasci-pqc-mtls-v3`。若第一条返回 404，先核对签发挂载和序列号格式。

```text
read -format=json altasci-pqc-https-v3/cert/SERIAL_NUMBER
write -format=json altasci-pqc-https-v3/revoke serial_number=SERIAL_NUMBER
read -format=json altasci-pqc-https-v3/crl/rotate
```

先用第一条核对证书归属和序列号，再执行吊销。第二条应返回 `revocation_time`，第三条应返回 `success: true`。记录两条回显并立即更新静态发布点。吊销会使该证书永久失效。误选证书时需签发并部署替代证书。[OpenBao 吊销接口](https://openbao.org/docs/api/secret/pki/#revoke-certificate) · [OpenBao CRL 接口](https://openbao.org/docs/api/secret/pki/#rotate-crls)

### 发布主机上的更新命令

在已部署 `/altasci-pqc/` 静态目录且有写权限的主机，从仓库根目录配置以下变量。把 `PUB_DIR` 换成该主机实际的发布目录。`BAO_CA` 是 OpenBao 管理端的信任文件，`ROOT_PEM` 是 AltasCI-PQC 业务根。两份 PEM 可从现场已核对的副本获取。

```bash
export BAO_CA="$PWD/artifacts/altasci-pqc/openbao-management-trust.pem"
export ROOT_PEM="$PWD/artifacts/altasci-pqc/root-v3.pem"
export PUB_DIR='/实际的静态发布目录'
bash scripts/publish-altasci-crl.sh https-v3
```

按本次更新对象选择 `root-v3`、`https-v3`、`mtls-v3` 或 `general-v3`。脚本从 OpenBao 读取 DER CRL，检查签名、时间和序号，原子替换同名文件，最后通过客户端 URL 核对发布字节。成功时输出 `CRL signature and HTTP readback verified` 和时间。静态发布基址为 `http://pki.internal.altasci.com/altasci-pqc`。[CRL 发布脚本](scripts/publish-altasci-crl.sh)

文档复核时，静态站四份证书与四份 CRL 分别返回 `application/x-x509-ca-cert` 和 `application/octet-stream`。下面的 WSL 验收按 DER 内容验证。需要按公开参考配置服务依赖方时，把 `.der` 和 `.crl` 的 HTTP 类型分别配置为 `application/pkix-cert` 和 `application/pkix-crl` 后回读确认。[RFC 2585 §4](https://www.rfc-editor.org/rfc/rfc2585.html#section-4)

### 从客户端验证吊销

发布后从能访问内网静态站的 WSL 执行。把 `leaf` 改为该旧证书的 PEM 路径。HTTPS 用 `issuer=https-v3`，mTLS 用 `issuer=mtls-v3`。这段命令同时使用根 CRL 和所属中间 CA 的 CRL 检查整条链。

```bash
cd /mnt/c/Workspace/OpenBao-PQC
(
  set -euo pipefail
  issuer=https-v3
  leaf="$HOME/.local/state/altasci-pqc/requests/leaf.pem"
  test -s "$leaf"
  trust=artifacts/altasci-pqc
  pub=http://pki.internal.altasci.com/altasci-pqc
  check=$(mktemp -d)
  trap 'rm -f -- "$check/root.crl" "$check/issuer.crl" "$check/chain.pem"; rmdir -- "$check"' EXIT
  curl -qfsS --noproxy '*' --max-time 15 "$pub/root-v3.crl" -o "$check/root.crl"
  curl -qfsS --noproxy '*' --max-time 15 "$pub/$issuer.crl" -o "$check/issuer.crl"
  openssl crl -inform DER -in "$check/root.crl" -out "$check/chain.pem"
  openssl crl -inform DER -in "$check/issuer.crl" -noout -lastupdate -nextupdate
  openssl crl -inform DER -in "$check/issuer.crl" >> "$check/chain.pem"
  openssl verify -x509_strict -no-CApath -no-CAstore -crl_check_all -CRLfile "$check/chain.pem" \
    -CAfile "$trust/root-v3.pem" -untrusted "$trust/intermediates-v3/$issuer.pem" "$leaf"
)
```

用有效期尚未结束的叶证书验收吊销。预期结果为 `error 23 at 0 depth lookup: certificate revoked`。已过期证书的历史吊销状态以吊销记录和当时发布的 CRL 为准。若仍为 `OK`，从 OpenBao 回读同一中间 CA 的最新 CRL，并核对静态站的文件版本、缓存和应用实际使用的 CRL。若报 `unable to get certificate CRL` 或 `CRL has expired`，先检查下载文件、对应签发链和 `nextUpdate`。生产三张探针已经用静态站的实际文件验证过吊销。[验收记录](TASK.md#生产吊销与重新发布) · [OpenSSL 证书验证](https://docs.openssl.org/3.5/man1/openssl-verify/)

## 常见故障

| 现象 | 先查什么 |
| --- | --- |
| 签发或吊销返回 `403` | 确认当前登录的是对应中间 CA 的运维账号，令牌仍有效。按建号手册第 6 步查询该路径的权限。 |
| 签发提示 `CSR, SAN or validity is not allowed by this role` | 检查 CSR 是否为 ML-DSA-87，DNS 或 URI 是否属于所选角色的范围，`ttl` 是否小于 `8760h` 并落在 issuer 剩余寿命内。 |
| 应用更新后 TLS 校验失败 | 检查服务实际加载的私钥是否与叶证书配对，`fullchain.pem` 是否含对应中间证书，以及客户端实际使用的主机名、EKU、信任根和 CRL。mTLS 另核对对端身份授权。 |
| OpenBao 已吊销，客户端仍接受证书 | 先从客户端网络下载并验证 CRL，再检查应用是否加载了这份 CRL、是否开启了链的吊销检查。 |

## 定期维护

| 检查 | 运维节奏 |
| --- | --- |
| 中间 CA CRL | 发布机可每小时拉取。OpenBao CRL 有效期为 7 天，到期前 24 小时进入自动重建窗口。以从客户端网络下载的 CRL 的 `nextUpdate` 为准，建议在剩余 12 小时内告警。吊销后立即发布。 |
| 根 CRL | CA 管理员建议每两周执行 `read -format=json altasci-pqc-root-v3/crl/rotate`，并更新 `root-v3.crl`。根 CRL 有效期为 30 天。 |
| 根 Transit 连接器 | CA 管理员每周用现场保管的 accessor 续期。Web Console 命令为 `write -format=json auth/token/renew-accessor accessor=实际值`。确认 `renewable=true` 和 `lease_duration=2592000`。 |
| 证书到期 | 按业务约定设置续签提前量，记录签发序列号与部署位置。CA 管理员还需检查中间及根 CA 的剩余寿命。 |

发布主机应保有可靠的 OpenBao 出站连通性，以及静态目录写权限。管理入口 HTTPS 证书换发后，更新发布机和根连接器用于验证该入口的信任材料。连接器令牌续期通过专用 accessor 完成。[OpenBao 令牌续期接口](https://openbao.org/docs/api/auth/token/#renew-a-token-accessor)

## 备份和恢复验收

CA 管理员在批准的备份位置保存 OpenBao Raft 快照。以单独的管理会话运行 `bao operator raft snapshot save <受保护目录>/altasci-raft.snap`，检查文件存在并登记 SHA-256、日期与集群 ID。按现场保管规则保护快照、Shamir 解封份额及恢复所需配置。对已发布 CRL 独立保留版本记录。[OpenBao Raft 快照命令](https://openbao.org/docs/commands/operator/raft/)

在 OpenBao 2.7.4 隔离的单节点 Raft 环境中，已将模拟快照恢复到新建的数据目录，用源集群的 Shamir 份额解封。恢复后核对了原根证书、根公钥和三个中间 issuer UUID，使用恢复的同实例 Transit 刷新并验签根 CRL。HTTPS 运维账号可登录并签出新证书，快照前已吊销的证书仍被拒绝。

生产恢复演练需在隔离网络中保证已保存的 Transit 地址连接恢复环境，并检查连接器的令牌期限和管理 TLS 信任。恢复期间管理请求可能暂时超时，先从 `sys/seal-status` 确认解封和启动状态，再尝试后续操作。恢复后逐项核对根指纹、中间 issuer UUID、运维权限、续签和吊销记录。比较恢复实例的 CRL 与内网已发布的版本，补齐快照之后发生的吊销记录再重新发布。[Raft 恢复接口](https://openbao.org/docs/api/system/storage/raft/#restore-raft-using-a-snapshot)
