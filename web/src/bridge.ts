/**
 * Contract between the native iOS shell and this web UI.
 *
 * The shell embeds this app in a WKWebView layered ABOVE a browsing
 * WKWebView (chrome-over-content). Scripts injected into the browsing view
 * report anything downloadable - page URLs, .m3u8 HLS manifests, direct
 * media files - by posting a message INTO this view:
 *
 *   window.postMessage(
 *     { source: 'vd-native', type: 'detect', payload: { url, kind, title, tabId } },
 *     '*',
 *   )
 */

export type DetectionKind = 'hls' | 'video' | 'page'

export interface DetectionEvent {
  /** Absolute URL of the detected source (manifest, media file or page). */
  url: string
  kind: DetectionKind
  /** Optional page/video title for display. */
  title?: string
  /** Per-tab detection scope (Q046). */
  tabId?: string
}

interface NativeEnvelope {
  source: 'vd-native'
  type: string
  payload: unknown
}

function isNativeEnvelope(data: unknown): data is NativeEnvelope {
  if (typeof data !== 'object' || data === null) return false
  const envelope = data as Partial<NativeEnvelope>
  return envelope.source === 'vd-native' && typeof envelope.type === 'string'
}

/** The shell renders the envelope with NSString string-formatting, which
 *  produces a JSON string passed to postMessage — normalize so both shapes
 *  (string and object) resolve before the envelope check. */
function unwrapNativeData(data: unknown): unknown {
  if (typeof data === 'string') {
    try {
      const parsed: unknown = JSON.parse(data)
      if (parsed && typeof parsed === 'object') return parsed
    } catch { /* not JSON — fall through */ }
  }
  return data
}

/** Subscribe to detection messages from the native shell. Returns unsubscribe. */
export function onDetection(handler: (event: DetectionEvent) => void): () => void {
  const listener = (event: MessageEvent<unknown>) => {
    const data = unwrapNativeData(event.data)
    if (isNativeEnvelope(data) && data.type === 'detect') {
      const payload = data.payload as DetectionEvent | undefined
      if (payload?.url) handler(payload)
    }
  }
  window.addEventListener('message', listener)
  return () => window.removeEventListener('message', listener)
}

export interface NavStateEvent {
  /** Index of the browsing tab this state belongs to (web tab order). */
  tabIndex: number
  url: string
  title?: string
  canGoBack: boolean
  canGoForward: boolean
}

/** Subscribe to browsing-WebView navigation state (back/forward enablement
 *  + live URL/title per tab). Returns unsubscribe. */
export function onNavState(handler: (event: NavStateEvent) => void): () => void {
  const listener = (event: MessageEvent<unknown>) => {
    const data = unwrapNativeData(event.data)
    if (isNativeEnvelope(data) && data.type === 'navState') {
      const payload = data.payload as NavStateEvent | undefined
      if (payload && typeof payload.tabIndex === 'number') handler(payload)
    }
  }
  window.addEventListener('message', listener)
  return () => window.removeEventListener('message', listener)
}

/* ------------------------------------------------------------------ *
 * UI -> Shell Bridge Messages
 * ------------------------------------------------------------------ */

interface VkHandler {
  postMessage(message: unknown): void
}

interface ShellWindow {
  webkit?: { messageHandlers?: { vd?: Partial<VkHandler> } }
}

interface RnWindow {
  ReactNativeWebView?: { postMessage?: (message: string) => void }
}

function shellHandler(): VkHandler | null {
  const handler = (window as ShellWindow).webkit?.messageHandlers?.vd
  if (handler && typeof handler.postMessage === 'function') return handler as VkHandler
  // Expo Go (react-native-webview): same envelope, JSON string over the wire.
  const rn = (window as RnWindow).ReactNativeWebView
  if (rn && typeof rn.postMessage === 'function') {
    return { postMessage: (message: unknown) => rn.postMessage!(JSON.stringify(message)) }
  }
  return null
}

/** True when running inside the iOS shell (its WKScriptMessageHandler exists). */
export function hasNativeShell(): boolean {
  return shellHandler() !== null
}

/** Send an action message to the native shell. */
export function sendNativeAction(type: string, payload?: unknown): boolean {
  const handler = shellHandler()
  if (!handler) return false
  handler.postMessage({ source: 'vd-ui', type, payload })
  return true
}

/** Ask the shell's browsing WebView to load a URL. */
export function requestNavigation(url: string): boolean {
  return sendNativeAction('navigate', { url })
}

/** Send a debug line to the native shell console (Metro terminal). */
export function debugLog(msg: string): void {
  sendNativeAction('log', { msg })
}

