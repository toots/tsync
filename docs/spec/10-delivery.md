# 10 — Delivery

Scope: where the checks of [09](09-tests.md) run, what a commit must pass before anything built from
it is published, which artifacts are released and how, and how a build obtains its dependencies.
09 owns what a check is and its tier; this file owns when each tier runs and what it gates.

---

## 1. Principles

- **Nothing is published from a commit that has not passed the gate (§3) on that commit.** A release
  runs after the gate, never alongside it, and builds the commit the gate passed, not the branch head.
- **Packaging is checked before merge.** Every release build and its install test run on every pull
  request and push to the development branch, publishing nothing; a change that breaks a package is red on its own pull request.
- **A job proves what it did** (09 §10.1). A build asserts the components it was meant to contain
  (§4.3); a suite that ran nothing fails; a check missing a credential it requires fails and names it.
- **Each rule has one home.** Installing dependencies (§4.1), publishing to the nightly release
  (§5.1) and provisioning secrets (§6) are each one script or one shared action.
- **A failing job explains itself.** Every job has a timeout far below the platform's cap, and a job
  that fails on state it built keeps that state as an artifact.

## 2. Workflows and triggers

| Workflow | Runs on | Gates | Publishes |
|---|---|---|---|
| `test`, the gate (§3) | every push, every pull request, the merge queue | merging, every release | nothing |
| `conformance` (§3.3) | manual dispatch | nothing automatically | nothing |
| `release-deb`, `release-rpm`, `release-macos`, `release-windows`, `release-android`, `release-ios`, `release-browser` | every pull request and push to the development branch, without publishing; `test` passing on `main`; manual dispatch | — | the nightly release, only for a commit of `main` that passed `test` |
| `ci-pass` | `test`, `test-windows` or a release workflow ending on a pull request | merging, by the one required check, `CI pass` | nothing |
| `test-android-device` (§3.4) | manual dispatch; a pull request labelled `android-device` | nothing automatically | nothing |
| `release-repo` | a package release publishing; manual dispatch on `main` | — | the apt and dnf repositories |

- A newer `test` run for the same ref cancels the older one. A release workflow is serialised per ref
  and never cancelled: a cancelled publish or deploy leaves the release or the site half-written.
- `CI pass` succeeds once the latest run of `test`, `test-windows` and every release workflow passed on
  the pull request's head commit, and fails as soon as one did not. It is the only check the branch rules
  require, so a job added to one of them is required with no change to the rules. A workflow that has not
  run is waited for. It runs from `main`'s copy with a token that can write, so it MUST NOT run anything of
  the pull request.
- A release is triggered only by a gate run for a push to this repository. A pull request's gate
  run triggers none, whatever its head branch is named: a fork's branch called `main` is not `main`.
- A release triggered by the gate builds that run's `head_sha`. Nothing triggered from a branch
  other than `main`, including a manual dispatch, publishes or deploys.

## 3. The gate

### 3.1 Contents

`test` is hermetic: it needs no secret and runs on forks. It MUST:

1. **Linux**: build everything with the FUSE frontend, both TLS implementations and the share preview thumbnailer, assert them from
   `tsync build-info` (§4.3), check that the sources are formatted, and run every hermetic check of tiers Pure through Multi-process and the
   Platform tier for FUSE (09 §2), including a real mount driven by file-system calls. This includes
   the menu model, mount discovery, the discovery library under a C host, and the tray as a process
   on a private session bus. The Dolphin plugin's checks need its toolkit and run in the Linux
   release builds, which run on every pull request (§2).
2. **macOS**: build everything, run the same hermetic tiers, then build the Swift targets unsigned
   and run their tests, including the extension-side client against an owner started from this
   build (09 §5.9).
3. **Bucket functions**: run the share handler and chunk verifier tests against an S3 double and a
   GCS emulator.
