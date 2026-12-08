## Summary / 变更摘要

<!-- Describe what changed and why. Link any related GitHub issue (e.g. Fixes #123). -->

## Scope & Impact / 影响范围

- [ ] App / UI (`Roost/`, `Packages/RoostKit/Sources/RoostUI/`)
- [ ] Networking / Contracts (`Contracts/`, `RoostContracts`, `RoostProtocol`, `RoostLive`)
- [ ] Extensions (`RoostShareExtension/`, `RoostActionExtension/`)
- [ ] Build / CI / Scripts / Docs

## Verification / 本地验证

<!-- List the commands you ran and their results (mark N/A or explain if skipped). -->

- [ ] `python3 scripts/check-portable.py`
- [ ] `./scripts/lint.sh`
- [ ] `./scripts/test-core.sh`
- [ ] `./scripts/build.sh`
- [ ] `./scripts/archive.sh --unsigned` (if Release/signing/target settings changed)

## Security & Privacy Checklist / 安全与隐私自查

- [ ] No real credentials, session cookies (`auth_token`, `ct0`), tokens, certificates, or unredacted captures included.
- [ ] All new or updated user-facing strings have both `en` and `zh-Hans` entries.
- [ ] No personal `Config/Local.xcconfig` or `.ci-destination.local` committed.
