# Privacy Policy / 隐私说明

Roost is a local-first, ad-free third-party iOS / iPadOS client for X. There is no Roost backend server, no advertising SDK, and no analytics telemetry.

Roost 是本地优先、无广告的第三方 iOS / iPadOS X 客户端。本项目不设任何中转服务器，不集成广告 SDK，也不收集任何使用遥测数据。

---

## 1. Account Sessions & Credentials / 账号会话与凭据

- When you sign in via the in-app WebKit login flow, session cookies and credentials are stored **exclusively on your device** in the iOS Keychain and a per-account isolated `WKWebsiteDataStore` (`WKWebsiteDataStore(forIdentifier:)`).
- Roost never transmits your password, cookies, CSRF tokens, or account identifiers to any Roost-operated server.
- **Removing an account** from Roost deletes its Keychain credentials, isolated WebKit data store, cached timelines, local media and translation caches, reading history, and that account's local drafts and draft attachments on that device. Because iOS does not guarantee that uninstalling an app erases Keychain items, **remove all accounts inside Roost before uninstalling the app** if you want to clear both saved sessions (Keychain) and all remaining sandbox data.

## 2. Network Connections / 网络通信边界

All network requests go directly from your device without passing through any Roost proxy or backend:

| Destination | Purpose | Default State |
| --- | --- | --- |
| `x.com`, `api.x.com`, `upload.x.com`, `caps.x.com`, `*.twimg.com` | Reading timelines/posts, built-in translation, media loading, and user-initiated actions on X using your own signed-in session. | Active while signed in |
| `accounts.google.com`, `appleid.apple.com` | Optional third-party SSO sign-in flows allowed inside the isolated WebKit login sheet if you choose Google or Apple sign-in on X. | Only if selected during sign-in |
| `api.github.com`, `raw.githubusercontent.com` | Checking `yescomputer/Roost` Releases for newer versions (unauthenticated, no account data sent) and fetching user-configured public filter rule lists from GitHub. | Release check **disabled on launch by default**; manual check in *About*; rule lists only when configured |
| `hardlabor.ai` | Fetching the public `/api/listed` handle list for the hard-labor filter in *Local filters*, about once a day (unauthenticated, no X account data sent). | **Enabled by default**; stops when turned off |
| `media0.giphy.com` – `media3.giphy.com` | Loading GIF preview media only when browsing or selecting GIFs inside the composer. | Only on user action |
| Cloud translation service you configure | Translating posts and article paragraphs without sending X cookies or credentials. | Only after you authorize the destination and select the service |
| External websites you open | Links you tap inside posts open in the in-app browser (`SFSafariViewController`) or your system browser according to your preference. | Only on user action |

Roost removes common tracking parameters such as `utm_source` and `gclid` from web links you open, copy or share in the reader. It leaves recognized signed links intact. You can turn this off in *Settings → Browsing and navigation*.

打开、复制或分享阅读界面中的网页链接时，Roost 默认移除 `utm_source`、`gclid` 等常见跟踪参数，保留能识别的签名链接原样。你可以在“设置 → 浏览与导航”中关闭此功能。

With automatic translation enabled, **Translate ahead** is on by default. Roost may translate up to five upcoming posts or replies and their quoted posts, or three upcoming article paragraphs, even if you never scroll to them. You can turn off **Translate ahead** and **Article paragraphs** separately in *Settings → Translation*.

X receives post IDs for post translation. By default, articles follow your post service. When you use X for posts, articles use installed Apple translation languages on your device. You can also choose Apple or an authorized cloud service separately for articles. If the Apple language pair is unavailable, the original stays visible. A selected cloud service receives the corresponding text and may charge per request. Short article paragraphs may be sent together and long paragraphs may take several requests. Reading history only displays matching local translations and never requests new ones.

开启自动翻译后，“提前翻译”默认开启。Roost 可能提前翻译屏幕下方最多 5 条帖子或回复及其引用帖，或接下来的 3 个文章段落，即使你最终没有读到这些内容。你可以在“设置 → 翻译”中分别关闭“提前翻译”和“文章段落”。

选用 X 翻译帖子时，Roost 会将帖子 ID 发给 X。文章默认跟随帖子服务，帖子选用 X 时文章使用本机 Apple 翻译。你也可以单独为文章选择 Apple 或已授权的云端服务。缺少相应的 Apple 语言包时保留原文。选用的云端服务会收到相应正文，可能按次收费。多个短段落可能合并发送，长段落可能分多次发送。浏览历史只显示匹配的本地译文，不会发起新的翻译请求。

## 3. On-Device Data & Shared Container / 本机数据与共享容器

Roost saves recent searches on this device by default, separately for each account. In *Settings → Timelines and search*, you can stop recording searches and either clear or hide existing entries. Turning recording back on shows any entries you kept. Searches still go to X.

Roost 默认按账号在本机保存最近搜索。你可以在“设置 → 时间线与搜索”中关闭记录，并选择清空或隐藏已有的搜索历史。重新开启记录后，保留的搜索历史会重新显示。搜索请求仍会发送给 X。

- **Local storage**: Account records, drafts, filters, and preferences are stored locally in SwiftData / UserDefaults; disposable timeline, media, layout, and translation caches (and reading records once migrated) are stored locally in SQLite and sandbox files under the app container. No external package transmits data off-device.
- **Share Extension (`ShareInbox`)**: Items shared from other apps are staged in the App Group container (`group.<bundle-id>`) as temporary files with iOS file protection, imported into your active account's drafts when Roost opens, and then deleted from the shared container. No credentials or account databases are stored in the App Group.
- **Photos permission**: Roost requests **Add Only** (`NSPhotoLibraryAddUsageDescription`) when saving media you explicitly choose; it never reads your full photo library.
- **Face ID / Touch ID (`NSFaceIDUsageDescription`)**: Used strictly on-device to authorize diagnostic bundle exports.

## 4. Diagnostics & MetricKit / 本机诊断数据

- Roost subscribes to Apple's on-device `MetricKit` summaries and local structured logs (`OSLog`) strictly on your device to help debug performance or crash issues.
- **Nothing is uploaded automatically.** Exporting a diagnostic bundle requires explicit user action and device authentication (Face ID / Touch ID / passcode), and automatically strips account identifiers, device names, and credentials. You can read everything in the bundle before you share it.
- **Reporting an issue** opens GitHub's form in your browser with Roost's version, the system version and the device model (such as `iPhone17,1`) in the link. Nothing else is filled in, and nothing is posted until you submit the form.

## 5. Questions / 反馈

If you notice any unexpected network request, credential leak, or privacy/security vulnerability, please report it **privately** following [SECURITY.md](SECURITY.md) rather than posting sensitive details publicly. For general, non-sensitive questions about this policy, you may open a public GitHub issue.