/** Ask the shell to switch the active browsing tab (Q010, Q046).
 *  Index order mirrors the web tab list (web is the source of truth). */
export function requestSwitchTab(index: number): boolean {
  return sendNativeAction('switchTab', { index })
}

/** Ask the shell to close a tab by index (Q016). */
export function requestCloseTab(index: number): boolean {
  return sendNativeAction('closeTab', { index })
}

/** Ask the shell to open a new empty tab. */
export function requestNewTab(): boolean {
  return sendNativeAction('newTab')
}

/** Push the full web tab list (source of truth) to the shell so its browsing
 *  WebView mirror can't drift after UI reloads / fast refresh. */
export function requestSyncTabs(
  tabs: { id: string; url: string; title?: string }[],
  activeIndex: number,
): boolean {
  return sendNativeAction('syncTabs', { tabs, activeIndex })
}

/** Ask the shell to reload the active browsing tab (Q058 refresh). */
export function requestReload(): boolean {
  return sendNativeAction('reload')
}

/** Ask the shell to go back in the active browsing tab's history. */
export function requestGoBack(): boolean {
  return sendNativeAction('goBack')
}

/** Ask the shell to go forward in the active browsing tab's history. */
export function requestGoForward(): boolean {
  return sendNativeAction('goForward')
}

/** Page-load lifecycle of the active browsing tab (drives the sequence's
 *  load -> done gate: the page is revealed once it has loaded). */
export interface PageLoadEvent {
  tabIndex: number
  state: 'start' | 'end' | 'error'
  url?: string
  message?: string
}

/** Subscribe to browsing-WebView page-load events. Returns unsubscribe. */
export function onPageLoad(handler: (event: PageLoadEvent) => void): () => void {
  const listener = (event: MessageEvent<unknown>) => {
    const data = unwrapNativeData(event.data)
    if (isNativeEnvelope(data) && data.type === 'pageLoad') {
      const payload = data.payload as PageLoadEvent | undefined
      if (payload && typeof payload.tabIndex === 'number') handler(payload)
    }
  }
  window.addEventListener('message', listener)
  return () => window.removeEventListener('message', listener)
}

export interface BrowserPaneRect {
  x: number
  y: number
  w: number
  h: number
  /** false = positioned but invisible (page loads hidden); true = revealed. */
  visible: boolean
  /** Full (unclipped) slot rect. Set only while `rdown` clips x/y/w/h to the
   *  wipe region — the native shell keeps the WebView's frame STATIC at
   *  `frame` and clips it with an overflow wrapper instead, so the page's
   *  viewport never resizes mid-animation (no relayout, no reloads). */
  frame?: { x: number; y: number; w: number; h: number }
}

/** Place the browsing WebView INSIDE the app layout at this rect (the
 *  `.browser-slot` box). With `visible: false` it loads hidden; with
 *  `visible: true` the shell reveals it (fade + short slide). Pass null to
 *  hide the browser entirely (home / idle: only the UI is visible). */
export function requestBrowserPane(rect: BrowserPaneRect | null): boolean {
  return sendNativeAction('browserPane', rect ?? undefined)
}

/** Trigger iOS system share sheet for a completed file (Q042). */
export function requestShareFile(filePath: string, title?: string): boolean {
  return sendNativeAction('shareFile', { filePath, title })
}

/** Clear web browsing cookies, storage, and cache in the native shell (Q055). */
export function requestClearBrowsingData(): boolean {
  return sendNativeAction('clearBrowsingData')
}

/** Trigger export of all completed files via system share sheet (Q070). */
export function requestExportAll(): boolean {
  return sendNativeAction('exportAll')
}

/* ------------------------------------------------------------------ *
 * On-device analysis
 *
 * The shipped .ipa has NO HTTP server, so `/api/analyze` and
 * `/api/stream-url` never resolve on device (the chrome loads index.html
 * from file://). The shell fetches the page instead and returns
 * ytInitialPlayerResponse here, where the TypeScript extractor turns it
 * into a format list. In a plain browser (no shell) callers fall back to
 * the Vite dev-server routes.
 * ------------------------------------------------------------------ */

export interface PlayerAnalysis {
  ok?: boolean
  /** YouTube's playability status string (e.g. LOGIN_REQUIRED, ERROR, UNPLAYABLE) - present when YouTube itself rejected the video. */
  status?: string
  /** Which shell path produced this result: 'page' (ran inside youtube.com,
   *  carries the session), 'native' (fallback POST, no session) or 'none'. */
  via?: string
  videoDetails?: Record<string, any>
  streamingData?: Record<string, any>
  /** HLS master manifest fetched natively (avoids CORS in file:// webview). */
  hlsManifest?: string
}

