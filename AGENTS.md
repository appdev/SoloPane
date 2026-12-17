# Repository Guidelines for SoloPane

## Semantic Versioning & Release Policy (Required)

1. **Follow Semantic Versioning (`MAJOR.MINOR.PATCH`) with odd-only patch revisions**:
   - **New features (`MINOR`)**: Increment `MINOR` normally, starting at `PATCH = 0` (e.g., `v0.7.x` → `v0.8.0`).
   - **Bug fixes / maintenance (`PATCH`)**: Only use **odd** patch numbers (`1, 3, 5, 7, 9, ...`) — never publish a positive even patch version (`.2`, `.4`, `.6`, `.18`, `.20`, etc.) because patch revisions are iterative development builds rather than frozen even-numbered stable builds.
     - Examples: `v0.7.17` → `v0.7.19` → `v0.7.21`; after a feature release `v0.8.0` → `v0.8.1` → `v0.8.3` → `v0.8.5`.
   - **Breaking / milestone changes (`MAJOR`)**: Increment `MAJOR` normally starting at `X.0.0`, followed by odd patch revisions (`X.0.1` → `X.0.3` → ...).
   - Always sync versions via `./scripts/bump-version.sh <X.Y.Z>` (which enforces the `PATCH == 0 || PATCH % 2 == 1` rule and generates strictly monotonic build numbers `MAJOR*10000 + MINOR*100 + PATCH`).

2. **Beta / Experimental Pre-release Lifecycle (Keep Only Current Beta)**:
   - Increment the prerelease revision monotonically when publishing a new Beta build (`vX.Y.Z-exp.1` → `vX.Y.Z-exp.2` → `vX.Y.Z-exp.3`) rather than overwriting an existing tag.
   - Immediately after the new Beta Pre-release is published and verified, **remove older Beta Pre-releases** (`gh release delete <old-beta-tag> --yes --cleanup-tag`) so GitHub Releases retains **only the single latest Beta Pre-release** alongside all Stable releases (never delete or modify Stable `Latest` releases).

3. **macOS Dual-Architecture Packaging (Required — Apple Silicon + Intel)**:
   - Every macOS release (both Stable and Beta) **must build and publish both** Apple Silicon (`SoloPane-vX.Y.Z-macOS-arm64.dmg`) and Intel (`SoloPane-vX.Y.Z-macOS-x86_64.dmg`) packages, and sync both to Cloudflare R2.
   - `./scripts/build-macos.sh` builds both architectures by default (`MACOS_ARCH=all` → `build/OpenUU.app` and `build/OpenUU-x86_64.app`), and `./scripts/package-release.sh` packages both DMGs automatically.

## Bilingual Documentation & Release Notes (Required)

1. **README files must always be maintained in both English and Simplified Chinese**:
   - `README.md` is the English version (default GitHub landing page).
   - `README.zh-CN.md` is the Simplified Chinese version.
   - Both files must keep a prominent top switcher linking to each other (`English · 简体中文`) and stay in sync whenever features, installation steps, supported platforms, or build commands change.

2. **All future release notes and `CHANGELOG.md` entries must include both English and Simplified Chinese**:
   - **GitHub Release title**: Include both English and Simplified Chinese summaries (e.g., `SoloPane (串门) vX.Y.Z — <English summary> / <简体中文摘要>`).
   - **GitHub Release body & `CHANGELOG.md`**: Include a clear `### English` section and a clear `### 简体中文` section covering the same changes accurately.
   - Keep `CHANGELOG.md` and the published GitHub Release notes in sync.

## Website & Release Mirror Deployment (`deploy/cloudflare-worker`)

- **Do NOT delete `openuu.1kb.ren` DNS records or switch back to `custom_domain = true`**: `openuu.1kb.ren` routes traffic (website, `/health`, coordination service) to the Hong Kong origin server behind Cloudflare proxy. `deploy/cloudflare-worker/wrangler.toml` must keep path-only Workers Routes (`/v1/latest-release*`, `/v1/download/*`, `/v1/r2/*` on `zone_name = "1kb.ren"`) so the Hong Kong server remains untouched.
- **Sync every new GitHub Release to Cloudflare R2**: After publishing a release (`vX.Y.Z`), run `./scripts/sync-release-r2.sh vX.Y.Z` to upload all release artifacts (including Windows installers) to the `openuu-releases` R2 bucket so `/v1/latest-release` serves all three mirrors (`r2`, `cf_proxy`, `github`).
- When modifying static files in `deploy/cloudflare-worker/public/` (`styles.css`, `app.js`, `i18n.js`, or `i18n/*.json`), bump the `?v=...` cache-busting query string in both `deploy/cloudflare-worker/public/index.html` and `I18N_ASSET_VER` in `deploy/cloudflare-worker/public/i18n.js`, and sync `deploy/cloudflare-worker/public/` to the Hong Kong server so `https://openuu.1kb.ren/` serves the updated frontend.
- Always run `./node_modules/.bin/wrangler deploy --dry-run` before `./node_modules/.bin/wrangler deploy`.
