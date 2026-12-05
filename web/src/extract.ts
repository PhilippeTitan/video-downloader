/**
 * Shared YouTube/media format extraction.
 *
 * Lives in src/ (not server/) because it must run in BOTH places:
 *
 *   - web/server/api.ts  — the Vite dev-server middleware (`/api/analyze`)
 *   - web/src/App.tsx    — the shipped app, which has NO server. The native
 *     shell asks YouTube for the player response and hands us `streamingData`;
 *     we turn it into formats here.
 *
 * Keep this module free of Node builtins and DOM APIs so both bundles can
 * import it.
 */

export interface ExtractedFormat {
  id: string
  label: string
  ext: string
  kind: string
  height?: number
  fps?: number
  vcodec?: string
  acodec?: string
  bitrateKbps?: number
  filesizeBytes?: number
  /** Direct stream URL, when the provider supplied one (not signatureCipher). */
  url?: string
  /** True when the file carries an audio track (progressive/muxed).
   *  Adaptive video-only streams download fine but are SILENT. */
  hasAudio?: boolean
}

/** Codec/mime helpers — iOS AVPlayer handles H.264/AAC in MP4, not VP9/AV1. */
function isMp4(f: any): boolean {
  return !!f?.mimeType && f.mimeType.startsWith('video/mp4')
}
function isH264(f: any): boolean {
  return isMp4(f) && String(f.mimeType).includes('avc1')
}
function isM4a(f: any): boolean {
  return !!f?.mimeType && f.mimeType.startsWith('audio/mp4')
}

/**
 * Extract itag-keyed formats from streamingData.
 *
 * YouTube serves three families, and only the first is self-contained:
 *   - `formats`         progressive, audio+video muxed (capped at 360p)
 *   - `adaptiveFormats` video-only OR audio-only, must be combined to play
 *
 * A picker that lists every raw entry is unusable (26 adaptive rows for one
 * video, several duplicates per resolution, half of them silent WebM/AV1 that
 * iOS cannot play). So we collapse to ONE row per resolution, preferring:
 *   muxed (has audio) > H.264/MP4 > any MP4 > WebM
 * and ONE audio row, preferring M4A/AAC over WebM/Opus.
 */
export function extractFormats(streamingData: any): ExtractedFormat[] {
  const videoByHeight = new Map<number, any>()
  const audioCandidates: any[] = []

  const rankVideo = (f: any): number => {
    let r = 0
    if (f.__muxed) r += 4 // audio included — the only kind that plays standalone
    if (isH264(f)) r += 2 // plays natively on iOS
    else if (isMp4(f)) r += 1
    return r
  }

  const considerVideo = (f: any, muxed: boolean) => {
    if (!f?.url || !f?.itag || !f.height) return
    if (!f.mimeType?.startsWith('video/')) return
    const entry = { ...f, __muxed: muxed }
    const key = f.height
    const prev = videoByHeight.get(key)
    if (!prev || rankVideo(entry) > rankVideo(prev)) videoByHeight.set(key, entry)
  }

  // Progressive (muxed audio+video) — simplest to download
  for (const f of streamingData?.formats || []) considerVideo(f, true)

  // Adaptive video-only (SILENT — no audio track)
  for (const f of streamingData?.adaptiveFormats || []) {
    if (f?.mimeType?.startsWith('video/')) considerVideo(f, false)
    else if (f?.mimeType?.startsWith('audio/')) audioCandidates.push(f)
  }

  const formats: ExtractedFormat[] = []
  for (const f of videoByHeight.values()) {
    formats.push({
      id: String(f.itag),
      label: `${f.height}p`,
      ext: f.mimeType?.includes('webm') ? 'webm' : 'mp4',
      kind: 'video',
      height: f.height,
      fps: f.fps,
      vcodec: f.qualityLabel,
      filesizeBytes: f.contentLength ? parseInt(f.contentLength) : undefined,
      url: f.url,
      hasAudio: !!f.__muxed,
    })
  }

  // One audio row: prefer M4A (iOS-safe) and keep the highest bitrate.
  let audio: any = null
  for (const f of audioCandidates) {
    if (!f?.url || !f?.itag) continue
    if (!audio) { audio = f; continue }
    const better = isM4a(f) && !isM4a(audio)
    const louder = (f.averageBitrate || f.bitrate || 0) > (audio.averageBitrate || audio.bitrate || 0)
    if (better || (isM4a(f) === isM4a(audio) && louder)) audio = f
  }
  if (audio) {
    formats.push({
      id: String(audio.itag),
      label: `Audio ${Math.round((audio.averageBitrate || audio.bitrate || 128000) / 1000)}kbps`,
      ext: audio.mimeType?.includes('webm') ? 'webm' : 'm4a',
      kind: 'audio',
      bitrateKbps: Math.round((audio.averageBitrate || audio.bitrate || 128000) / 1000),
      acodec: audio.mimeType,
      filesizeBytes: audio.contentLength ? parseInt(audio.contentLength) : undefined,
      url: audio.url,
      hasAudio: true,
    })
  }

  // Tallest video first, then audio last.
  formats.sort((a, b) => {
    if (a.kind !== b.kind) return a.kind === 'video' ? -1 : 1
    if (a.kind === 'video') return (b.height || 0) - (a.height || 0)
    return 0
  })

  return formats
}

