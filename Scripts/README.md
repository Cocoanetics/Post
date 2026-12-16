# Release steps

MissionControl's release recipe for Post runs these after it has tagged
`v<version>` and created the GitHub release (the Release… button, or
`mc release run Cocoanetics/Post`). Each runs in a checkout of the tag, with
`MC_RELEASE_VERSION`, `MC_RELEASE_TAG` and `MC_RELEASE_NOTES_FILE` set.

| Script | What it does |
| --- | --- |
| `release-binaries.sh` | Builds the universal (arm64 + x86_64) `post` binary, signs it with the Developer ID Application certificate, zips it as `post-<version>-macos.zip`, uploads that to the release and adds its sha256 to the release notes. Needs Swift 6.4, the certificate and a signed-in `gh`. |
| `release-homebrew.sh` | Writes `Formula/post.rb` in Cocoanetics/homebrew-tap from [`homebrew/post.rb.template`](homebrew/post.rb.template), pointed at that zip and its sha256. Needs a signed-in `gh`. |
| `release-clawhub.sh` | Publishes `Skills/post` to ClawHub as `post` at Post's version, with the release notes as changelog. Needs a signed-in `clawhub`. |

`release-binaries.sh` must run before `release-homebrew.sh`, which hashes the
zip on the release. All are safe to re-run. `release-binaries.sh` leaves a
release that already has the zip alone, since a rebuild changes its sha256;
`FORCE=1` rebuilds and replaces it, after which `release-homebrew.sh` must run
again.

To run one by hand, or to preview it without writing anything to GitHub:

```bash
DRY_RUN=1 Scripts/release-binaries.sh 1.12.0
```

```bash
DRY_RUN=1 POST_RELEASE_ZIP=/Volumes/SSD/SwiftPM/Post-release/dist/1.12.0/post-1.12.0-macos.zip Scripts/release-homebrew.sh 1.12.0
```

A dry run of `release-binaries.sh` still builds, signs, verifies and zips; it
only skips the upload. A dry run of `release-homebrew.sh` prints the whole
formula and its diff against the tap without committing.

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
| `NOTARIZE` | `0` | `1` notarizes the zip with `xcrun notarytool … --wait`. |
| `NOTARY_PROFILE` | `post-notary` | The `notarytool` keychain profile. |
| `FORCE` | `0` | `1` replaces a zip the release already has. |

### One-time setup on the release Mac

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

Apply it with `mc repo set Cocoanetics/Post --release-recipe @recipe.json`:

```json
{
  "version": { "kind": "tag" },
  "production": {
    "tag": "v{version}",
    "steps": [
      { "kind": "command", "run": ["Scripts/release-binaries.sh"], "title": "Build and sign binaries" },
      { "kind": "command", "run": ["Scripts/release-homebrew.sh"], "title": "Update Homebrew tap" },
      { "kind": "command", "run": ["Scripts/release-clawhub.sh"], "title": "Publish skill to ClawHub" }
    ]
  }
}
```
