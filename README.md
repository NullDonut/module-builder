# module-builder

A configurable, modular builder for patched Android APKs and flashable
**Magisk / KernelSU** modules. It is inspired by
[revanced-morphe-builder](https://github.com/peternmuller/revanced-morphe-builder)
and keeps the same `config.toml` keys while adding a plugin registry, reusable
presets, hooks and per-app output settings.

Author: **shivanshbansal** — [github.com/NullDonut](https://github.com/NullDonut)

## Features

- Builds **APKs**, **modules**, or both (`build-mode = "both"`).
- Keeps the revanced-morphe-builder config shape; replace `apkmirror-dlurl`
  with `pkg-name` for gplaydl.
- Automatic Google Play version discovery and split-APK downloads through
  [gplaydl](https://github.com/rehmatworks/gplaydl) and your own linked account;
  splits are merged for patching and kept as an `.apkm` bundle for modules.
  `direct`, `archive` and `uptodown` remain as fallbacks.
- Reusable presets and table inheritance (`inherits = "Base"`).
- Pluggable download sources in `sources/` and `plugins/sources/`.
- Hooks before builds, after patching and after module packaging.
- Per-app module IDs, names, descriptions, templates and output filenames.
- Optional local stock APK (`stock-apk`) for offline or pre-downloaded builds.
- Signature verification against `sig.txt`.
- GitHub Actions CI, scheduled rebuilds, release uploads and `update.json`.
- Termux bootstrap script.

## Quick start

```bash
git clone https://github.com/NullDonut/module-builder --depth 1
cd module-builder
cp config.example.toml config.toml
# edit config.toml, then:
./build.sh
```

On Termux:

```bash
bash <(curl -sSf https://raw.githubusercontent.com/NullDonut/module-builder/main/build-termux.sh)
```

Outputs are written to `build/`.

## Requirements

- `bash` 5.1+ (for optional parallel jobs)
- `jq`, `curl`, `zip`, `unzip`, a JDK (21+)
- [gplaydl](https://github.com/rehmatworks/gplaydl) (`python3 -m pip install gplaydl`)
  for automatic Google Play downloads
- The bundled `bin/` tools: `tq` (TOML), `htmlq`, `aapt2`, `apksigner.jar`

On Termux:

```bash
pkg install jq curl zip unzip openjdk-21 aapt2 python
python3 -m pip install gplaydl
```

### Google Play from CI

gplaydl uses the account you linked in its Authenticator app. Copy its
per-machine API key into the repository secret `GPLAYDL_API_KEY`; the bundled
workflow installs gplaydl and passes the secret to the build. No Aurora
dispenser or residential proxy is involved. If no key is configured, gplaydl
is skipped and the build falls through to `archive`/`direct`.
See [CONFIG.md](CONFIG.md#using-an-existing-gplaydl-account).

## Commands

```bash
./build.sh                         # build all enabled apps
./build.sh --check                 # validate config and show the plan
./build.sh --list                  # show effective settings per app
./build.sh --dry-run               # show jobs without downloading
./build.sh --app YouTube           # build one app table
./build.sh --jobs 2 --verbose      # parallel jobs and command logging
./build.sh --no-hooks              # disable hooks for this run
./build.sh clean                   # remove temp/, build/ and build.md
./build.sh config.toml --config-update > config.json
```

`--config-update` prints a JSON config only when a configured patches release
is not present in `build.md`. CI uses it to rebuild and release only when the
Morphe patches version changes. A new CLI release for the same patches version
does **not** trigger a release; rebuilds with unchanged versions must be started
manually with the **Build Modules** workflow.

## Tests

```bash
bash tests/test_builder.sh
```

The suite is offline: it loads JSON and TOML configs, checks inheritance and
presets, exercises the source registry and gplaydl adapter with a fake binary,
packages a module with a fake APK, verifies output names and hooks, and mocks
the GitHub API for `--config-update`.

## Configuration

See [CONFIG.md](CONFIG.md) for every key. The short version:

```toml
[YouTube]
app-name = "YouTube"
pkg-name = "com.google.android.youtube"
build-mode = "both"
arch = "all"
version = "auto"
patches-source = "MorpheApp/morphe-patches"
cli-source = "MorpheApp/morphe-cli"
```

Adding an app is just another table. `pkg-name` lets gplaydl find and download
the latest version; URL sources are optional fallbacks. Reuse settings with a
preset:

```toml
[Base]
preset = true
patches-source = "MorpheApp/morphe-patches"
cli-source = "MorpheApp/morphe-cli"
rv-brand = "Morphe-dev"

[YouTube]
inherits = "Base"
pkg-name = "com.google.android.youtube"
```

## Download source plugins

A source is a shell file that implements four functions:

```bash
SOURCE_NAME=mysource
SOURCE_PRIORITY=50
SOURCE_ALIAS_LIST="myalias"   # optional
SOURCE_IMPLICIT=1             # optional: no mysource-dlurl needed

source_mysource_resp() { ...; }        # fetch metadata
source_mysource_pkg_name() { ...; }    # print package name
source_mysource_versions() { ...; }    # print one version per line
source_mysource_download() { ...; }    # download to $3
```

Drop it in `plugins/sources/` and configure it with `mysource-dlurl`:

```toml
[SomeApp]
mysource-dlurl = "https://example.com/app"
```

An implicit source can implement `source_mysource_locator <table>` to derive
its locator from the app table instead. Sources are tried in priority order.
Set `download-sources` globally or per app to restrict/reorder them.

## Hooks

Hooks are trusted shell scripts. They receive `MB_*` environment variables and
run for each build variant.

```
hooks/pre-build.d/*.sh
hooks/post-patch.d/*.sh
hooks/post-module.d/*.sh
plugins/hooks/<phase>.d/*.sh
```

Per-app hooks:

```toml
[SomeApp]
pre-build-hook = "hooks/some-pre.sh"
post-patch-hook = "hooks/some-post-patch.sh"
post-module-hook = "hooks/some-post-module.sh"
```

Useful variables: `MB_TABLE`, `MB_APP_NAME`, `MB_PKG_NAME`, `MB_VERSION`,
`MB_ARCH`, `MB_BUILD_MODE`, `MB_STOCK_APK`, `MB_PATCHED_APK`, `MB_MODULE_DIR`,
`MB_MODULE_ZIP`, `MB_MODULE_ID`.

## Module template

The default template lives in `module/`. A per-app template can be selected with
`module-template = "path/to/template"`. The builder writes `config` and
`module.prop` into the template copy, then zips it.

## Notifications

The build workflow can post release links to Telegram. Configure:

- `TG_TOKEN` — repository **secret** containing the bot token.
- `TG_CHAT_ID` — repository **variable** with a numeric chat ID or
  `@channelusername`. The bot must be a member/admin of that chat.
- `TG_THREAD_ID` — optional repository **variable** with a forum topic/thread
  ID. Use it when the target group is a forum.

`TG_BOTNAME` is still read as a fallback for existing setups, but a bot name is
**not** a chat ID. There is currently **no Instagram (IG) integration**; only
Telegram is implemented.

Telegram messages are split on line boundaries and retried with exponential
backoff (five attempts) before the step fails.

Each release body (which is also the Telegram message) includes a
`Patches changelog:` line linking to the upstream patches release notes for the
resolved version, e.g.
`https://github.com/MorpheApp/morphe-patches/releases/tag/v1.49.0-dev.5`.

## Release workflow

CI publishes each build as `Release <versionCode>`. It also writes an immutable
per-release changelog to `changelogs/<versionCode>.md` on the `update` branch,
and every `update.json` points at that file instead of the moving `build.md`.
An older installed module therefore keeps the changelog that belongs to its
release.

Manual `Build Modules` runs accept a `draft` input to create a draft release
for testing.

## Credits

- [revanced-morphe-builder](https://github.com/peternmuller/revanced-morphe-builder)
  by Peter Noël Muller — the original design and much of the build logic.
- [j-hc](https://github.com/j-hc) for the original builder lineage.
- The [ReVanced](https://github.com/ReVanced), [anddea](https://github.com/anddea)
  and [Morphe](https://github.com/MorpheApp) teams.

## License

GPL-3.0-or-later. See [LICENSE](LICENSE).

```
Copyright (C) 2024-2026 Peter Noël Muller
Copyright (C) 2026 Shivansh Bansal
```
