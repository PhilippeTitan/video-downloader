# AGENTS.md

## How to build the `.ipa` (READ THIS FIRST)

**The build does NOT run on this PC. Do not install WSL, do not install Theos.**
That install was paused in discovery and never resumed — GitHub Actions took over
the same day. Any attempt to set up a local toolchain is wasted work.

The loop is: **push → CI builds on a macOS runner → `gh run download` → Sideloadly.**

```powershell
# 1. commit + push (a push to main triggers the workflow)
git add -A
git commit -m "type(scope): what changed"
git push origin main

# 2. watch it build (~1–2 min; Theos is cached after the first run)
gh run list --workflow=build-ipa.yml --limit 3
gh run watch <RUN_ID> --exit-status --interval 15

# 3. pull the artifact onto this machine
Remove-Item "tools\artifacts\verify\VideoDownloader-ipa\*" -Force -ErrorAction SilentlyContinue
gh run download <RUN_ID> -n VideoDownloader-ipa -D "tools\artifacts\verify\VideoDownloader-ipa"

# 4. hand to Sideloadly
Copy-Item "tools\artifacts\verify\VideoDownloader-ipa\VideoDownloader.ipa" ".\VideoDownloader.ipa" -Force
```

Then: Sideloadly → drag `.ipa` → Apple ID → Start → on the iPad trust the
profile and enable Developer Mode.

### The pipeline (what CI actually does)

Defined in `.github/workflows/build-ipa.yml`, implemented in `tools/build.sh`:

1. `npm install` + `npm run build` in `web/` (a `npm install`, **not** `npm ci` —
   the lockfile is generated on Windows and has no darwin-arm64 entries)
2. explicit `npm install --no-save @rolldown/binding-darwin-arm64@$RVERSION`
   (vite 8's bundler native module — CI needs it pinned by hand)
3. `node tools/inline.cjs` → single-file `web/dist/index.html` (CSS+JS inlined)
4. copy `web/dist/` → `ios/www/`
5. Theos `make FINALPACKAGE=1` in `ios/`
6. zip `Payload/VideoDownloader.app` → `ios/packages/VideoDownloader.ipa`
7. upload artifact `VideoDownloader-ipa`

The `.ipa` is **ad-hoc signed** by Theos; Sideloadly re-signs it with your
Apple ID at install time. That is expected, not a bug.

### Gotchas learned the hard way

- **`runs-on: macos-14` is dead.** It resolves to `macos-14-arm64-us-default`,
  which GitHub rejects with `The configuration '…' is not supported` — the run
  dies in ~2s with no useful log. Use `macos-latest`.
- **`gh run download` has no `-f` flag.** If a stale `.ipa` is already in the
  target dir you get `error extracting … file exists`. Delete the contents first.
- **Never run `tools/inline.cjs` twice in a row.** It errors with
  `no <script>/<link> tags were inlined` because the first run already inlined
  them. Re-run `npm run build` first if you need to re-inline.
- **`expo-app`'s `prestart` hook re-runs the bundling.** If `web/dist` is already
  inlined, `npm start` in `expo-app/` fails for the same reason — build once, or
  start Metro directly with `node ../tools/expo-start.cjs`.
- **`expo-app/AGENTS.md` is corrupt** (2,598 null bytes). It contains nothing.
  This root file is the source of truth.

## Repo layout

| Path | What it is |
|---|---|
| `web/` | React + Vite UI. `web/src/App.tsx` is the main app (~2000 lines). |
| `web/server/api.ts` | Vite middleware API — `/api/analyze`, `/api/stream-url`. |
| `web/src/api.ts` | `LocalEngine` — the `ApiClient`; sends actions to the native shell. |
| `web/src/bridge.ts` | `sendNativeAction` / `hasNativeShell` — the JS↔native contract. |
| `ios/` | Theos Objective-C shell. `BrowserViewController.m` is the core. |
| `ios/Sniffer.js` | Injected into browsing pages to detect video sources. |
| `expo-app/` | Expo Go wrapper — renders the same web UI for quick testing. |
| `tools/` | Build scripts. `*.exe` installers are git-ignored. |
| `docs/discovery/` | Product spec + Q&A ledger (historical decisions). |

## Architecture in one paragraph

Two-layer `WKWebView`: a browsing WebView sits *under* transparent native chrome.
The web UI talks to the native shell through a `WKScriptMessageHandler` named
`vd` (`window.webkit.messageHandlers.vd`). JS → native via `sendNativeAction`;
native → JS via `window.postMessage({source:'vd-native', type, payload})`.
`download-progress` is the message the shell uses to report real download
progress back to the UI.

## Two release tracks (Q080)

- **Track A — extractors/hot-fixes:** JS or web-asset changes only. Live at next
  app launch, no sideload needed.
- **Track B — shell/native/UI:** needs the CI build above + Sideloadly re-sign.

## Rules

- Free Apple ID: sideloaded apps **expire after 7 days** and must be re-signed.
- Pushes to `main` require explicit user go-ahead (Q077).
- Never commit `*.ipa`, `*.p12`, `*.mobileprovision`, or `tools/*.exe`.