/** The right-hand column text in the format sheet. */
export function formatMeta(f: ExtractedFormat): string {
  if (f.kind === 'audio') return `Audio · ${f.ext.toUpperCase()}`
  // Adaptive streams carry no audio track — say so instead of shipping a
  // silently-broken file to the user's library.
  const audio = f.hasAudio ? '' : ' · no audio'
  return `${f.ext.toUpperCase()} · ${f.height || 720}p${audio}`
}

/** Trim a player response down to what the sheet actually reads. */
export interface PlayerSummary {
  title?: string
  thumbnail?: string
  durationSec?: number
}

export function summarizePlayer(videoDetails: any): PlayerSummary {
  if (!videoDetails) return {}
  const thumbs = videoDetails.thumbnail?.thumbnails
  return {
    title: videoDetails.title,
    thumbnail: Array.isArray(thumbs) && thumbs.length
      ? thumbs[thumbs.length - 1].url
      : undefined,
    durationSec: videoDetails.lengthSeconds
      ? parseInt(videoDetails.lengthSeconds) || 0
      : undefined,
  }
}

export interface HlsVariant {
  url: string
  height: number
  bandwidth: number
  codecs?: string
  audioGroup?: string
}

/**
 * Parse a YouTube HLS master manifest into one variant per resolution.
 * Prefers the original / en-US audio track when multiple dubs exist.
 */
export function parseHlsMaster(master: string): HlsVariant[] {
  const lines = master.split(/\r?\n/)
  const variants: HlsVariant[] = []
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i]
    if (!line.startsWith('#EXT-X-STREAM-INF:')) continue
    const next = (lines[i + 1] || '').trim()
    if (!next || next.startsWith('#')) continue
    const attrs = line.slice('#EXT-X-STREAM-INF:'.length)
    const res = attrs.match(/RESOLUTION=(\d+)x(\d+)/)
    const bw = attrs.match(/BANDWIDTH=(\d+)/)
    const codecs = attrs.match(/CODECS="([^"]+)"/)
    const audio = attrs.match(/YT-EXT-AUDIO-CONTENT-ID="([^"]+)"/) || attrs.match(/AUDIO="([^"]+)"/)
    if (!res) continue
    const height = parseInt(res[2], 10) || 0
    variants.push({
      url: next,
      height,
      bandwidth: bw ? parseInt(bw[1], 10) || 0 : 0,
      codecs: codecs ? codecs[1] : undefined,
      audioGroup: audio ? audio[1] : undefined,
    })
  }

  // Group by height, prefer original/en-US audio, then highest bandwidth.
  const byHeight = new Map<number, HlsVariant[]>()
  for (const v of variants) {
    const list = byHeight.get(v.height) || []
    list.push(v)
    byHeight.set(v.height, list)
  }
  const picked: HlsVariant[] = []
  for (const [height, list] of byHeight.entries()) {
    list.sort((a, b) => {
      const score = (v: HlsVariant) => {
        const g = (v.audioGroup || '').toLowerCase()
        if (g.includes('original') || g === 'en-us.4' || g === 'en-us') return 3
        if (g.startsWith('en')) return 2
        return 1
      }
      const sa = score(a)
      const sb = score(b)
      if (sa !== sb) return sb - sa
      return b.bandwidth - a.bandwidth
    })
    picked.push({ ...list[0], height })
  }
  picked.sort((a, b) => b.height - a.height)
  return picked
}

/** Build downloadable HLS format options from a master manifest. */
export function hlsFormatsFromMaster(master: string): ExtractedFormat[] {
  return parseHlsMaster(master).map((v) => ({
    id: `hls-${v.height}`,
    label: `${v.height}p`,
    ext: 'ts',
    kind: 'video',
    height: v.height,
    bitrateKbps: v.bandwidth ? Math.round(v.bandwidth / 1000) : undefined,
    url: v.url,
    hasAudio: true,
    vcodec: v.codecs,
  }))
}