4. **Cross-implementation vectors** (09 §4.4): check that every second implementation of a format
   (the bucket functions' chunk key and delete-request key) produces the golden values the OCaml
   suite generates. A disagreement makes a verifier file every chunk as corrupt, or ignore every
   delete request.
5. **Android**: build the desktop binary with the `android` frontend, assert it from
   `tsync build-info`, and run the frontend's hermetic checks (09 §5.9: the command group spawned once
   per call, the lazy tree, the bridge called from foreign threads). Then run the app's JVM suites
   ([android-app §12](frontends/android-app.md#12-build)), the wire suite against that binary. No
   device and no cross toolchain: the gate stays fast and runs on forks.
6. **Windows**: on a Windows runner, build the binary with the `cloud_files` frontend, both
   programs (`tsync.exe`, `tsyncd.exe`) and the tray, assert them from `tsync build-info`, and run
   the hermetic tiers and the Windows Platform tier (09 §5.9) unsigned. The sync root is registered
   with a test identity package signed by a throwaway certificate the job trusts.
7. **User install**: in a separate job, install `tsync` as a user would (`opam install tsync`) and
   assert the default resolution of the TLS alternative.

### 3.2 What it does not run

The Live store and Whole system tiers (09 §2) are not in the gate: they need credentials, cost
money, or report findings rather than regressions.

### 3.3 Live stores

`conformance` runs the store contract against the real GCS and S3 services, by manual dispatch:
per push it dominated the CI object-store spend. It is one job, since a run works under a prefix
named after the run id and a second job would sweep the first one's objects. It fails naming every
missing required secret and the script that provisions them (§6). The bucket-side verifier function
is optional: without it the suite reports that half "not run". It SHOULD be dispatched before a
driver change is merged.

### 3.4 Android devices

`test-android-device` runs the app's instrumented suite on an emulator: what exists only on a
device (the media store, the documents provider seen through the platform's resolver). It is opt-in,
since an emulator boot costs minutes. The emulator's ABI is not the one the core is cross-built for,
so this suite's package carries no core library, and the job fails if one is staged: its absence is
deliberate, never an accident of the checkout. The job fails when the reports count zero tests.

## 4. Builds

### 4.1 Dependencies

- One script, `scripts/opam_deps.sh <packages>`, installs tsync's OCaml dependencies: it pins the
  checkout, updates and upgrades the switch, and installs the named packages' dependencies, those
  the tests need included. Every
  job that builds tsync calls it with its package list, the container release build included; the
  only exception is the gate's user-install job (§3.1 item 7), whose point is to not use it.
- The Android and iOS cross switches are installed by the same script, from the cross-compilation
  repository the workflow registers first; the package list lives in the repository (the
  dependencies of the `tsync-android` and `tsync-ios` packages), not in the workflow. The iOS
  switch's target, the device SDK, is set by the job's environment, which `conf-ios` records
  whenever the script installs it.
- System libraries are installed by the job, since their package names differ per platform.
- A job MAY restore its switch from a cache: the script's update and upgrade make a restored switch
  hold what a fresh one would. The switch is saved right after the install, so a failed job neither
  loses the cache nor saves a half-built switch. On macOS the cache key also names the Homebrew
  versions of the formulae the switch links against: a newer formula moves its Cellar directory and
  breaks a restored link.

### 4.2 Release builds

- A desktop release ships its host's platform TLS implementation, the default, and OpenSSL where that is another one ([security-model §9.2](algorithms/security-model.md#92-implementation-per-host)); an iOS build ships only the platform one. It uses the release profile.
- A Linux release includes pushes ([http-proxy §A4.7](frontends/http-proxy.md#a47-pushes)), the
  `tsync-push` package over the system's libcurl, and fails when that libcurl lacks HTTP/2. The
  FUSE frontend, the tray, the discovery library and the Dolphin
  plugin, and fails when the plugin's toolkit is absent; before it packages the plugin it runs the
  plugin's own checks ([dolphin.md §7](frontends/dolphin.md#7-conformance)) on the artifact it
  ships. A macOS release includes the File Provider app.
- Every desktop release includes the share preview thumbnailer
  ([http-proxy §A9.8](frontends/http-proxy.md#a98-preview-image)), the media helper: beside the daemon with its FFmpeg
  bundled in the macOS app, and its own `tsync-media` package, which `tsync` recommends, in the Linux ones, its FFmpeg
  required from Fedora's own libraries, and linked statically into the helper from savonet/ffmpeg-static-build in the
  Debian and Ubuntu packages. `tsync`
  itself links no FFmpeg library, which the package checks assert.
- An Android release cross-builds the core for the app's one ABI at the app's minimum platform
  level, from the commit being released, and packages it
  ([android-app §12](frontends/android-app.md#12-build)). The package build fails without it.

### 4.3 Optional components

A build skips an optional library whose dependency is missing, without an error. The optional
components are the OpenSSL and native TLS implementations, FUSE, the tray, share previews, and pushes
(`tsync-push`, over the `curl` bindings and a libcurl with HTTP/2; `build-info` says `push: libcurl`,
else `push: none`). Every build meant
to contain a component asserts it from `tsync build-info` before it is tested or packaged.

## 5. Releases

| Artifact | Built on | Install test |
|---|---|---|
| `.deb` (`tsync`, `tsync-tray`, `tsync-dolphin`) | Debian stable and Ubuntu latest, amd64 and arm64, in containers | install the three packages on the image they were built for, run the binary and the tray, and make the package checks of [linux-desktop.md §6.3](frontends/linux-desktop.md#63-packages) |
| `.rpm` | the latest Fedora release, amd64 and arm64, in containers | as for `.deb` |
| `tsync.pkg` | macOS, Apple silicon | check the package signature, that Gatekeeper accepts the notarized package, and that its payload carries the native-messaging manifests of [passwords/browser §2](extensions/passwords/browser.md#2-installing), naming the app's `tsync` |
| `tsync-setup.exe` | Windows, x86-64 | check the installer's and the identity package's signatures (§5.5), install it as a standard user, check the scheduled task, the autostart value and `tsync build-info`, register a sync root and read a file through it, then uninstall and check that no registration remains |
| `tsync-arm64-v8a.apk` | Linux, cross-compiled | check that the package holds the core library for its ABI, aligned for 16 KB pages, and that its signer is the tsync key (§5.4) |
| `tsync.ipa` | macOS, Apple silicon | check that the app and its extension hold the device core, carry the build's identifiers and the production push environment, that it is no development build and carries no test server ([ios-app §5](frontends/ios-app.md#5-settings)), that the app declares every orientation on iPad, which App Store Connect requires of an app that runs there, and that both are signed for App Store distribution; uploaded to TestFlight (§5.6), not to the nightly release |
| `tsync-browser-extension.zip` | Linux | check that the manifest carries no `key` and the build's version, that no test is packed and that every script parses; uploaded to the Chrome Web Store by hand ([passwords/browser §2](extensions/passwords/browser.md#2-installing)) |

### 5.1 The nightly release

One rolling prerelease, `nightly`. A single shared action publishes to it: it creates the release
when missing (release workflows race to), replaces the artifacts of the same name and records the
commit they were built from.

### 5.2 Repositories

After a package release publishes, `release-repo` rebuilds the apt and dnf repositories from what the
nightly release holds, signs them with the repository key, checks that `tsync` installs from them,
and deploys them to Pages. A rebuild is idempotent: two triggers in a row produce the same site.

The repository is also a Homebrew tap: `Casks/tsync.rb` installs the nightly `tsync.pkg`. The
nightly release replaces the package at one URL, so the cask pins no version and no checksum; the
installer's check of the Developer ID signature and notarization stands in for the checksum, and
`brew upgrade --cask --greedy` takes the current build. Homebrew runs a cask's uninstall steps on
upgrade too, so they stop the service, quit the app and remove the package and the command-line
link, and leave the domains and local data to `tsync fileprovider purge`
([frontends/file-provider.md §9.4](frontends/file-provider.md#94-purge-uninstall)).
`release-macos` passes the cask through `brew style` and `brew audit --strict`.

### 5.3 macOS signing

The signing assets come from secrets into a throwaway keychain whose keys every signing tool may use
without a prompt; a prompt hangs the runner until its timeout. The contents are signed with the
Developer ID Application identity and the package with the Developer ID Installer identity, then
notarized and stapled. `CFBundleVersion` is the workflow's run number. On a push or pull request
without the secrets (a fork), the job builds and tests the app unsigned and reports the signing half
"not run".

### 5.4 Android signing

Every published APK is signed with the one tsync key: a phone refuses a build signed by another key
as an update, and every user would have to reinstall. The keystore comes from secrets; the version
code is the workflow's run number, so each build outranks the one before. The job checks the
certificate of the APK it built against the keystore's and refuses to publish any other.

Signing is not publishing. Every build of this repository, a pull request's included, is signed with
the tsync key, so the artifact of any run installs over an installed tsync for testing; only the
builds §2 names are published. Without the secrets (a fork) the job builds with a throwaway key,
runs the same checks except the signer's, and reports the signing half "not run". A signed
artifact of a public repository can be downloaded by others; this is accepted, as for the macOS
package of a pull request (§5.3).

### 5.5 Windows signing

The installer, the programs and the identity package are signed with the tsync code-signing
certificate, timestamped. The identity package's publisher MUST equal the certificate's subject, or
Windows refuses to register it. The certificate comes from secrets; without them (a fork) the job
signs with a throwaway certificate, runs every check but the signer's, and reports the signing half
"not run". The package version is the build's version with the run number as its last field, so each
build outranks the one before.

### 5.6 iOS signing and TestFlight

The job runs on a runner image named for its Xcode (`xcode-27`), never on `macos-latest`: App Store Connect refuses uploads built with an SDK older than the one it requires, and a pinned image moves only when this file does. The core is cross-built for the device only (`ios-device`, [ios.md §3](frontends/ios.md#3-host-layout)), from the cross repository's integration branch and this repository's `.github/opam`. The app is archived with automatic signing against the App Store Connect API key, which lets Xcode create the distribution certificate and the profiles in the cloud, except a new target's first development profile, which a signed build with the team's Xcode account makes once. The archive itself is signed with a development certificate, which Xcode creates on a runner that holds none; since every such creation adds one to an account that holds only a few, the workflow imports one stored development certificate, exported once as a `.p12`, and no other certificate or profile is stored. The identifiers of [ios.md §3.1](frontends/ios.md#31-identifiers) come from secrets, and `TSYNC_APS_ENVIRONMENT` is `production`. `CFBundleVersion` is the workflow's run number, so each upload outranks the one before. The vault's ciphers (XChaCha20-Poly1305, Argon2id) are not the system's, so the app declares `ITSAppUsesNonExemptEncryption` true and `ITSEncryptionExportComplianceCode`, the code App Store Connect issued for its export compliance documentation, given by the identifiers file as `TSYNC_EXPORT_COMPLIANCE_CODE`. Until that code is issued, a build without it declares neither key, and App Store Connect holds each upload under Missing Compliance until the question is answered in its TestFlight tab; the release to the App Store waits on the code.

A build that §2 publishes is uploaded to TestFlight for the internal testers, who need no review, and so is every push to the `testflight` branch of this repository, which puts a branch on the testers' phones before it reaches `main`, without waiting on `test`; the job fails unless App Store Connect accepts the upload. Every other build, and every build without the secrets (a fork), archives the app unsigned, runs the checks above except the signature's, and reports the signing half "not run".

## 6. Secrets

- Every secret a workflow needs is provisioned by a script in `scripts/`: `setup_ci_secrets.sh` for
  the live stores, `setup_repo_signing.sh` for the repository key and `setup_android_signing.sh`
  for the Android keystore (created once; replacing it forces every phone to reinstall). The macOS signing secrets are
  the exception: their certificate is exported by hand, so `macos/RELEASING.md` states the steps.
  The iOS secrets (the API key, its id and issuer, the identifiers of
  [ios.md §3.1](frontends/ios.md#31-identifiers), the export compliance code once issued and the development certificate of §5.6) are set by `setup_ios_signing.sh` from a key
  file, a `.p12` and an identifiers file the operator holds; the App Store Connect app record and the key,
  with the Admin role cloud signing needs, are made by hand, as `ios/RELEASING.md` states.
- A job that requires a secret fails naming each missing one and its script; a job on a fork, which
  receives no secrets, skips the steps that need them and says so.

## 7. Not delivered

Nothing the spec describes is left out of a release. The Linux desktop clients ship as their own
packages, `tsync-tray` and `tsync-dolphin`, built and checked by the Linux release builds
([frontends/linux-desktop.md §5](frontends/linux-desktop.md#5-delivery),
[§6.3](frontends/linux-desktop.md#63-packages)).

## 8. Where the workflows depart

- The Windows job (§3.1 item 6) runs in its own workflow, `test-windows`, which is required for
  merging, as the gate is, but triggers no release:
  releases wait for `test` alone. `release-windows` does not exist yet.

- `release-ios` has uploaded only from the `testflight` branch: the upload from `main`, after the gate, has not been seen.
- `release-android` and `test-android-device` have never run: neither the cross build on a Linux
  runner nor the instrumented suite on an emulator has been seen passing or failing.
- No check drives a real FUSE mount (§3.1 item 1): the end-to-end FUSE test of `main` was not
  rewritten.
- The bucket-side verifier function is not exercised by `conformance`: the rewritten store tests do
  not read `TSYNC_CI_*_VERIFY_FUNCTION`.

## Conformance

- No artifact on the nightly release or in a repository was built from a commit whose gate failed or
  did not run, or from a branch other than `main`.
- Every release build and install test runs on every pull request and push to the development
  branch.
- Every build that claims a component asserts it from `tsync build-info`.
- Exactly one script installs OCaml dependencies, and every building job other than the user-install
  job calls it.
- Every job declares a timeout.
- The Homebrew cask passes `brew style` and `brew audit --strict` on every pull request.
- A published APK is signed with the tsync key and carries the core library built from its own
  commit; the device suite fails when it ran zero tests.