let analysisSeq = 0
const pendingAnalysis = new Map<string, (result: PlayerAnalysis | null) => void>()
let analysisListenerInstalled = false

function installAnalysisListener(): void {
  if (analysisListenerInstalled || typeof window === 'undefined') return
  analysisListenerInstalled = true
  window.addEventListener('message', (event: MessageEvent<unknown>) => {
    const data = unwrapNativeData(event.data)
    if (!isNativeEnvelope(data) || data.type !== 'analyze-result') return
    const payload = data.payload as Partial<PlayerAnalysis> & { id?: string; ok?: boolean }
    if (!payload?.id) return
    const resolve = pendingAnalysis.get(payload.id)
    if (!resolve) return
    pendingAnalysis.delete(payload.id)
    // Resolve with the full envelope payload (ok + status + data) so callers
    // can tell "YouTube rejected this video" apart from "no reply came back".
    resolve(payload as PlayerAnalysis)
  })
}

/**
 * Ask the shell to fetch `url` and hand back the player response.
 * Resolves null only when the shell never replies (timeout / missing
 * implementation); otherwise resolves with `{ ok, status, ... }` so callers
 * can distinguish a YouTube-side rejection from a transport failure.
 */
export function requestAnalysis(url: string, timeoutMs = 25000): Promise<PlayerAnalysis | null> {
  if (!hasNativeShell()) return Promise.resolve(null)
  installAnalysisListener()
  const id = `an${++analysisSeq}`
  return new Promise((resolve) => {
    const timer = setTimeout(() => {
      pendingAnalysis.delete(id)
      resolve(null)
    }, timeoutMs)
    pendingAnalysis.set(id, (result) => {
      clearTimeout(timer)
      resolve(result)
    })
    sendNativeAction('analyze', { id, url })
  })
}


let cookiesSeq = 0
const pendingCookies = new Map<string, (result: string | null) => void>()
let cookiesListenerInstalled = false
function installCookiesListener(): void {
  if (cookiesListenerInstalled || typeof window === 'undefined') return
  cookiesListenerInstalled = true
  window.addEventListener('message', (event: MessageEvent) => {
    const data = event.data
    if (!isNativeEnvelope(data) || data.type !== 'cookies-result') return
    const payload = (data.payload ?? {}) as { id?: string; cookies?: string }
    if (!payload.id) return
    const resolve = pendingCookies.get(payload.id)
    if (!resolve) return
    pendingCookies.delete(payload.id)
    resolve(typeof payload.cookies === 'string' ? payload.cookies : null)
  })
}

export function requestCookies(timeoutMs = 8000): Promise<string | null> {
  if (!hasNativeShell()) return Promise.resolve(null)
  installCookiesListener()
  const id = 'ck' + (++cookiesSeq)
  return new Promise((resolve) => {
    const timer = setTimeout(() => { pendingCookies.delete(id); resolve(null) }, timeoutMs)
    pendingCookies.set(id, (result) => { clearTimeout(timer); resolve(result) })
    sendNativeAction('getCookies', { id })
  })
}


let resolveSeq = 0
const pendingResolve = new Map<string, (result: any) => void>()
let resolveListenerInstalled = false
function installResolveListener(): void {
  if (resolveListenerInstalled || typeof window === 'undefined') return
  resolveListenerInstalled = true
  window.addEventListener('message', (event: MessageEvent) => {
    const data = event.data
    if (!isNativeEnvelope(data) || data.type !== 'resolveyt-result') return
    const payload = (data.payload ?? {}) as { id?: string; ok?: boolean; url?: string; client?: string }
    if (!payload.id) return
    const resolve = pendingResolve.get(payload.id)
    if (!resolve) return
    pendingResolve.delete(payload.id)
    resolve(payload)
  })
}

export function requestResolveYouTube(url: string, timeoutMs = 12000): Promise<{ok:boolean; url?:string; client?:string} | null> {
  if (!hasNativeShell()) return Promise.resolve(null)
  installResolveListener()
  const id = 'ry' + (++resolveSeq)
  return new Promise((resolve) => {
    const timer = setTimeout(() => { pendingResolve.delete(id); resolve(null) }, timeoutMs)
    pendingResolve.set(id, (result) => { clearTimeout(timer); resolve(result) })
    sendNativeAction('resolveYouTube', { id, url })
  })
}
