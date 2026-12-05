# AGENTS.md

## How to build the `.ipa` (READ THIS FIRST)

**The build does NOT run on this PC. Do not install WSL, do not install Theos.**
That install was paused in discovery and never resumed — GitHub Actions took over
the same day. Any attempt to set up a local toolchain is wasted work.

The loop is: **push → CI builds on a macOS runner → `tools/get-ipa.ps1` → Sideloadly.**

```powershell
# 1. commit + push (a push to main triggers the workflow)
git add -A
git commit -m "type(scope): what changed"
git push origin main

# 2. wait for CI, fetch the artifact, drop it in Downloads — one command
powershell -ExecutionPolicy Bypass -File tools\get-ipa.ps1
```

That prints the path it landed at, e.g.
`C:\Users\drato\Downloads\VideoDownloader-2026-12-04_104244.ipa`.

Then: Sideloadly → drag that `.ipa` → Apple ID → Start → on the iPad trust the
profile and enable Developer Mode.

`tools/get-ipa.ps1` options: `-RunId <id>` for a specific run, `-NoWait` to fail
instead of waiting out a running build. It downloads into a fresh temp dir each
time (reusing one trips gh's `file exists` extraction error) and cleans up after.

<details>
<summary>Manual equivalent (if you'd rather run the steps yourself)</summary>

```powershell
gh run list --workflow=build-ipa.yml --limit 3
gh run watch <RUN_ID> --exit-status --interval 15

# delete stale contents FIRST — gh has no -f and fails on "file exists"
Remove-Item "tools\artifacts\verify\VideoDownloader-ipa\*" -Force -ErrorAction SilentlyContinue
gh run download <RUN_ID> -n VideoDownloader-ipa -D "tools\artifacts\verify\VideoDownloader-ipa"
```

</details>

> **Downloads naming:** the script writes `VideoDownloader-<timestamp>.ipa`, not
> a fixed `VideoDownloader.ipa`. Overlord — the file-tending system on this
> machine — sweeps the predictable name out of Downloads; timestamped names are
> left alone. Don't "fix" this back to a stable name.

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
  target dir you get `error extracting … file exists`. `get-ipa.ps1` sidesteps
  this by using a fresh temp dir every run; if going manual, delete first.
- **Never run `tools/inline.cjs` twice in a row.** It errors with
  `no <script>/<link> tags were inlined` because the first run already inlined
  them. Re-run `npm run build` first if you need to re-inline.
- **`expo-app`'s `prestart` hook re-runs the bundling.** If `web/dist` is already
  inlined, `npm start` in `expo-app/` fails for the same reason — build once, or
  start Metro directly with `node ../tools/expo-start.cjs`.
- **`expo-app/AGENTS.md` is corrupt** (2,598 null bytes). It contains nothing.
  This root file is the source of truth.
- **Never `removeFromSuperview` a browsing `WKWebView` to hide it.** Detaching
  tears down its render surface, so re-adding repaints the whole page — that was
  the blank flash on every tab switch. Hide with `alpha` +
  `userInteractionEnabled`; every tab's view stays mounted.
- **YouTube analysis must run INSIDE the loaded page.** The same innertube POST
  that answers `LOGIN_REQUIRED` from `NSURLSession` returns `status: OK` with 27
  plain, un-ciphered URLs when executed in the page's content world with
  `credentials:'include'` — the gate is the missing session, not the IP. Native
  POST is only the fallback (`analyzeWithNativeRequest:`).
- **The UI's animations are CSS, not React state.** Overlays (`sw`, `tm`, `hm`,
  `pm`, `adding`, `dw`) mount on their boolean and animate with a `transition`
  on `opacity`/`transform`; their `*p` fields are only ever 0 or 1, flipped in
  `syncFades()`. Two rules that bit us:
  - The mount condition must be `open || prog > 0 || fadeOut === key`. If it is
    just `open`, the node unmounts on the same commit that would fade it, and
    the close looks instant.
  - Do NOT use `requestAnimationFrame` to set the start value for the enter
    transition: rAF is throttled whenever the view is not foreground (which a
    `WKWebView` in this app frequently is), so the flip lands hundreds of ms
    late. Read `document.body.offsetHeight` to flush the painted start state,
    then `setState` the end value.
  - Per-frame `setState` re-creates ~4,600 lines of JSX. Anything that runs
    every frame must write to the DOM directly (like the marquee) or be a CSS
    transition — never a `setState` in the tick.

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
