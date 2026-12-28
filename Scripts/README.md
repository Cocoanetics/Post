# Release steps

MissionControl's release recipe for Post runs these after it has tagged
`v<version>` and created the GitHub release (the Release… button, or
`mc release run Cocoanetics/Post`). Each runs in a checkout of the tag, with
`MC_RELEASE_VERSION`, `MC_RELEASE_TAG` and `MC_RELEASE_NOTES_FILE` set.

| Script | What it does |
| --- | --- |
| `release-binaries.sh` | Builds the universal (arm64 + x86_64) `post` binary, signs it with the Developer ID Application certificate, zips it as `post-<version>-macos.zip` and uploads that to the release. A local run also adds its sha256 to the release notes. Needs Swift 6.4, the certificate and a signed-in `gh`. The [Release binaries workflow](#signing-in-github-actions) runs it with `POST_SKIP_NOTES=1` when the release is published; on the release Mac it is the fallback. macOS only. |
| `release-linux.sh` | Builds one fully static Linux `post` (`x86_64` or `aarch64`, musl via the Static Linux SDK), packs the stripped `post` and a `postd` symlink into `post-<version>-linux-<arch>.tar.gz` and its [debug info](#debug-info) into `post-<version>-linux-<arch>.debug.tar.gz`, and uploads both. A local run also adds their sha256 to the release notes. Needs a swift.org Swift 6.4 toolchain (not Xcode's) and a signed-in `gh`. The workflow runs it with `POST_SKIP_NOTES=1`; there is no release-Mac fallback. |
| `release-notes.sh` | Downloads the macOS zip, both Linux tarballs and their debug tarballs, as far as they are on the release, and writes every SHA-256 line into the release notes in one edit. The workflow runs this after the archive jobs, so they never edit the notes at the same time. |
| `release-homebrew.sh` | Waits for the macOS zip and both Linux tarballs on the release (up to 45 minutes), then writes `Formula/post.rb` in Cocoanetics/homebrew-tap from [`homebrew/post.rb.template`](homebrew/post.rb.template), with `on_macos` and `on_linux` blocks pointed at those archives and their sha256. Needs a signed-in `gh`. |
| `release-clawhub.sh` | Publishes `Skills/post` to ClawHub as `post` at Post's version, with the release notes as changelog. Needs a signed-in `clawhub`. |

All three archives must be on the release before `release-homebrew.sh` hashes
them; that script polls the release every 30 seconds until they appear
(`POST_ZIP_WAIT` sets the limit in seconds, default 2700) and then says how to
fall back if they never do. All are safe to re-run. `release-binaries.sh` and
`release-linux.sh` leave a release that already has their archive alone, since
a rebuild changes its sha256, and never replace an archive that another run
uploaded while they were building; `FORCE=1` rebuilds and replaces it, after
which `release-homebrew.sh` must run again. A debug tarball is the exception:
as long as its tarball isn't on the release, a run [replaces it](#debug-info).

To run one by hand, or to preview it without writing anything to GitHub:

```bash
DRY_RUN=1 Scripts/release-binaries.sh 1.12.0
```

```bash
DRY_RUN=1 \
  POST_RELEASE_ZIP=/Volumes/SSD/SwiftPM/Post-release/dist/1.12.0/post-1.12.0-macos.zip \
  POST_RELEASE_LINUX_X86_64=/tmp/post-1.12.0-linux-x86_64.tar.gz \
  POST_RELEASE_LINUX_AARCH64=/tmp/post-1.12.0-linux-aarch64.tar.gz \
  Scripts/release-homebrew.sh 1.12.0
```

A dry run of `release-binaries.sh` still builds, signs, verifies and zips; it
only skips the upload. A dry run of `release-linux.sh` still builds and packs;
it only skips the upload. A dry run of `release-homebrew.sh` prints the whole
formula and its diff against the tap without committing; it doesn't wait for
the archives unless `POST_ZIP_WAIT` is set. Any `POST_RELEASE_*` path left
unset uses the copy on the release, or a placeholder sha256 if that dry run
gives up waiting.

## Prose release notes and pending migrations

Prepare prose in the GitHub release notes through MissionControl before running
its existing release recipe. For the next release, include the breaking-change
and migration text in [the pending attachment handoff](../Documentation/Release-notes-next.md).
Check the release preview and the recipe's `MC_RELEASE_NOTES_FILE` for that text;
`release-clawhub.sh` uses that file as its changelog. Retain the handoff until the
release containing the change is published.

`release-notes.sh` only adds archive checksums to the existing GitHub body. It
does not generate or ingest prose from this repository, so running it cannot
substitute for including the migration note when preparing the release.

## The formula

The tap's formula is generated: change
[`homebrew/post.rb.template`](homebrew/post.rb.template) in this repository
and it goes out with the next release. `release-homebrew.sh` fills in
`@VERSION@`, `@MACOS_URL@`, `@MACOS_SHA256@`, `@LINUX_ARM_URL@`,
`@LINUX_ARM_SHA256@`, `@LINUX_INTEL_URL@` and `@LINUX_INTEL_SHA256@`.

The formula's `url` is the signed universal zip, and `on_macos` requires
macOS 15. `on_linux` replaces that url with the matching static tarball
(`on_arm` is aarch64, `on_intel` is x86_64). The zip's url is not written
inside `on_macos`: current Homebrew formula style rejects `url` and `sha256`
there. Nothing is compiled, so Xcode isn't needed. The formula links `postd`
to `post` (the Linux tarball also contains that symlink, for people who unpack
it by hand) and has a `service` block, so `brew services start post` runs
`post daemon run` at login. On Linux, `brew install cocoanetics/tap/post` is
the same command.

## Linux binaries

`release-linux.sh` builds one architecture per run:

```bash
POST_LINUX_ARCH=x86_64 Scripts/release-linux.sh 1.12.0
POST_LINUX_ARCH=aarch64 Scripts/release-linux.sh 1.12.0
```

The Swift SDK ids are `x86_64-swift-linux-musl` and `aarch64-swift-linux-musl`.
The binary is a static musl ELF: it does not need a Swift runtime or a
particular glibc, so it runs on Ubuntu 24.04 and Debian 12 as well as older
distributions. Each tarball contains `post`, stripped, and a `postd` symlink
to it.

This needs a swift.org Swift 6.4 toolchain. The toolchain that comes with
Xcode cannot use the Static Linux SDK; the script stops if it sees one. When
the SDK is not installed yet, set `POST_STATIC_SDK_URL` and
`POST_STATIC_SDK_CHECKSUM` to the bundle swift.org publishes for that
toolchain (the workflow pins the Swift 6.4.2 bundle). A bundle for an
older compiler already in the SDK directory does not count, and the
build is pointed at only the bundle that matches `swiftCompilerTag`, so
pkg-config and `swift build --swift-sdk` use the same sysroot.
`POST_STAGE=build` stops before the upload, the same way the macOS script
does, so a caller can attest the tarballs in between.
`POST_STAGE=upload` then takes them as `POST_TARBALL` and `POST_DEBUG_TARBALL`.

`swift-dotenv` 2.1.0, used only by SwiftMail's demo CLIs, imports Glibc
unconditionally and does not compile for musl. The release build is
`swift build --product post`, which does not build those demos. If a
dependency of `post` itself later fails the musl build, build in the
`swift:6.4.2-jammy` image (and on an arm64 runner for aarch64) instead and
record the requirement: Ubuntu 22.04's glibc 2.35, plus that image's
shared libraries (`libicuuc.so.70`, `libcurl.so.4`, `libxml2.so.2`). A binary
built that way does not run unchanged on Debian 12 or Ubuntu 24.04.

The same shape — a resolve job, a signing job in an environment, Linux jobs
with no access to those secrets, `actions/attest-build-provenance` before
upload, one later job that writes every sha256 line in a single notes edit,
and a formula with `on_macos` / `on_linux` / `on_arm` / `on_intel` — is what SwiftText,
SwiftElevenLabs and SwiftTimeline can copy when they ship Linux builds
through the tap. The asset names are `<tool>-<version>-linux-x86_64.tar.gz`
and `<tool>-<version>-linux-aarch64.tar.gz`, with `.debug.tar.gz` in place of
`.tar.gz` for the debug info.

### Debug info

About 70% of what the linker writes is debug info and the symbol table: on
v1.12.1, `post` shrinks from 289 MB to 89 MB (x86_64) and 84 MB (aarch64)
without them, and the download from 97 MB to 36 MB and from 95 MB to 34 MB.
The script therefore uses the toolchain's `llvm-objcopy` to move both into
`post.debug`, which goes on the release as
`post-<version>-linux-<arch>.debug.tar.gz` (about 63 MB). Releases up to 1.12.1
have no debug tarball; their `post` still contains everything.

To read a crash, unpack the debug tarball of the same version and architecture
next to `post`. `post` names the file and its checksum in `.gnu_debuglink`, so
a debugger loads it by itself and ignores one from another build:

```bash
tar -xzf post-<version>-linux-x86_64.tar.gz
tar -xzf post-<version>-linux-x86_64.debug.tar.gz
lldb post --core core                          # a core dump
llvm-symbolizer --obj=post.debug 0x1a54068     # one address from a backtrace
```

The debug tarball is uploaded before the tarball. A release that has the
tarball counts as done and is not built again, and a rebuild would be a
different binary, so debug info that went missing could not be made up for. A
run that stops between the two uploads leaves only the debug tarball; the next
run builds again and replaces it.

So don't run `release-linux.sh` for an architecture while the workflow's job for
it is still uploading. Each run would replace the other's debug tarball, and the
release could end up with one tarball and the debug info of the other build. The
run whose tarball comes second fails and says so; `FORCE=1` then replaces both.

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
| `POST_STAGE` | `all` | `build` stops after the zip (and notarization), writing `zip=` and `sha256=` to `$GITHUB_OUTPUT` when set; `upload` uploads `POST_ZIP` without building. A local upload also adds its sha256 to the notes. |
| `POST_SKIP_NOTES` | `0` | `1` uploads without editing the release notes. The workflow sets this; `release-notes.sh` writes every checksum afterwards. |
| `POST_ZIP` | — | For `POST_STAGE=upload`: the zip to upload, named `post-<version>-macos.zip`. |

## Signing in GitHub Actions

[`.github/workflows/release-binaries.yml`](../.github/workflows/release-binaries.yml)
runs when a release is published. A small `resolve` job checks that the run is
the tag `v<version>`. The macOS job and the two Linux jobs then run in
parallel, so Linux does not wait on the signing approval.

The macOS job runs `release-binaries.sh` on GitHub's `xcode-27` runner, so the
release Mac doesn't have to be awake for it. That job:

1. checks out the release tag and selects Xcode 27.1, like CI;
2. imports the Developer ID certificate from the environment's secrets into a
   temporary keychain with a random password, which only `codesign` may use;
3. runs `Scripts/release-binaries.sh <version>` with `POST_STAGE=build` and
   `POST_SIGN_KEYCHAIN` set to that keychain: the same build, signing checks
   and zip as on the Mac, notarized too when an App Store Connect API key is
   configured, but no upload yet;
4. attests the zip's build provenance with `actions/attest-build-provenance`;
5. runs the script again with `POST_STAGE=upload` and `POST_SKIP_NOTES=1` to
   upload that zip without editing the release notes;
6. deletes the temporary keychain, whether or not the job succeeded.

Attesting before the upload means a failed attestation leaves nothing on the
release, and a rerun builds and attests again. If the release already has the
zip (from a local fallback run, say), the build step stops there and the job
neither attests nor uploads, so a zip built elsewhere is never attested as
built by the workflow.

The macOS job runs only in the `release` environment, whose secrets no other
job sees. The Linux jobs do not set `environment`, so they cannot read those
secrets and do not wait for approval. Their token may write releases and
attestations (`contents`, `id-token`, `attestations`) and nothing else.

Each Linux job builds inside `swift:6.4.2-jammy` (the image CI already uses)
with the Static Linux SDK, on `ubuntu-24.04` for x86_64 and `ubuntu-24.04-arm`
for aarch64. That image does not include `file`, so the job installs it
before the build and checks that it reports a static, stripped ELF. The runner
checks the binary again, runs `post --version` in plain `ubuntu:24.04` and
`debian:12` containers, attests the tarball and the debug tarball, then uploads
both and does not edit the release notes. An archive already on the release is
not rebuilt and not attested, same as the zip.

After those jobs finish, `release-notes.sh` downloads each archive that was
uploaded and writes every SHA-256 line in one edit. A checksum another job
already verified can still be removed by a later write of a stale body, so
the archive jobs do not edit the notes themselves. When the macOS job
succeeded, the zip has to be on the release; when both Linux jobs succeeded,
both tarballs and both debug tarballs do. An archive whose job failed is left
out.

None of the jobs write to the Homebrew tap: `release-homebrew.sh` still does
that from the release Mac, after waiting for the zip and both tarballs.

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
gh release download v1.12.0 -R Cocoanetics/Post -p 'post-*-macos.zip' -p 'post-*-linux-*.tar.gz'
gh attestation verify post-1.12.0-macos.zip -R Cocoanetics/Post
gh attestation verify post-1.12.0-linux-x86_64.tar.gz -R Cocoanetics/Post
gh attestation verify post-1.12.0-linux-aarch64.tar.gz -R Cocoanetics/Post
unzip post-1.12.0-macos.zip
codesign -dv --verbose=2 post        # Authority=Developer ID Application: Drobnik KG (Z7L2YCUH45), TeamIdentifier=Z7L2YCUH45, flags=…(runtime)
codesign -d -r- post                 # designated => identifier "com.cocoanetics.post" and … certificate leaf[subject.OU] = Z7L2YCUH45
codesign --verify --strict --verbose=2 post
shasum -a 256 post-1.12.0-macos.zip  # matches the line in the release notes
tar -tzf post-1.12.0-linux-x86_64.tar.gz   # post, and postd -> post
```

A zip built on the release Mac has no attestation, so `gh attestation verify`
fails for it while the `codesign` checks pass. A Linux tarball built by the
workflow does attest; `file post` should say it is a statically linked ELF.
`gh attestation verify` checks the `.debug.tar.gz` of a release after 1.12.1
the same way.

### The runner queue, and the local fallback

`xcode-27` is a GitHub-hosted runner. When GitHub is short of macOS capacity,
the macOS job waits in the queue or gets cancelled, and that job also waits
until the maintainer approves the deployment. The Linux jobs do not wait for
approval. `release-homebrew.sh` waits 45 minutes for all three archives and
then stops with instructions. To fall back for the zip:

1. Cancel the queued run, if there is one:
   `gh run list -R Cocoanetics/Post --workflow release-binaries.yml`, then
   `gh run cancel <id> -R Cocoanetics/Post`.
2. On the release Mac, in a checkout of the tag:
   `Scripts/release-binaries.sh 1.12.0`.
3. Run `Scripts/release-homebrew.sh 1.12.0` again.

The workflow and the release Mac can't both upload a zip. Each checks the
release first and stops if the zip is there. The Linux tarballs are separate
assets; a local `release-binaries.sh` does not build them. If both macOS
builders start before either has uploaded, the first upload wins:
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
The Release binaries workflow builds the macOS zip and both Linux tarballs.
The recipe waits for all three (inside `release-homebrew.sh`) and updates the tap:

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

To build the zip on the release Mac instead, put
`{ "kind": "command", "run": ["Scripts/release-binaries.sh"], "title": "Build and sign binaries" }`
first. Keeping both is safe for the zip (the first upload wins), but the local
build then usually wins, since the macOS job waits for approval and a runner.
The local script does not build the Linux tarballs; those still come from the
workflow, or from `release-linux.sh` on a swift.org toolchain.
