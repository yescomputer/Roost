# Security Policy / 安全策略

## Reporting a Vulnerability / 报告安全漏洞

If you discover a security or privacy vulnerability in Roost (such as credential/Keychain leakage, URL scheme or deep-link injection, WebKit isolation bypass, or Share/Action extension sandbox issues), **please do not open a public GitHub issue**.

如果你发现 Roost 存在安全或隐私漏洞（例如凭据/Keychain 泄漏、URL Scheme/深链注入、WebKit 隔离绕过、扩展沙盒越权等），**请勿直接提交公开 Issue**。

Please report it privately using **GitHub Private Vulnerability Reporting** in this repository's **Security** tab (`Security → Advisories → Report a vulnerability`).

Please include:
- A clear description of the vulnerability and potential impact
- Minimal reproduction steps (using synthetic or redacted data only)
- Affected version / commit SHA and iOS / iPadOS version

---

## Sensitive Data Warning / 严禁提交敏感信息

**Never paste or attach any of the following in Issues, Pull Requests, Discussions, or crash reports:**
- Session cookies (`auth_token`, `ct0`, `twid`, etc.)
- `Authorization` headers, CSRF tokens, or Keychain items
- Unredacted HTTP request/response captures or real account credentials
- Apple Developer certificates (`.p12`, `.p8`), provisioning profiles (`.mobileprovision`), or personal `Local.xcconfig` files

**切勿在任何 Issue、PR、讨论或日志中附带**：真实 Cookie（`auth_token`、`ct0` 等）、请求令牌、未脱敏的抓包记录、账号凭据、签名证书或个人 `Local.xcconfig`。

---

## Security Architecture Highlights / 安全设计边界

- **Local-only credentials**: Sessions are stored in the iOS Keychain; no credentials are placed in the App Group shared container (`ShareInbox`).
- **Release binary verification**: `scripts/check-release.py` scans Release archives and dSYMs to guarantee Debug/Synthetic test harnesses never ship in Release builds.
- **No ATS relaxation**: All network traffic enforces standard HTTPS / TLS validation.
- **Protected diagnostic export**: Local diagnostic bundles require device authentication and automatically strip account and device identifiers.
