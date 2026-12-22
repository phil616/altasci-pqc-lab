# HTTPS 与 mTLS 配置

[公开技术规范首页](README.md) · [PKI 证书配置](pki-profile.md)

## 1. 范围

本配置针对受控端点的纯后量子 TLS 会话，包括内网 HTTPS 和采用双向证书认证的 mTLS。TLS 终止点是验收边界。若代理重新建立另一段 TLS 会话，每个对外声明符合本配置的传输段均应分别满足下列要求。

## 2. TLS 配置参数

| 项目 | 参考配置 | 标识来源 |
| --- | --- | --- |
| 协议版本 | TLS 1.3 | [RFC 9846](https://www.rfc-editor.org/rfc/rfc9846.html) |
| 密钥建立 | 独立 `MLKEM1024`，NamedGroup `0x0202`，采用 FIPS 203 的 ML-KEM-1024 | [FIPS 203](https://csrc.nist.gov/pubs/fips/203/final) · [ML-KEM TLS 草案 -11](https://datatracker.ietf.org/doc/html/draft-ietf-tls-mlkem-11) |
| 握手签名 | `mldsa87`，SignatureScheme `0x0906`。HTTPS 验证服务端，mTLS 对两端分别验证 | [ML-DSA TLS 草案 -06](https://datatracker.ietf.org/doc/html/draft-ietf-tls-mldsa-06) · [IANA TLS 注册表](https://www.iana.org/assignments/tls-parameters/tls-parameters.xhtml) |
| 对称加密与握手散列 | `TLS_AES_256_GCM_SHA384`，`0x1302` | [RFC 9846 附录 B.4](https://www.rfc-editor.org/rfc/rfc9846.html#appendix-B.4) |
| 证书链 | 根、中间和 TLS 叶证书均使用 ML-DSA-87。对端发送叶和构造路径所需的中间证书，根由验证端信任配置提供 | [RFC 9846 §4.4.2](https://www.rfc-editor.org/rfc/rfc9846.html#section-4.4.2) · [RFC 9881](https://www.rfc-editor.org/rfc/rfc9881.html) |
| 握手模式 | 本基线采用完整证书握手，关闭 PSK 恢复和 0-RTT | [RFC 9846](https://www.rfc-editor.org/rfc/rfc9846.html) |

本基线的允许组与签名方案以表中值为准。不符合所列组或签名方案的端点应协商失败。RFC 10024 定义的混合组可用于其他部署配置。独立 ML-KEM 组、ML-DSA X.509 签名标识和 TLS 握手签名方案应分别验证。[标准状态](standards.md) · [RFC 10024](https://www.rfc-editor.org/rfc/rfc10024.html)

## 3. 对端身份与证书链

- **HTTPS 服务端**。客户端必须验证证书链、CRL 和 `serverAuth`，按 RFC 9525 将请求的 DNS 身份与证书 DNS SAN 匹配。本配置使用精确 DNS 标识，`commonName` 不作为身份匹配输入。[RFC 9525 §6](https://www.rfc-editor.org/rfc/rfc9525.html#section-6)
- **mTLS 服务端**。客户端必须执行服务端验链、证书用途和 DNS 身份检查，并依据业务配置检查允许的 mTLS 签发者。
- **mTLS 客户端**。服务端必须要求客户端证书，验证完整路径、CRL 以及 `clientAuth`，再按获准的 URI SAN 或 DNS SAN 和实际签发者做授权。业务身份策略应规定标识的精确匹配规则。链验证和 EKU 检查完成后仍须判断该身份是否有权访问目标服务。[RFC 5280 §6](https://www.rfc-editor.org/rfc/rfc5280.html#section-6) · [整链吊销检查](revocation-profile.md#3-依赖方验证要求)

## 4. 互操作判据

| 用例 | 符合条件 |
| --- | --- |
| 有效 HTTPS | 协商结果为表列 TLS 版本、组、签名和套件，服务端身份及整条链验证通过 |
| 有效 mTLS | 完成相同参数的握手，两端证书链、用途、吊销状态和业务身份均通过验证 |
| 对端仅支持传统或混合密钥建立组 | 本严格配置不能建立会话 |
| 握手只支持其他签名方案，或证书链含配置外签名 | 拒绝会话 |
| 对端名称错误、用途错误、证书已吊销或缺少所需的客户端证书 | 认证失败 |
| 同根下其他中间 CA 签发同名证书 | 对于配置了签发者约束的业务，必须拒绝该身份 |

算法和证书对象的支持情况应分别记录。互操作报告应标明 TLS 终止位置、各端实现版本以及依据的草案修订号或正式 RFC 编号。[标准与草案版本](standards.md)
