<div align="center">

<img src=".github/screenshots/icon.png" width="120" alt="Roost icon">

# Roost

**A quiet, native, ad-free X client for iPhone and iPad.**

Open source · Free · No ads · No tracking

[中文](README.md) · [Install](#install) · [Privacy](PRIVACY.md) · [Contributing](CONTRIBUTING.md)

<img src=".github/screenshots/en-home.jpg" width="250" alt="Home timeline"> <img src=".github/screenshots/en-home-dark.jpg" width="250" alt="Dark mode with X translation"> <img src=".github/screenshots/en-detail.jpg" width="250" alt="Post detail with replies">

</div>

> [!IMPORTANT]
> Roost is an independent, community-maintained client. It is not affiliated with, endorsed by, or partnered with X Corp., and the “X” marks belong to their owners. Roost talks to X through the web session you sign in to on your own device, so changes to X’s interfaces or terms may affect it. Decide for yourself whether that risk is acceptable. The software is provided “as is”, without warranty of any kind.

## Why Roost

- **Posts, not ads.** Promoted content is filtered out, so your timeline holds only the people and posts you came for.
- **Feels like it shipped with iOS.** Built entirely in SwiftUI, with system navigation, gestures and dark mode behaving the way you expect.
- **Your account stays on your device.** Sessions live in the system Keychain and each account is kept separate. No analytics SDKs, no middleman servers.
- **Fully open source.** The code is public under GPL-3.0, so you can check anything yourself.

## Comfortable reading

<img src=".github/screenshots/en-poll.jpg" width="230" align="right" alt="Poll results in the Paper theme">

Switch Home between For You and Following, and pin the lists and communities you read most to the top for one-tap access.

Threads, quotes, polls, long-form articles and edit history all show up as they should, and posts in other languages can show X’s own translation in place. Leave halfway through and Roost brings you back to where you were.

Bookmarks are searchable and recently read posts are kept in your history, so finding that one post again takes seconds.

<br clear="right">

## Make it yours

<img src=".github/screenshots/en-appearance-menu.jpg" width="230" align="right" alt="Theme picker">

- Four themes (Light, Dark, Dim and Paper) plus an accent color of your choice.
- Tune text size, line spacing, reading density and media size, with a live preview at the top.
- Collapse long posts, choose how numbers are shown, and rearrange the post action bar and the bottom tab bar.

<br clear="right">

## Post, reply and run polls

<img src=".github/screenshots/en-composer.jpg" width="230" align="right" alt="Composer with a poll">

- Write posts, replies, quotes, or a whole thread in one go.
- Attach photos, GIFs and videos, crop them, add alt text and mark sensitive media. Poll choices can carry images too.
- Unfinished posts are saved as drafts. Share text and images from Safari or any other app straight into a Roost draft.

<br clear="right">

## You decide what you see

<img src=".github/screenshots/en-filters.jpg" width="230" align="right" alt="Filters and muting">

- **Local filters** hide posts in timelines and replies by keyword, and the rules never leave your device.
- **Post labels** let you hide AI-generated posts and paid partnerships independently. You can keep AI posts from accounts you follow or posts you bookmarked.
- **Hidden topics** keep unwanted topics out, and any single timeline can hide reposts, replies or quotes.
- **Rule lists** import filter rules that others maintain in public GitHub repositories.
- Manage your X muted words, muted accounts and blocked accounts in the same place.

<br clear="right">

## At home on iOS

- **Multiple accounts**: tap your picture in the top-left corner, or swipe in from the left edge, and tap another account to switch; each account keeps its own data, drafts and settings.
- **Open in Roost**: jump from an X link in Safari straight into the app.
- **Shortcuts**: post or open a specific screen from the Shortcuts app.
- **iPad**: multiple windows and keyboard shortcuts.

## Not there yet

- **Direct Messages** are not supported yet; message links open X in your browser.
- **Spaces and live broadcasts** can’t be played in the app yet; their cards and links open X in your browser.
- Roost is not on the App Store and is distributed only through GitHub.

## Install

Requires iOS / iPadOS 26.0 or later.

**Build from source**

Open `Roost.xcodeproj` in Xcode 27, select the Roost scheme and an iOS simulator, and run the app. To install it on your own device, copy `Config/Local.xcconfig.example` to `Config/Local.xcconfig` and enter your development team and bundle ID prefix. See [Contributing](CONTRIBUTING.md).

**AltStore / SideStore source**

In [AltStore](https://altstore.io) or [SideStore](https://sidestore.io), open Sources, tap +, and add this URL to install Roost and get new versions as in-app updates:

```
https://github.com/yescomputer/Roost/releases/latest/download/altstore-source.json
```

The app and its two extensions each use one App ID.

**Sideload manually**

You can also download `Roost-vX.Y.Z-unsigned.ipa` and its matching `.sha256` file from [Releases](https://github.com/yescomputer/Roost/releases), verify the checksum, then install it with SideStore or AltStore.

## Feedback and contributing

- Found a problem or have an idea? Open an [issue](https://github.com/yescomputer/Roost/issues).
- To fix bugs, improve translations or repair a broken endpoint, start with [Contributing](CONTRIBUTING.md) and the [Code of Conduct](CODE_OF_CONDUCT.md).
- Report security issues privately as described in the [Security Policy](SECURITY.md). **Never** post cookies, tokens or unredacted diagnostic exports in a public issue.
- See the [Changelog](CHANGELOG.md) for release notes and [NOTICE](NOTICE) for third-party credits.

## License

Roost is released under the [GNU General Public License v3.0](LICENSE).

<sub>The screenshots use fictional accounts and posts. For the authors and original files of the CC0 photos used in avatars and posts, see the <a href="NOTICE">photo credits</a>.</sub>
