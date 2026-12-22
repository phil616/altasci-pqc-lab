# 吊销与公开发布配置

[公开技术规范首页](README.md) · [PKI 证书配置](pki-profile.md)

## 1. 吊销权限和覆盖范围

参考配置使用每个签发者直接签名的完整 X.509 v2 CRL。根 CRL 覆盖其签发的中间 CA 证书，各中间 CA 的 CRL 覆盖各自签发的叶证书。每份 CRL 必须与其适用的签发者及范围建立明确关联。根信任锚本身的退出通过依赖方的信任配置处理。[RFC 5280 §5](https://www.rfc-editor.org/rfc/rfc5280.html#section-5)

| CRL 字段 | 参考配置 |
| --- | --- |
| 签名 | 使用实际 CRL 签发者的 ML-DSA-87 私钥，其证书允许 `cRLSign` |
| `issuer`、AKI | 标识实际 CRL 签发者，AKI 与该签发者的 SKI 对应 |
| `thisUpdate`、`nextUpdate` | 两项均存在。验证时间须位于 `thisUpdate` 起至 `nextUpdate` 前的窗口内。允许的时钟偏差由依赖方策略声明 |
| `CRLNumber` | 对同一签发者及适用范围单调递增 |
| 吊销条目 | 以对应证书序列号和吊销时间确定；原因码按签发策略和 RFC 5280 表达 |

本配置使用完整的直接 CRL。采用增量 CRL、间接 CRL 或 OCSP 的系统应针对所采用的模型另行定义互操作范围。[RFC 5280 §5.2](https://www.rfc-editor.org/rfc/rfc5280.html#section-5.2) · [RFC 9881](https://www.rfc-editor.org/rfc/rfc9881.html)

## 2. 发布对象与地址

- 每一版本的 CA 证书和 CRL 应有稳定且可区分的 URI，对业务依赖方可达。AIA `caIssuers` 指向相应签发者证书，CDP 指向相应吊销列表。换发期间各代对象维持原有 URI 及匹配关系。[RFC 5280 §4.2.1.13](https://www.rfc-editor.org/rfc/rfc5280.html#section-4.2.1.13) · [RFC 5280 §4.2.2.1](https://www.rfc-editor.org/rfc/rfc5280.html#section-4.2.2.1)
- HTTP 发布单个 CA 证书时提供 DER，媒体类型为 `application/pkix-cert`。DER CRL 的媒体类型为 `application/pkix-crl`。签名提供对象完整性，分发通路还应满足可用性和时效要求。信任锚的配置权由独立的受信渠道控制。[RFC 2585 §4](https://www.rfc-editor.org/rfc/rfc2585.html#section-4)
- 发布间隔与缓存有效期应受 `nextUpdate` 和吊销传播目标约束。对同一签发者及范围，应避免以较旧版本覆盖已发布或已验证的新 CRL。旧中间证书仍受信期间，其仍在使用的证书与 CRL 应可定位和验证。[RFC 5280 §5.1.2.5](https://www.rfc-editor.org/rfc/rfc5280.html#section-5.1.2.5) · [RFC 5280 §5.2.3](https://www.rfc-editor.org/rfc/rfc5280.html#section-5.2.3)

## 3. 依赖方验证要求

依赖方必须校验 CRL 签名、签发者和适用范围、有效窗口，并按序列号检查证书。在两级路径中，中间 CA 状态由根 CRL 验证，叶状态由对应中间 CA 的 CRL 验证。本配置的严格验证要求依赖方在无法获得适用且仍有效的 CRL 时拒绝接受该路径。验证端可以使用签名正确、仍有效且符合新鲜度要求的缓存副本。[RFC 5280 §6.3](https://www.rfc-editor.org/rfc/rfc5280.html#section-6.3)

互操作判据应覆盖完整有效链、叶已吊销、中间 CA 已吊销、CRL 过期、签发者不匹配以及缓存回退。有效路径应通过，已吊销或缺少可用 CRL 的路径应被拒绝。依赖方已接受同一签发者及范围的新 CRL 时，应拒绝以较旧 CRL 替换，并可继续使用有效的新 CRL。
