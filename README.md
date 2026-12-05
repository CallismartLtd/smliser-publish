# smliser-publish

A GitHub Action that publishes an app to a [Smart License Server](https://github.com/CallismartLtd/smliser) through its REST API, with a service account key. It uploads:

- the main package (the ZIP clients download and update to),
- artifacts (any other files: signed update archives, their checksums and signatures),
- images (icon, cover, banner, screenshots).

It is a bash script around `curl` and `jq`. Both are on every GitHub-hosted runner. The script runs anywhere they are installed, including on your own machine.

## Usage

```yaml
- uses: CallismartLtd/smliser-publish@v1.0.0
  with:
    server: https://smliser.callismart.com.ng
    api-key: ${{ secrets.SMLISER_API_KEY }}
    app-type: software
    app-slug: acme
    version: 1.2.0
    package: dist/acme.zip
    artifacts: |
      dist/acme-1.2.0.zip
      dist/acme-1.2.0.sha256*
    assets-dir: art
```

### Inputs

| Input | Required | Description |
|---|---|---|
| `server` | yes | Base URL of the server, e.g. `https://smliser.callismart.com.ng`. |
| `api-key` | yes | The service account API key. Always pass it from a secret. |
| `app-type` | yes | `software`, `wpplugin`, `wptheme`, or a custom type such as `smliser-extension`. |
| `app-slug` | yes | The app slug. |
| `version` | with `package` | The version inside the package. |
| `package` | no | The main ZIP package. |
| `manifest` | no | An `app.json` to send with the package. |
| `app-name`, `app-author` | for a new app | Needed only when the publish creates the app. |
| `artifacts` | no | Files to upload as artifacts, one path or glob per line. Each is stored under its file name. A pattern that matches nothing fails the publish. |
| `assets-dir` | no | A folder of images named `icon*`, `cover*`, `banner*` or `screenshot-N*` (png, jpg, gif, webp, svg). Other files are skipped. |
| `force` | no | `true` to replace a package whose server version is newer. |
| `dry-run` | no | `true` to check the key, the app and the files without uploading anything. |
| `api-path` | no | Path of the REST API, default `/smliser/v1`. |

### Outputs

| Output | Description |
|---|---|
| `previous-version` | The version on the server before the publish; empty for a new app. |
| `version` | The version the server offers after the publish. |
| `created` | `true` when the publish created the app. |

## What it does, in order

1. Reads the app. A `401` stops here: the key is wrong. A missing app is created by this publish; it then needs `package`, `version`, `app-name` and `app-author`.
2. Refuses a `version` older than the server's, unless `force` is `true`. The server checks this too.
3. For an existing app: uploads the artifacts, then the images, then the package. The package goes **last** because its version is what update clients see. By the time they see the new version, the files it needs are already there. A new app gets its package first, since files attach to an app.
4. Asks the server what it now offers. The publish fails unless it is `version`. Each ZIP artifact is asked for as a release of its own; a ZIP without its `<name>.sha256` checksum beside it gets a warning.

Running the same publish twice is safe. An artifact identical to the stored one is left as it is ("unchanged"), so a re-run after a failure finishes the job.

## The service account

Create a service account on the server and give it a role with these permissions on the app:

| Permission | Needed to |
|---|---|
| `hosted_apps.create` | create the app on its first publish |
| `hosted_apps.update` | upload a new package |
| `hosted_apps.upload_assets` | add artifacts and new images |
| `hosted_apps.edit_assets` | replace an artifact with a different file, replace an image |

The built-in **Application Manager** role has all but `edit_assets`. With it, a publish adds new artifacts and images and re-sends identical ones. It cannot change an image that is already there: those are reported as "already on the server, kept". Give the account `edit_assets` if releases should update images too.

Save the key as a repository secret, e.g. `SMLISER_API_KEY`.

## Examples

### A Smart License Server extension, from its release

```yaml
on:
  release:
    types: [ published ]

jobs:
  publish:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      # ... build dist/<slug>.zip ...
      - uses: CallismartLtd/smliser-publish@v1.0.0
        with:
          server: https://smliser.callismart.com.ng
          api-key: ${{ secrets.SMLISER_API_KEY }}
          app-type: smliser-extension
          app-slug: smliser-official-marketplace
          version: ${{ github.event.release.tag_name }}   # strip a leading "v" first
          package: dist/smliser-official-marketplace.zip
          assets-dir: art
```

### Signed builds made elsewhere

When the signed archives are built and signed on a developer's machine and attached to the GitHub release, the workflow downloads them and publishes them as artifacts. The signing key never reaches CI.

```yaml
      - name: Download the signed files from the release
        env:
          GH_TOKEN: ${{ github.token }}
        run: gh release download "$TAG" --dir dist
      - uses: CallismartLtd/smliser-publish@v1.0.0
        with:
          server: https://smliser.callismart.com.ng
          api-key: ${{ secrets.SMLISER_API_KEY }}
          app-type: software
          app-slug: smart-license-server
          version: ${{ env.VERSION }}
          package: dist/smart-license-server.zip
          artifacts: |
            dist/smart-license-server-${{ env.VERSION }}*.zip
            dist/smart-license-server-${{ env.VERSION }}*.sha256*
```

## Running it by hand

```bash
export SMLISER_SERVER=https://smliser.callismart.com.ng
export SMLISER_API_KEY=...            # never commit this
export SMLISER_APP_TYPE=software SMLISER_APP_SLUG=acme
export SMLISER_VERSION=1.2.0 SMLISER_PACKAGE=dist/acme.zip
export SMLISER_ARTIFACTS=$'dist/acme-1.2.0.zip\ndist/acme-1.2.0.sha256*'
./publish.sh
```

Every input has a variable: `SMLISER_` and the input name in capitals, with `_` for `-` (`SMLISER_ASSETS_DIR`, `SMLISER_DRY_RUN`, ...).

## Security

- The key is written to a temporary header file readable only by the runner user, and passed to `curl` from there. It never shows on a command line or in the log.
- A server URL that is not `https://` gets a warning: the key would travel unencrypted.
- Text values go to the server with `curl --form-string`, so a leading `@` or `<` in them is never read as a file.

## Versions

Use the latest release tag, e.g. `@v1.0.0`; the [releases](https://github.com/CallismartLtd/smliser-publish/releases) list them. Pin a full commit SHA instead if your policy requires it.

## License

MIT.
