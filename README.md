<div align="center">

<img src=".github/screenshots/icon.png" width="120" alt="Roost 图标">

# Roost

**一个安静、原生、没有广告的 X 客户端，给 iPhone 和 iPad。**

开源 · 免费 · 无广告 · 无追踪

[English](README.en.md) · [安装](#安装) · [隐私说明](PRIVACY.md) · [参与贡献](CONTRIBUTING.md)

<img src=".github/screenshots/zh-home.jpg" width="250" alt="首页时间线"> <img src=".github/screenshots/zh-home-dark.jpg" width="250" alt="深色模式与 X 翻译"> <img src=".github/screenshots/zh-detail.jpg" width="250" alt="帖子详情与回复">

</div>

> [!IMPORTANT]
> Roost 是社区独立维护的非官方客户端，与 X Corp. 没有任何隶属、合作或背书关系，“X” 相关商标归其所有者所有。Roost 通过你在本机登录的网页会话访问 X，平台接口或服务条款的变化都可能影响使用，请了解风险后自行决定。软件按“现状”提供，不附带任何担保。

## 为什么选 Roost

- **只有帖子，没有广告。** 推广内容直接过滤，时间线里只剩你关注的人和你想看的内容。
- **像 iOS 自带应用一样顺手。** 纯 SwiftUI 打造，导航、手势、深色模式都遵循系统习惯。
- **你的账号只留在你的设备上。** 登录会话存放在系统钥匙串，多个账号互相隔离；没有统计 SDK，也没有中转服务器。
- **完全开源。** 代码以 GPL-3.0 公开，有任何疑问都可以自己翻代码。

## 舒服地读

<img src=".github/screenshots/zh-poll.jpg" width="230" align="right" alt="投票结果（纸感主题）">

首页可以在“为你推荐”和“正在关注”之间切换，也能把常看的列表、社区固定在顶部，一点就到。

串帖、引用、投票、长文、编辑历史都原样呈现；外语帖子可以直接显示 X 自带的翻译。读到一半离开，回来还在原来的位置。

书签支持搜索，看过的帖子留有阅读历史，想找回某条帖子不用再翻半天。

<br clear="right">

## 调成你喜欢的样子

<img src=".github/screenshots/zh-appearance-menu.jpg" width="230" align="right" alt="主题选择">

- 浅色、深色、柔和深色、纸感四种主题，外加可选的强调色。
- 正文字号、行距、阅读密度、媒体尺寸都能单独调，改动在顶部预览里即时可见。
- 长帖可以自动折叠；数字显示、帖子操作栏的按钮和顺序、底栏标签都可以按习惯安排。

<br clear="right">

## 发帖、回复、发起投票

<img src=".github/screenshots/zh-composer.jpg" width="230" align="right" alt="发帖与投票">

- 发帖、回复、引用，也能一次写好整串帖子。
- 支持图片、GIF、视频，可以裁剪、添加替代文字、标记敏感内容；投票选项还能配图。
- 没写完的内容自动存为草稿。在 Safari 或其他应用里点“分享”，可以把文字和图片直接存成 Roost 草稿。

<br clear="right">

## 想看什么，由你决定

<img src=".github/screenshots/zh-filters.jpg" width="230" align="right" alt="过滤与静音">

- **本机过滤**：按关键词隐藏时间线和回复区里的帖子，规则只保存在这台设备上。
- **按标记过滤**：可分别隐藏 X 标记的 AI 生成帖子和付费合作帖子，也可保留已关注账号或已加入书签的 AI 帖子。
- **隐藏话题**：不想看的话题直接隐藏；单条时间线还能单独隐藏转帖、回复或引用。
- **订阅规则列表**：从公开的 GitHub 仓库导入别人维护好的过滤规则。
- 同时可以管理 X 账号上已静音的字词、已静音的账号和屏蔽列表。

<br clear="right">

## 和系统融为一体

- **多账号**：点左上角头像或从屏幕左缘右滑打开账号抽屉，点另一个账号的头像即可切换，各账号的数据、草稿和设置互不干扰。
- **在 Roost 中打开**：在 Safari 里浏览 X 链接时，一点就跳到 Roost。
- **快捷指令**：用 Shortcuts 发帖，或直接打开某个页面。
- **iPad**：支持多窗口和键盘快捷键。

## 目前还没有的功能

- **私信**：暂未接入，私信链接会在浏览器中打开 X。
- **Spaces 与直播**：暂不支持在应用内收听或观看，相关卡片和链接会在浏览器中打开 X。
- Roost 不在 App Store 上架，只通过 GitHub 发布。

## 安装

需要 iOS / iPadOS 26.0 或更高版本。

**从源码构建**

用 Xcode 27 打开 `Roost.xcodeproj`，选择 Roost scheme 和 iOS 模拟器即可运行。安装到自己的设备时，把 `Config/Local.xcconfig.example` 复制为 `Config/Local.xcconfig`，填入开发团队和自己的 Bundle ID 前缀。详见[参与贡献](CONTRIBUTING.md)。

**AltStore / SideStore 订阅源**

在 [AltStore](https://altstore.io) 或 [SideStore](https://sidestore.io) 的“源”（Sources）页面点“+”，添加下面的地址，即可安装 Roost，并在应用内收到新版本更新：

```
https://github.com/yescomputer/Roost/releases/latest/download/altstore-source.json
```

App 和两个扩展各占一个 App ID。

**手动侧载**

也可以在 [Releases](https://github.com/yescomputer/Roost/releases) 下载 `Roost-vX.Y.Z-unsigned.ipa` 和同名 `.sha256` 校验文件，核对后用 SideStore 或 AltStore 安装。

## 反馈与参与

- 遇到问题或有建议，欢迎提交 [Issue](https://github.com/yescomputer/Roost/issues)。
- 想修 Bug、改进翻译或修复失效的接口，请先看 [参与贡献](CONTRIBUTING.md) 和 [行为准则](CODE_OF_CONDUCT.md)。
- 安全问题请按 [安全策略](SECURITY.md) 私下报告。**不要**在公开 Issue 中贴出 Cookie、令牌或未脱敏的诊断导出。
- 版本变化见 [更新日志](CHANGELOG.md)，第三方致谢见 [NOTICE](NOTICE)。

## 许可证

Roost 以 [GNU General Public License v3.0](LICENSE) 开源。

<sub>截图使用虚构的账号和帖子。头像与配图采用 CC0 照片，作者和原图链接见 <a href="NOTICE">素材致谢</a>。</sub>
