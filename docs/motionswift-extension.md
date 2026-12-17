# Rendering MotionSwift projects in RxCode

## Install and render

In Settings → Extensions → Marketplace, select MotionSwift. Review the publisher, plugin API version and permissions. Keep All Projects to render in any project or worktree, or choose One Project to limit access to a specific checkout. Confirm MP4 export access, then enable the extension in macOS if prompted. Installed shows the current state. Use Manage Extension → Change Project Access to change this choice.

Ask the agent to render the Sample composition from index.tsx to sample.mp4. The active turn must use an allowed checkout with IDE tools enabled and plan mode off. A client that caches its tool list can use Reconnect between turns. During export the thread shows percentage complete and Cancel. Open launches the completed MP4.

Uninstall stops active renders and keeps completed videos and source files. If removal is interrupted, reopen Installed and use Retry Uninstall. The saved removal choice prevents activation until removal succeeds and a user explicitly reinstalls the extension.

## Tool contract

The optional `contributes.tools` array uses the SDK's `ExtensionChatTool` format. Each entry declares a local name, description, handler, required permissions and a closed object schema with required string arguments. Names are qualified by the extension ID. The `service` handler uses `ExtensionService.configuration` with a tool closure over XPC. Existing extensions can omit tools.

The verified MotionSwift package uses the reserved `motionSwiftRender` handler. Its IDE name is `ide__x_app_rxlab_extensions_motionswift__render`. The three arguments are `entry`, `composition` and `output`. The broker requires both `project.read` and `project.export`. The latter requires a user decision. The host launches the signed package's renderer in a restricted process and controls the final rename.

- The entry must be a TS, TSX, JS or JSX file in the checkout. The portable compiler uses JavaScriptCore. Swift projects and remote media are unsupported.
- Use local assets under `public/` and a relative MP4 path in an existing directory. The file broker excludes links and sensitive names. The snapshot skips hidden directories and node_modules. Limits are 20 MiB per file, 512 MiB total, 50,000 entries and 32 directory levels.
- The service wrapper is universal. The renderer and media libraries require Apple Silicon. The signed manifest narrows compatibility to arm64. Both the server and the client filter the catalog.

## Verification and rollout

Build the extension using MotionSwift's `scripts/rxcode-package.sh` with an absolute output directory, a version, and `RXCODE_CLI` pointing to the pinned rxcode-extension executable. Run `scripts/rxcode-fixture.sh` against that output directory. For the ad-hoc test archive, run the installer regression from the RxCode checkout.

```sh
RXCODE_RENDER_FIXTURE="$archive_directory" swift test --package-path Packages --filter 'ExtensionCatalogTests|ExtensionRenderTests|ExtensionArchiveTests'
```

Follow [Production key custody and bundling](extensions.md#production-key-custody-and-bundling) to pin the active, backup and revocation public keys in RxCode and publish the offline-signed revocation baseline. Configure the matching Flowcy `RXCODE_EXTENSION_REVOCATION_PUBLIC_KEY`. Keep any legacy verification keys in `RXCODE_EXTENSION_PUBLIC_KEYS`. The pull request job packages and renders with an ephemeral key outside the production environment. Keep test keys out of production trust.

Apply Flowcy migration 0036 and configure `MOTIONSWIFT_PUBLISHER_USER_ID`. In Dashboard → Extension publishing, generate a certificate for MotionSwift. Store the downloaded JSON in the protected `production` environment as `FLOWCY_EXTENSION_CERTIFICATE`. Only the public key and ID belong in RxCode's trust pins. Keep the backup and revocation signers out of CI.

The create-release workflow builds from its published tag. Retain the signed ZIP, signature.json and metadata.json. Retry the upload job with the exact artifact or upload the ZIP and signature.json from the dashboard. Manual publishing keeps the release private until approval. Automatic publishing makes the verified release immediately public. Use manual publishing for the clean-Mac rollout. The separate acceptance workflow requires `FLOWCY_EXTENSION_TOKEN` with the admin extension publishing scope and an owner in `EXTENSION_PUBLISHER_USER_IDS`.

Before running Accept MotionSwift extension, verify installation with a production-configured signed Release candidate on an unlocked clean Apple Silicon Mac with no MotionSwift checkout, CLI, build cache or prior install. Record the archive digest and installation separately from the in-app render. Exercise Claude Code, Codex, supported ACP clients and the local agent, including existing sessions. Check the MP4's dimensions, duration, image frames and audio, cancel and uninstall during replacement, then interrupt removal and retry offline after restart. Reinstall and repeat discovery. Keep acceptance pending on a locked desktop. The manual acceptance workflow takes the retained build run ID, accepted SHA-256 and report URL. It promotes the same object and checks the public download.
