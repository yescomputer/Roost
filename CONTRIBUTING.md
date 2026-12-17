# Contributing to Roost / 参与贡献

Thank you for your interest in contributing to Roost! Roost is an independent, native Swift 6 / SwiftUI iOS client built primarily on Apple system frameworks with minimal, strictly audited static SwiftPM dependencies.

感谢你关注并参与 Roost 的建设！本项目基于 Swift 6 与 SwiftUI 原生构建，以 Apple 系统框架为主，仅按严格门禁引入极少量静态链接的开源 SwiftPM 依赖。

---

## 1. Local Setup / 本地环境准备

- macOS with **Xcode 27** (verified on Xcode 27.2 / Swift 6.4 / iOS 27.2 SDK)
- Python 3
- At least one available iOS 26+ Simulator in Xcode

```sh
./scripts/bootstrap.sh
python3 scripts/check-portable.py
./scripts/test-core.sh
./scripts/build.sh
```

### Optional: Local Signing & Git Hooks / 可选：本机签名与 Git 钩子

- To build and sign for your own device or custom Bundle ID without dirtying tracked files:
  ```sh
  cp Config/Local.xcconfig.example Config/Local.xcconfig
  ```
  Edit `Config/Local.xcconfig` with your `ROOST_DEVELOPMENT_TEAM` and `ROOST_BUNDLE_ID_PREFIX`.
- To pin a specific local Simulator, create `.ci-destination.local` (gitignored) or set `ROOST_SIMULATOR_DESTINATION`.
- To scan commit messages and staged changes for private strings on every commit, and run the portable checks before every `git push` (optional; preserves existing hooks):
  ```sh
  python3 scripts/install-hooks.py
  ```

---

## 2. Updating Rotated X API Endpoints / 修复轮换的 X 接口端点

X periodically rotates GraphQL `operationID` values and feature flags. External contributors can update and verify endpoint profiles **completely standalone**:

1. Edit the corresponding record in [Contracts/reviewed.json](Contracts/reviewed.json) (e.g., updating `operationID` and `url`, or observed feature flags).
2. Refresh digests and regenerate Swift contract tables + manifest:
   ```sh
   python3 scripts/gen-contracts.py --sync-digests
   ```
3. Verify offline contracts, formatting, and host tests:
   ```sh
   python3 scripts/check-portable.py
   ./scripts/test-core.sh
   ```

> [!CAUTION]
> **Never commit real credentials, cookies, CSRF tokens, private account IDs, or unredacted network captures.** `scripts/fixtures-redact.py check --tracked` (part of the portable checks) scans every tracked file under a `Fixtures` directory: JSON must be a synthetic or redacted envelope unless it is one of Roost's own formats listed in `INTERNAL_FIXTURES`, and media must carry no camera, device or location metadata. `scripts/check-private-strings.py` rejects credential shapes and private network addresses in the tree and, from the commit-msg and pre-push hooks, in every new commit and its message.

To prepare a capture, run `python3 scripts/fixtures-redact.py redact INPUT OUTPUT --contract ID`. Redact related pages together to preserve their identity and timing relationships. The redactor shifts capture timestamps to a synthetic clock starting in 2100 and preserves elapsed times and wire units. The checker validates the payload and top-level metadata. List omitted identity fields in `omittedFields`.

---

## 3. Coding Standards & Localization / 代码规范与本地化

- **Swift 6 strict concurrency**: Do not disable strict concurrency checks or add unjustified `@unchecked Sendable` / `nonisolated(unsafe)`.
- **Apple frameworks first / controlled dependencies**: Prefer Apple frameworks (`SwiftUI`, `Observation`, `SwiftData`, `URLSession`, `WebKit`, `Security`, `CryptoKit`, `AVKit`). Any external SwiftPM package must be exact-pinned, statically linked, isolated inside an approved module (`scripts/check-source-boundaries.py`), absent from both App Extensions, synced across all `Package.resolved` files, and attributed in [NOTICE](NOTICE).
- **Formatting**: Run `./scripts/lint.sh` before submitting.
- **Bilingual localization**: Every user-facing string must have both `en` and `zh-Hans` entries in the appropriate `.xcstrings` catalog (checked automatically by `python3 scripts/check-localization.py`).
- **Offline verification**: All PRs must pass:
  - `python3 scripts/check-portable.py`
  - `./scripts/lint.sh`
  - `./scripts/test-core.sh`
  - `./scripts/build.sh`
  - For Release-impacting changes: `./scripts/archive.sh --unsigned`

---

## 4. Submitting a Pull Request / 提交 PR

1. Fork the repository and create a focused feature/fix branch from `main`.
2. Fill out [.github/PULL_REQUEST_TEMPLATE.md](.github/PULL_REQUEST_TEMPLATE.md) clearly, including reproduction steps and which checks you ran.
3. Keep PRs scoped and ensure CI checks are green.
4. By submitting a contribution, you confirm you have the right to contribute the code and agree that it is licensed under the project's [GNU General Public License v3.0](LICENSE) (GPL-3.0).
