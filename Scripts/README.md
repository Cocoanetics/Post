# Release steps

MissionControl's release recipe for Post runs these after it has tagged
`v<version>` and created the GitHub release (the Release… button, or
`mc release run Cocoanetics/Post`). Each runs in a checkout of the tag, with
`MC_RELEASE_VERSION`, `MC_RELEASE_TAG` and `MC_RELEASE_NOTES_FILE` set.

| Script | What it does |
| --- | --- |
| `release-binaries.sh` | Builds the universal (arm64 + x86_64) `post` binary, signs it with the Developer ID Application certificate, zips it as `post-<version>-macos.zip`, uploads that to the release and adds its sha256 to the release notes. Needs Swift 6.4, the certificate and a signed-in `gh`. The [Release binaries workflow](#signing-in-github-actions) runs it in GitHub Actions when the release is published; on the release Mac it is the fallback. |
| `release-homebrew.sh` | Waits for that zip on the release (up to 45 minutes), then writes `Formula/post.rb` in Cocoanetics/homebrew-tap from [`homebrew/post.rb.template`](homebrew/post.rb.template), pointed at the zip and its sha256. Needs a signed-in `gh`. |
| `release-clawhub.sh` | Publishes `Skills/post` to ClawHub as `post` at Post's version, with the release notes as changelog. Needs a signed-in `clawhub`. |

The zip must be on the release before `release-homebrew.sh` hashes it; that
script polls the release every 30 seconds until it appears (`POST_ZIP_WAIT`
sets the limit in seconds, default 2700) and then says how to fall back if it
never does. All are safe to re-run. `release-binaries.sh` leaves a release that
already has the zip alone, since a rebuild changes its sha256, and never
replaces a zip that another run uploaded while it was building; `FORCE=1`
rebuilds and replaces it, after which `release-homebrew.sh` must run again.

To run one by hand, or to preview it without writing anything to GitHub:

```bash
DRY_RUN=1 Scripts/release-binaries.sh 1.12.0
```

```bash
DRY_RUN=1 POST_RELEASE_ZIP=/Volumes/SSD/SwiftPM/Post-release/dist/1.12.0/post-1.12.0-macos.zip Scripts/release-homebrew.sh 1.12.0
```

A dry run of `release-binaries.sh` still builds, signs, verifies and zips; it
only skips the upload. A dry run of `release-homebrew.sh` prints the whole
formula and its diff against the tap without committing; it doesn't wait for
the zip unless `POST_ZIP_WAIT` is set.

## The formula

The tap's formula is generated: change
[`homebrew/post.rb.template`](homebrew/post.rb.template) in this repository
and it goes out with the next release. `@URL@`, `@VERSION@` and `@SHA256@` are
filled in by `release-homebrew.sh`. The formula installs the signed binary
(nothing is compiled, so Xcode isn't needed), links `postd` to it, and has a
`service` block, so `brew services start post` runs `post daemon run` at login.

## Signing

`release-binaries.sh` signs with
`--options runtime --timestamp --identifier com.cocoanetics.post` and checks
that the designated requirement names that identifier and the team, not a
cdhash. Keychain items trust the designated requirement, so they keep trusting
every later release signed by the same team.

Its settings, all optional:

| Variable | Default | Meaning |
| --- | --- | --- |
| `POST_BUILD_DIR` | `/Volumes/SSD/SwiftPM/Post-release` | SwiftPM scratch path; the zip goes to `dist/<version>/` inside it. Its parent folder must exist: the script fails rather than build on the internal disk. |
| `POST_SIGN_IDENTITY` | — | Signing identity (SHA-1 hash or name). Without it, the script uses the "Developer ID Application" identity of `POST_SIGN_TEAM` from `security find-identity -v -p codesigning`. |
| `POST_SIGN_TEAM` | `Z7L2YCUH45` | Team ID the identity must belong to. |
| `POST_SIGN_KEYCHAIN` | — | Keychain file to find the identity in and sign from (the workflow's temporary keychain). Without it, the keychain search list. |
| `NOTARIZE` | `0` | `1` notarizes the zip with `xcrun notarytool … --wait`. |
| `NOTARY_PROFILE` | `post-notary` | The `notarytool` keychain profile. |
| `NOTARY_KEY`, `NOTARY_KEY_ID`, `NOTARY_ISSUER` | — | An App Store Connect API key (path to the `.p8`, key ID, issuer ID) to notarize with instead of the keychain profile. |
| `FORCE` | `0` | `1` replaces a zip the release already has. |
| `POST_STAGE` | `all` | `build` stops after the zip (and notarization), writing `zip=` and `sha256=` to `$GITHUB_OUTPUT` when set; `upload` uploads `POST_ZIP` and adds its sha256 to the notes without building. |
| `POST_ZIP` | — | For `POST_STAGE=upload`: the zip to upload, named `post-<version>-macos.zip`. |

## Signing in GitHub Actions

[`.github/workflows/release-binaries.yml`](../.github/workflows/release-binaries.yml)
runs `release-binaries.sh` on GitHub's `xcode-27` runner when a release is
published, so the release Mac doesn't have to be awake for it. The job:

1. checks out the release tag and selects Xcode 27.1, like CI;
2. imports the Developer ID certificate from the environment's secrets into a
   temporary keychain with a random password, which only `codesign` may use;
3. runs `Scripts/release-binaries.sh <version>` with `POST_STAGE=build` and
   `POST_SIGN_KEYCHAIN` set to that keychain: the same build, signing checks
   and zip as on the Mac, notarized too when an App Store Connect API key is
   configured, but no upload yet;
4. attests the zip's build provenance with `actions/attest-build-provenance`;
5. runs the script again with `POST_STAGE=upload` to upload that zip and add
   its sha256 line to the release notes;
6. deletes the temporary keychain, whether or not the job succeeded.

Attesting before the upload means a failed attestation leaves nothing on the
release, and a rerun builds and attests again. If the release already has the
zip (from a local fallback run, say), the build step stops there and the job
neither attests nor uploads, so a zip built elsewhere is never attested as
built by the workflow.

It runs only in the `release` environment, whose secrets no other job sees.
The workflow's token can read the repository; only this job may also write
releases and attestations (`contents`, `id-token`, `attestations`). It never
writes to the Homebrew tap: `release-homebrew.sh` still does that from the
release Mac, after waiting for the zip.

To run it by hand for a release that already exists (it must be run from the
tag, which the environment requires):

```bash
gh workflow run release-binaries.yml -R Cocoanetics/Post --ref v1.12.0 -f version=1.12.0
```

Only tags whose tree contains the workflow can run it, so releases tagged
before it was added need the local script.

### Secrets and the `release` environment

In Cocoanetics/Post → Settings → Environments, create an environment named
`release`:

- **Required reviewers:** the maintainer. Every run waits for approval before
  it gets the certificate.
- **Deployment branches and tags:** "Selected branches and tags", with a single
  tag rule `v*` and no branch rules, so only release tags can use it.
- **Environment secrets** (not repository secrets):

| Secret | Required | Value |
| --- | --- | --- |
| `DEVELOPER_ID_P12_BASE64` | yes | The Developer ID Application certificate and its private key as a `.p12`, base64-encoded (see below). |
| `DEVELOPER_ID_P12_PASSWORD` | yes | The password the `.p12` was exported with. |
| `ASC_KEY_ID` | for notarization | Key ID of an App Store Connect API key (Users and Access → Integrations → Team Keys, role Developer). |
| `ASC_ISSUER_ID` | for notarization | The issuer ID shown above the team keys. |
| `ASC_KEY_P8_BASE64` | for notarization | The downloaded `AuthKey_<key id>.p8`, base64-encoded. |

Notarization runs only when all three `ASC_` secrets are set; otherwise the job
says it skipped it and signs without. Homebrew installs aren't quarantined, so
the signature is what counts for them and for the Keychain.

Leave "immutable releases" off in the repository settings: the zip is uploaded
after the release is published, which an immutable release would refuse.

### Exporting the certificate

On the Mac that has the certificate:

1. Open Keychain Access, select the **login** keychain and the **My
   Certificates** tab.
2. Find **Developer ID Application: Drobnik KG (Z7L2YCUH45)** and expand it:
   the private key must be underneath. Select the certificate (not only the
   key), then File → Export Items…, format **Personal Information Exchange
   (.p12)**, and save it as `developer-id.p12`.
3. Enter a strong export password when asked; that's
   `DEVELOPER_ID_P12_PASSWORD`. Then confirm with the login password.
4. Base64 it into the clipboard and paste it as `DEVELOPER_ID_P12_BASE64`:

   ```bash
   base64 -i developer-id.p12 | pbcopy
   ```

   Or set the secrets straight from the terminal (the password is prompted for):

   ```bash
   base64 -i developer-id.p12 | gh secret set DEVELOPER_ID_P12_BASE64 -R Cocoanetics/Post --env release
   gh secret set DEVELOPER_ID_P12_PASSWORD -R Cocoanetics/Post --env release
   base64 -i AuthKey_XXXXXXXXXX.p8 | gh secret set ASC_KEY_P8_BASE64 -R Cocoanetics/Post --env release
   ```

5. Delete `developer-id.p12` (and the `.p8`) afterwards; keep them in a
   password manager if you want a copy.

The runner already has Apple's Developer ID intermediate certificate, so the
`.p12` needs only the certificate and its key. When the certificate is renewed,
export the new one and replace both `DEVELOPER_ID_P12_` secrets.

### Checking a build

Anyone can check that a zip came from this repository's workflow and is
signed by the team:

```bash
gh release download v1.12.0 -R Cocoanetics/Post -p 'post-*-macos.zip'
gh attestation verify post-1.12.0-macos.zip -R Cocoanetics/Post
unzip post-1.12.0-macos.zip
codesign -dv --verbose=2 post        # Authority=Developer ID Application: Drobnik KG (Z7L2YCUH45), TeamIdentifier=Z7L2YCUH45, flags=…(runtime)
codesign -d -r- post                 # designated => identifier "com.cocoanetics.post" and … certificate leaf[subject.OU] = Z7L2YCUH45
codesign --verify --strict --verbose=2 post
shasum -a 256 post-1.12.0-macos.zip  # matches the line in the release notes
```

A zip built on the release Mac has no attestation, so `gh attestation verify`
fails for it while the `codesign` checks pass.

### The runner queue, and the local fallback

`xcode-27` is a GitHub-hosted runner. When GitHub is short of macOS capacity,
jobs wait in the queue or get cancelled, and the run also waits until the
maintainer approves the deployment. `release-homebrew.sh` waits 45 minutes for
the zip and then stops with instructions. To fall back:

1. Cancel the queued run, if there is one:
   `gh run list -R Cocoanetics/Post --workflow release-binaries.yml`, then
   `gh run cancel <id> -R Cocoanetics/Post`.
2. On the release Mac, in a checkout of the tag:
   `Scripts/release-binaries.sh 1.12.0`.
3. Run `Scripts/release-homebrew.sh 1.12.0` again.

The two can't both upload a zip. Each checks the release first and stops if the
zip is there. If both start before either has uploaded, the first upload wins:
the second is made without replacing (`gh release upload` without
`--clobber`), so GitHub refuses it, and that run reports that another run
uploaded the zip and exits without touching the release notes. The zip, the
sha256 in the notes and the attestation (if the workflow won) all describe the
same file. Only `FORCE=1` replaces a zip; after it, run `release-homebrew.sh`
again, and note that an attestation from the workflow no longer matches.

### One-time setup on the release Mac (fallback)

1. **Developer ID Application certificate.** The team's Account Holder creates
   it (developer.apple.com → Certificates → Developer ID Application, or Xcode →
   Settings → Accounts → Manage Certificates). It must be in the login keychain
   with its private key; `security find-identity -v -p codesigning` lists it as
   `Developer ID Application: Drobnik KG (Z7L2YCUH45)`. The first signing may
   ask whether `codesign` may use the key: choose **Always Allow**, so release
   runs aren't held up by the dialog.
2. **Notarization (optional).** Homebrew installs aren't quarantined, so the
   signature is what counts for them; notarization helps people who download
   the zip directly. To use `NOTARIZE=1`, store an app-specific password once:

   ```bash
   xcrun notarytool store-credentials post-notary --apple-id <apple-id> --team-id Z7L2YCUH45
   ```

Nothing secret goes in the repository.

## The recipe

Apply it with `mc repo set Cocoanetics/Post --release-recipe @recipe.json`.
With the Release binaries workflow building the zip, the recipe only waits for
it and updates the tap:

```json
{
  "version": { "kind": "tag" },
  "production": {
    "tag": "v{version}",
    "steps": [
      { "kind": "command", "run": ["Scripts/release-homebrew.sh"], "title": "Update Homebrew tap" },
      { "kind": "command", "run": ["Scripts/release-clawhub.sh"], "title": "Publish skill to ClawHub" }
    ]
  }
}
```

To build on the release Mac instead, put
`{ "kind": "command", "run": ["Scripts/release-binaries.sh"], "title": "Build and sign binaries" }`
first. Keeping both is safe (the first upload wins), but the local build then
usually wins, since the workflow waits for approval and a runner.
