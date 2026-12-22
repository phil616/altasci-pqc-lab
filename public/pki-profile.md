# PKI 架构与证书配置

[公开技术规范首页](README.md) · [术语与标准](standards.md)

## 1. 体系与信任边界

参考配置采用以下两级 CA。叶证书为终端实体。

```text
根 CA
├── HTTPS 中间 CA ── 内网 HTTPS 服务端证书
├── mTLS 中间 CA ─── mTLS 服务端证书、mTLS 客户端证书
└── 通用中间 CA ──── 按明确用途定义的其他终端实体证书
```

- 根 CA 是通过可信渠道配置的信任锚，专用于中间 CA 证书和根 CRL 签名。根私钥的使用权必须与日常叶证书签发分离。三个中间 CA 各使用独立私钥，只签各自策略批准的叶证书和对应 CRL。
- 签发身份、签发密钥和 TLS 终端私钥必须保持用途分离。私钥应存放在受访问控制的加密边界内，具备符合风险要求的备份和恢复保护。支持不可导出的密钥实现时，应优先用于 CA 密钥。根证书通过经过身份验证的配置渠道分发，下载的公开证书应与可信根标识或指纹核对。
- 共用根的应用必须同时验证证书路径和工作负载身份。需要隔离 CA 用途时，依赖方应明确允许的中间签发者，并在身份授权时检查。各用途采用独立根信任域也可提供这种隔离，但属于不同的拓扑配置。[RFC 5280 §6](https://www.rfc-editor.org/rfc/rfc5280.html#section-6) · [TLS 身份授权](tls-profile.md#3-对端身份与证书链)

## 2. 算法与编码

| 项目 | 参考配置 |
| --- | --- |
| 根、中间和叶公钥 | ML-DSA-87，`id-ml-dsa-87` 为 `2.16.840.1.101.3.4.3.19` |
| X.509 证书和 CRL 签名 | 同一标识符的纯 ML-DSA-87，按 RFC 9881 编码 |
| 证书及 CRL 外层和待签名结构的算法标识 | 两处算法标识一致，`AlgorithmIdentifier.parameters` 字段省略。公钥的算法标识也省略该字段 |
| 对象传输 | X.509 证书与 CRL 采用 DER。需文本表示时使用相应的 RFC 7468 PEM 封装 |
| 密钥标识 | 证书 SKI 为 `subjectPublicKey` BIT STRING 的实际公钥八位组经 SHA-384 后取最左 160 位，采用 RFC 7093 第 2 种构造。AKI 的 `keyIdentifier` 与实际签发者 SKI 对应 |

SKI 的哈希输入是 BIT STRING 中的公钥值，省略 ASN.1 标签、长度和未使用位计数八位组。SKI 用于定位签发密钥。证书及 CRL 的信任由签名和路径校验建立。[FIPS 204](https://csrc.nist.gov/pubs/fips/204/final) · [RFC 9881](https://www.rfc-editor.org/rfc/rfc9881.html) · [RFC 7093 §2](https://www.rfc-editor.org/rfc/rfc7093.html#section-2) · [RFC 7468](https://www.rfc-editor.org/rfc/rfc7468.html)

## 3. X.509 v3 证书字段

| 字段 | 自签名根 | 中间 CA | TLS 叶证书 |
| --- | --- | --- | --- |
| `basicConstraints` | 关键，`cA=TRUE`，省略 `pathLenConstraint` | 关键，`cA=TRUE`，`pathLenConstraint=0` | 存在，`cA=FALSE`，省略 `pathLenConstraint` |
| `keyUsage` | 关键，`keyCertSign`、`cRLSign` | 关键，`keyCertSign`、`cRLSign` | 关键，`digitalSignature` |
| `extendedKeyUsage` | 省略 | 省略，具体用途由叶证书和依赖方策略约束 | 仅 `serverAuth` 或仅 `clientAuth`，按用途配置 |
| SKI / AKI | SKI 必须存在。AKI 可省略，存在时与自身 SKI 对应 | SKI 和指向根的 AKI 必须存在 | SKI 和指向实际签发者的 AKI 必须存在 |
| SAN | 省略 | 省略 | 必须包含获准身份。服务端使用一个或多个精确 DNS SAN，mTLS 客户端使用单个精确 DNS SAN 或 URI SAN |
| AIA `caIssuers` / CDP | 可省略 | 指向根 CA 公开证书及根 CRL | 指向实际中间 CA 的公开证书及其 CRL |

SKI 和 AKI 为非关键扩展。当叶的 `subject` 为空时，SAN 必须为关键扩展。两级拓扑由签发策略和信任配置共同限定。`pathLenConstraint=0` 限制有效路径中下级非自颁发中间 CA 的数量。通用中间 CA 的叶证书使用由具体应用声明的 `keyUsage`、EKU 与身份形式，应用必须明确认可该签发用途。[RFC 5280 §4.2](https://www.rfc-editor.org/rfc/rfc5280.html#section-4.2) · [TLS 身份配置](tls-profile.md)

## 4. 签发及有效期约束

- 签发方必须验证 PKCS #10 CSR 的签名并按审批策略确认公钥、标识、用途和有效期。证书内容由签发策略确定，CSR 中的扩展只在经确认且符合模板时采纳。终端持有签名私钥，并对请求的标识具有授权。[RFC 2986](https://www.rfc-editor.org/rfc/rfc2986.html)
- 序列号必须是大于零的整数，在同一 CA 的签发记录中唯一，编码长度遵循 RFC 5280 的 20 八位组上限。叶证书和中间证书的有效窗口必须受其签发者的有效期约束。短周期叶证书的有效期和续期窗口应依据部署周期与中间 CA 剩余寿命确定。[RFC 5280 §4.1.2](https://www.rfc-editor.org/rfc/rfc5280.html#section-4.1.2)
- CA 密钥版本、证书和签发记录必须可关联，并保留可恢复性。轮换时，新旧签发链可以并存，已签证书继续引用原版本的公开证书和 CRL。根信任锚的变更由依赖方的信任配置明确生效。[CRL 文档与换发约束](revocation-profile.md)
