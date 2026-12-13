# MuseLite

A minimal WKWebView shell for **muse.ai** — lets you run Meta's Muse personal
AI agent on iOS **17.0 and later** (the official `Muse from Meta` app requires
iOS 18.0 and cannot be downgraded).

This is *not* a patched copy of Meta's app. It is an independent browser shell
that loads the official web/PWA build of Muse at https://muse.ai.

## Why

| | Official app | MuseLite |
|---|---|---|
| Minimum iOS | 18.0 | **17.0** |
| Engine | native | same WebKit + same muse.ai PWA bundle |
| Login | Meta account | Meta account (persists in WKWebView cookie store) |

muse.ai already ships a full PWA (`manifest.json` → `display: standalone`,
`start_url: /?__pwa=1`), so a WebView shell behaves almost identically to the
installed app: full-screen, no browser chrome, persistent session.

## Build

GitHub Actions (`.github/workflows/build.yml`) produces an **unsigned IPA** on
every push to `main`:

* Runner: `macos-latest` (Xcode 26.6, iOS SDK 26.5), `xcodebuild archive` with `CODE_SIGNING_ALLOWED=NO`
* Output: `MuseLite-unsigned.ipa` artifact + SHA-256

## Install on iOS 17

1. Download `MuseLite-unsigned.ipa` from the Actions artifact (or a Release).
2. Sign & install with **Sideloadly**, **AltStore**, **Feather**, **ESign**, or
   any signer using your own Apple ID. A free Apple ID works (7-day refresh).
3. Trust the developer profile in Settings → General → VPN & Device Management.
4. Launch **Muse** and sign in with your Meta account.

> Free Apple ID sideloads expire after 7 days — re-sign to keep it working.

## What's implemented

* Full-screen WKWebView, no chrome, viewport locked to device width
* `applicationNameForUserAgent` mimics a real Safari tab (avoids "unsupported browser" gates)
* Persistent website data store → login survives relaunch
* OAuth popups (Facebook / Instagram login) handled in-app
* Microphone / camera / photo permissions wired for Voice Mode and attachments
* Pull-to-refresh, load progress bar, offline retry screen
* External links open in SFSafariViewController

## Files

```
project.yml                    XcodeGen spec (deployment target 17.0)
MuseLite/Info.plist            bundle config, ATS, permission strings
MuseLite/AppDelegate.swift     UIWindow bootstrap
MuseLite/RootViewController.swift  WebView shell + navigation policy
MuseLite/Assets.xcassets/      app icon
```

## Legal

Not affiliated with Meta. Muse, muse.ai and the icon are Meta's property.
For personal use only — do not redistribute.

<!-- patched build: safe-area + photo picker -->
