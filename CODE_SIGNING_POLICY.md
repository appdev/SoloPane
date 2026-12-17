# Code Signing Policy

Free code signing provided by [SignPath.io](https://signpath.io/), certificate by [SignPath Foundation](https://signpath.org/).

## Team Roles

All maintainers enforce multi-factor authentication (2FA) on both GitHub and SignPath.io.

- **Authors / Committers**: [@onekb](https://github.com/onekb)
- **Reviewers**: [@onekb](https://github.com/onekb) (For security and supply-chain audit reasons, SoloPane does not accept external pull requests — see [Issue #5](https://github.com/onekb/OpenUU/issues/5). Every change is authored and audited directly by the maintainer.)
- **Approvers**: [@onekb](https://github.com/onekb)

## Build and Signing Scope

- Official Windows release binaries (`OpenUU.exe`, `openuu_core.dll`, `openuu_win_media.dll`, and the Inno Setup installer `OpenUU-Windows-x64-Setup.exe`) are built directly from this public source repository using GitHub Actions on GitHub-hosted runners (`.github/workflows/build-windows.yml`).
- Only binaries compiled from SoloPane's own source code are signed with the SignPath Foundation certificate; upstream runtime libraries are never re-signed under this subscription.
- Every production signing request requires manual approval by an Approver before publication.
- All signed binaries include consistent Windows file metadata (`ProductName = SoloPane` and matching `ProductVersion` / `FileVersion`).

## Privacy Policy

This program will not transfer any information to other networked systems unless specifically requested by the user or the person installing or operating it.

For full details on network connections (such as user-initiated remote sessions, optional public coordination/relay nodes, and update checks), please see our [Privacy Policy](./PRIVACY.md).
