# ACME DNS-01 客户端操作手册

本步骤配合 [运维手册第 12 节](operations-runbook.md#acme) 创建的 OpenBao 2.7.4 角色目录。实测客户端为 **acme.sh 3.1.8**（提交 `b97f768379c96213161ff2f8d2ae8a67dbf0411b`），使用带 OpenSSL 3.5.10 的 curl、BIND 9.20.30 和 RFC 2136 `nsupdate`。acme.sh 账户用 ES384，叶证书和 CSR 用 ML-DSA-65。ACME HTTPS 和管理 HTTPS 共享 OpenBao listener，本次实测仅启用 TLS 1.3 与 `MLKEM1024`。[acme.sh 3.1.8](https://github.com/acmesh-official/acme.sh/releases/tag/3.1.8) · [BIND 9 配置参考](https://bind9.readthedocs.io/en/v9.20.30/reference.html)

## 1. DNS 管理员授权 TXT 更新

用独立 RFC 2136 TSIG 密钥为指定节点授权。DNS 管理员在权威区配置一个 TSIG `key`，把下面的 `update-policy` 合并到现有 `zone` 中。示例授权 `acme-demo.` 只更新 `acme.svc.example.test` 的 DNS-01 TXT；生产用本组织各自的受控后缀、节点名和 TSIG 标识。将 TSIG key 文件通过保密渠道分发给 ACME 主机，权限 `0600`。

```conf
zone "svc.example.test" {
    type primary;
    file "zone.db";
    update-policy {
        grant acme-demo. name _acme-challenge.acme.svc.example.test. TXT;
    };
};
```

在已有 BIND 配置中，`update-policy` 与 `allow-update` 二选一。上线前在 OpenBao 所在的网络确认 `pki/config/acme.dns_resolver` 指向可解析该私有区的服务器。ACME 客户端的 `NSUPDATE_SERVER` 指向接收动态更新的权威服务，二者允许使用不同地址。

## 2. 注册账号

用专用服务账号运行以下命令。`ACME_HOME` 指向受保护的 3.1.8 工作目录，里面保留 `acme.sh` 和对应 `dnsapi/`；同一账号后续复用此目录。`WORK` 指向本次证书操作目录。`TRUST` 指向经核实的私有根证书，`EAB` 指向本机接收的 `0600` EAB JSON 文件，含 `id` 和 `key`。在目录启用了 `always-required` 的情况下，用角色目录下发的 EAB 注册。

```bash
umask 077
git clone --depth 1 --branch 3.1.8 https://github.com/acmesh-official/acme.sh.git "$HOME/.local/share/pqc-acme"
git -C "$HOME/.local/share/pqc-acme" rev-parse HEAD
```

确认提交与本手册开头的版本一致。源码目录作为此部署的客户端工作目录，适用于首次部署。已有目录的客户端应保留账户状态并走组织的软件升级流程。

```bash
set -euo pipefail
umask 077
ACME_HOME="$HOME/.local/share/pqc-acme"
ACME_SH="$ACME_HOME/acme.sh"
WORK=$(mktemp -d)
TRUST='/secure/trust/root.pem'
EAB='/secure/enrollment/eab.json'
DIRECTORY='https://bao.example.test:8200/v1/pki/roles/web/acme/directory'
ZONE='svc.example.test'
ACME_DNS="acme.$ZONE"

export CURL_HOME="$ACME_HOME/curl-config"
install -d -m 0700 "$CURL_HOME"
printf '%s\n' 'tlsv1.3' 'tls-max = 1.3' 'curves = MLKEM1024' 'noproxy = "*"' > "$CURL_HOME/.curlrc"
curl -fsS --cacert "$TRUST" "$DIRECTORY" | jq -e '.meta.externalAccountRequired'

"$ACME_SH" --home "$ACME_HOME" --server "$DIRECTORY" --ca-bundle "$TRUST" \
  --register-account --accountkeylength ec-384 -m "pki@$ZONE" \
  --eab-kid "$(jq -er '.id' "$EAB")" --eab-hmac-key "$(jq -er '.key' "$EAB")"
```

acme.sh 用命令行参数接收一次性 EAB，注册时参数可被有能力查看该进程命令行的账号看到。应在受控服务账号与任务环境中运行，关闭 xtrace 和高详细度调试，注册后清理交付文件。若注册失败，先核对 EAB 的角色目录、客户端信任根与本机 curl 支持的组。3.1.8 默认拒绝新建 `ec-256` 账户，本手册使用已通过验证的 `ec-384`。

## 3. 提交 ML-DSA CSR 并部署

将 RFC 2136 参数填为真实权威服务器地址和 key 文件。`--dnssleep` 的 2 秒为本地权威服务器演练值。跨节点或有递归缓存时，按 DNS 实际传播时间设定，用 OpenBao 视角的解析器观察 TXT 后再验收客户端订单。

```bash
export NSUPDATE_SERVER='dns-write.svc.example.test'
export NSUPDATE_SERVER_PORT=53
export NSUPDATE_ZONE="$ZONE"
export NSUPDATE_KEY='/secure/dns/acme-demo.key'

openssl genpkey -algorithm ML-DSA-65 -provparam ml-dsa.output_formats=seed-only -out "$WORK/acme-leaf.key"
openssl req -new -key "$WORK/acme-leaf.key" -out "$WORK/acme-leaf.csr" \
  -subj "/CN=$ACME_DNS" -addext "subjectAltName=DNS:$ACME_DNS"
"$ACME_SH" --home "$ACME_HOME" --server "$DIRECTORY" --ca-bundle "$TRUST" \
  --signcsr --csr "$WORK/acme-leaf.csr" --dns dns_nsupdate --dnssleep 2 \
  --cert-file "$WORK/acme-leaf.pem" --fullchain-file "$WORK/acme-chain.pem"

openssl verify -no-CApath -no-CAstore -CAfile "$TRUST" -untrusted "$WORK/acme-chain.pem" \
  -purpose sslserver -verify_hostname "$ACME_DNS" "$WORK/acme-leaf.pem"
cmp <(openssl req -in "$WORK/acme-leaf.csr" -noout -pubkey) \
    <(openssl x509 -in "$WORK/acme-leaf.pem" -noout -pubkey)
openssl x509 -in "$WORK/acme-leaf.pem" -noout -serial -issuer -dates
```

在业务终端验证服务端发送的链、主机名、ML-DSA 公钥和握手组，再部署新证书及其匹配的 `acme-leaf.key`。使用每次独立的工作目录，生成并保存配对的新 CSR 和私钥；业务部署以实际链验证和有效期为条件。ACME 账户用于再次签发和账户授权的吊销，值班时也可按主手册使用证书序列号执行行政吊销。证书吊销后仍须刷新并发布其 issuer 的 CRL。
