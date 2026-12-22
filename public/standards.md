# 标准与来源

[公开技术规范首页](README.md)

标准状态核对日期为 **2026-12-22**。协议实现应查阅相关标准的勘误、更新以及 IANA 注册状态。表中的草案修订号为本参考配置的兼容性基准。

## 已发布的标准与参考资料

| 文献 | 状态及用途 |
| --- | --- |
| [NIST FIPS 203](https://csrc.nist.gov/pubs/fips/203/final) | 正式联邦标准，定义 ML-KEM 及 ML-KEM-1024 参数集。TLS 组标识来自相应 TLS 扩展文献 |
| [NIST FIPS 204](https://csrc.nist.gov/pubs/fips/204/final) | 正式联邦标准，定义 ML-DSA 及 ML-DSA-87 参数集 |
| [RFC 5280](https://www.rfc-editor.org/rfc/rfc5280.html) | IETF 标准轨，定义互联网 X.509 证书与 CRL 格式以及路径验证；勘误和更新见 [RFC Editor 状态页](https://www.rfc-editor.org/info/rfc5280) |
| [RFC 9881](https://www.rfc-editor.org/rfc/rfc9881.html) | IETF 标准轨，定义 ML-DSA 在 X.509 公钥、证书和 CRL 签名中的编码及标识 |
| [RFC 7093](https://www.rfc-editor.org/rfc/rfc7093.html#section-2) | 信息性 RFC，提供密钥标识构造示例。本配置选择 SHA-384 截断的第 2 种构造 |
| [RFC 2986](https://www.rfc-editor.org/rfc/rfc2986.html) · [RFC 7468](https://www.rfc-editor.org/rfc/rfc7468.html) | PKCS #10 证书请求格式和 PKIX 对象文本封装 |
| [RFC 2585](https://www.rfc-editor.org/rfc/rfc2585.html#section-4) | IETF 标准轨，包含 HTTP 证书和 CRL 对象的媒体类型约定 |
| [RFC 9846](https://www.rfc-editor.org/rfc/rfc9846.html) | IETF 标准轨，TLS 1.3 的现行基础规范，取代 RFC 8446 |
| [RFC 9525](https://www.rfc-editor.org/rfc/rfc9525.html) | IETF 标准轨，TLS 服务身份验证。mTLS 客户端业务身份另由应用策略规定 |
| [RFC 10024](https://www.rfc-editor.org/rfc/rfc10024.html) | IETF 标准轨，定义 TLS 1.3 的传统与后量子混合密钥建立组 |
| [RFC 8555](https://www.rfc-editor.org/rfc/rfc8555.html) · [RFC 9964](https://www.rfc-editor.org/rfc/rfc9964.html) | IETF 标准轨，分别描述 ACME 和 ML-DSA 的 JOSE/COSE 表示。选择自动登记协议时应单独规定客户端和服务端所支持的账户认证算法 |

## TLS 扩展和 CNSA 参考

| 文献 | 此处的使用方式 |
| --- | --- |
| [draft-ietf-tls-mlkem-11](https://datatracker.ietf.org/doc/html/draft-ietf-tls-mlkem-11) · [状态页](https://datatracker.ietf.org/doc/draft-ietf-tls-mlkem/) | 独立 ML-KEM TLS 密钥建立与 `MLKEM1024`。核对日期时处于 RFC 编辑队列，仍属 Internet-Draft |
| [draft-ietf-tls-mldsa-06](https://datatracker.ietf.org/doc/html/draft-ietf-tls-mldsa-06) · [状态页](https://datatracker.ietf.org/doc/draft-ietf-tls-mldsa/) | TLS 1.3 握手中使用 ML-DSA 与 `mldsa87`。核对日期时处于 RFC 编辑队列，仍属 Internet-Draft |
| [IANA TLS Parameters](https://www.iana.org/assignments/tls-parameters/tls-parameters.xhtml) | 密钥建立组、签名方案及密码套件的代码点。文献是否正式发布，以相应 IETF 或 RFC Editor 状态页为准 |
| [CNSA 2.0 PKIX 草案 -08](https://datatracker.ietf.org/doc/html/draft-jenkins-cnsa2-pkix-profile-08) · [CNSA 2.0 TLS 草案 -07](https://datatracker.ietf.org/doc/html/draft-becker-cnsa2-tls-profile-07) | 供比较证书、CRL 与 TLS 的选型。两份均为 Internet-Draft |

本配置独立定义私有 PKI 的证书用途、信任边界和互操作判据。CNSA 2.0 符合性应按适用的政策、最终技术规范和产品验证要求独立判定。若 TLS 草案有新修订或正式发布，应重新核对注册值、编码和协商约束，并在更新参考配置版本前复验互操作性。
