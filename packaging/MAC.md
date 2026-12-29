# The Mac program

`macos-arm64`: macOS 15 or later on Apple silicon. The **Programs** workflow builds it natively on GitHub's
`macos-15` runner and signs it ad hoc. Intel Macs have no program; they can use Docker.

## Signatures

Apple silicon runs only signed code. The linker already signs every arm64 program ad hoc; the workflow
replaces that with an explicit ad-hoc signature and a stable identifier:

```sh
codesign --force --sign - --identifier dev.context.blood-browser blood-browser
codesign --verify --strict --verbose=2 blood-browser
```

An ad-hoc signature proves nothing about who made the file. What it means in practice:

| How the file arrives | Ad hoc (now) | Developer ID, notarized |
|---|---|---|
| `npx`, `npm install`, `install.sh` (curl), Docker, a build | runs: no quarantine attribute is set | runs |
| Downloaded with Safari or Chrome, then opened | blocked by Gatekeeper; the user must `xattr -d com.apple.quarantine blood-browser` or allow it in System Settings | runs, after an online check the first time |
| Copied from a quarantined zip or AirDrop | blocked, as above | runs |
| Shown in security tools (Santa, MDM allow-lists) | no team identifier to allow | can be allowed by team ID |

A **Developer ID Application** certificate (Apple Developer Program, $99 a year, issued to the company) gives
the program a team identity, and with the hardened runtime and a timestamp it can be **notarized**: Apple scans
it and issues a ticket that Gatekeeper checks. A bare executable can't have the ticket stapled to it, so the
first launch of a browser-downloaded copy checks online; a `.pkg` or `.dmg` around it can be stapled. Notarization
also requires the hardened runtime. The program writes no executable memory (no JIT) and loads no libraries
of its own, so it should need no entitlements; check the first notarized build with the smoke tests.

The app below is signed and notarized this way. The bare program in a release is still signed ad hoc, so npm, the
shell installer and Docker are unaffected, and only browser downloads of the bare file need the `xattr` line.

## The app (.dmg)

`mac/package.sh` makes `Blood-Browser-VERSION.dmg` with **Blood Browser.app** ([source](../apps/mac)), a browser with a
window: address bar, tabs, back and forward, links, forms, scrolling and zoom. The finished `blood-browser` program is
inside it. The app starts it with `--remote-debugging-pipe`, so no port is open, shows its screencast and sends it the
mouse and keys ([protocol](../docs/CDP.md)). Cookies are in `~/Library/Application Support/Blood Browser`.
**Help > Save Debug Report…** saves a picture of the page and its errors for a bug report. Missing: passkeys, downloads, sound and video controls, find in page, printing, bookmarks, and VoiceOver support for page contents.
The engine is pre-alpha and its TLS is unaudited: not for banking or important logins.

```sh
packaging/mac/package.sh                            # newest release tag, no keys: to try on this Mac
packaging/mac/package.sh --ref v0.1.12 --sign sign  # your Developer ID, nothing uploaded
packaging/mac/package.sh --program out/mac/blood-browser-0.1.12 --sign notarize   # for other people
apps/mac/test/test.sh out/mac/blood-browser-0.1.12  # real clicks, keys and scrolling in the app's window
```

It builds a release tag because a checkout of `main` reports an old version. Files go to `out/mac`. `--sign notarize`
uploads the disk image to Apple, waits, staples the ticket, and asks Gatekeeper about the image and the app.

Whose keys it uses is configuration, not source. Copy `mac/signing.env.example` to `mac/signing.env`, which git
ignores, and fill in:

| Variable | What |
|---|---|
| `MAC_SIGN_IDENTITY` | the Developer ID Application certificate's name in the Keychain |
| `MAC_NOTARY_KEY`, `MAC_NOTARY_KEY_ID`, `MAC_NOTARY_ISSUER` | an App Store Connect API key: the path of its `.p8`, and its IDs |
| `MAC_NOTARY_PROFILE` | instead of the key: a `notarytool store-credentials` profile |
| `MAC_BUNDLE_ID` | optional: the app's identifier |

The environment wins over the file, and `MAC_SIGNING_ENV` names another file. Needs Node and the
[build prerequisites](README.md#building). The icon comes from `mac/icon.svg`. The release workflows don't make the
disk image yet.

## If the macos-15 runner can't build it

The build peaks at about 17 GB. GitHub's `macos-15` runner has 7 GB and three cores, and gets through it by
swapping: it passed on December 24 (install 259 s, 890/890 unit tests). If the program grows past what swap can
carry, the job will time out or be killed. Linking a Darwin program on Linux isn't an option: it needs Apple's SDK,
which may only be used on Apple hardware.

On an Apple silicon Mac with 48 GB, from a clean checkout of the commit to release:

```sh
xcode-select --install                     # once: Command Line Tools (Clang)
git clone https://github.com/context-dot-dev/blood-browser.git && cd blood-browser
git checkout COMMIT
./install.sh doctor                        # prerequisites, fonts, Keychain roots
./install.sh build --prefix "$PWD/stage"   # 5 to 15 minutes; fetches the pinned Blood into ~/.blood
codesign --force --sign - --identifier dev.context.blood-browser stage/bin/blood-browser
codesign --verify --strict --verbose=2 stage/bin/blood-browser
stage/bin/blood-browser version && stage/bin/blood-browser doctor
node tests/smoke/smoke.mjs "$PWD/stage/bin/blood-browser" --js
node packaging/font-smoke.mjs "$PWD/stage/bin/blood-browser"
cp stage/bin/blood-browser blood-browser-macos-arm64
shasum -a 256 blood-browser-macos-arm64
```

Then give that file to the packaging steps in place of the workflow artifact: `pack.mjs --darwin-arm64
blood-browser-macos-arm64` for npm and `release.sh ... macos-arm64=blood-browser-macos-arm64` for a release.
Send the `shasum` line along with it, so the packer can check it arrived intact (`--sums`).
