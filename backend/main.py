import os
import subprocess
import tempfile
import uuid
from pathlib import Path
from urllib.parse import quote

from fastapi import FastAPI, HTTPException, Query, Body
from fastapi.responses import FileResponse, JSONResponse
from fastapi.middleware.cors import CORSMiddleware

app = FastAPI()
app.add_middleware(CORSMiddleware, allow_origins=["*"], allow_methods=["*"], allow_headers=["*"])
TMP = Path(os.environ.get("TMPDIR", "/tmp")) / "vd"
TMP.mkdir(parents=True, exist_ok=True)

PROXY = os.environ.get("PROXY_URL", "").strip()

def ytdlp_base(use_cookies: bool):
    cmd = [
        "yt-dlp",
        "--no-playlist",
        "--no-warnings",
        "--js-runtimes", "deno:/usr/local/bin/deno",
    ]
    # With real cookies prefer default/web clients; without cookies try mobile clients.
    if use_cookies:
        cmd += ["--extractor-args", "youtube:player_client=web,web_safari,mweb"]
    else:
        cmd += ["--extractor-args", "youtube:player_client=mweb,web_safari,ios;player_skip=webpage,configs"]
    if PROXY:
        cmd += ["--proxy", PROXY]
    return cmd


@app.get("/health")
def health():
    return {"ok": True, "proxy": bool(PROXY)}


@app.get("/debug/session")
def debug_session(session: str = Query(...)):
    cf = _cookie_file(session)
    if not cf:
        return {"ok": False, "error": "no session"}
    txt = Path(cf).read_text(encoding="utf-8", errors="ignore")
    lines = [l for l in txt.splitlines() if l and not l.startswith("#")]
    return {"ok": True, "bytes": len(txt), "cookieCount": len(lines), "sample": lines[:3]}


@app.post("/session")
def create_session(payload: dict = Body(...)):
    cookies = payload.get("cookies") or ""
    if not isinstance(cookies, str) or len(cookies) < 10:
        return JSONResponse({"ok": False, "error": "cookies required"}, status_code=400)
    sid = uuid.uuid4().hex
    p = TMP / f"cookies-{sid}.txt"
    p.write_text(cookies, encoding="utf-8")
    return {"ok": True, "sessionId": sid}


def _cookie_file(session: str | None):
    if not session:
        return None
    p = TMP / f"cookies-{session}.txt"
    if p.exists():
        return str(p)
    return None


@app.get("/info")
def info(url: str = Query(...), session: str | None = Query(None)):
    try:
        cf = _cookie_file(session)
        cmd = ytdlp_base(bool(cf))
        if cf:
            cmd += ["--cookies", cf]
        cmd += ["--dump-single-json", url]
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=120)
        if p.returncode != 0:
            return JSONResponse({"ok": False, "error": (p.stderr or p.stdout)[-2000:]}, status_code=502)
        import json
        j = json.loads(p.stdout)
        fmts = []
        for f in (j.get("formats") or []):
            if not f.get("url"):
                continue
            fmts.append({
                "format_id": f.get("format_id"),
                "ext": f.get("ext"),
                "height": f.get("height"),
                "acodec": f.get("acodec"),
                "vcodec": f.get("vcodec"),
                "fps": f.get("fps"),
                "tbr": f.get("tbr"),
                "filesize": f.get("filesize") or f.get("filesize_approx"),
                "format_note": f.get("format_note"),
                "protocol": f.get("protocol"),
                "has_audio": f.get("acodec") not in (None, "none"),
                "has_video": f.get("vcodec") not in (None, "none"),
            })
        return {
            "ok": True,
            "id": j.get("id"),
            "title": j.get("title"),
            "thumbnail": j.get("thumbnail"),
            "duration": j.get("duration"),
            "formats": fmts[-60:],
        }
    except Exception as e:
        return JSONResponse({"ok": False, "error": str(e)}, status_code=500)


@app.get("/download")
def download(url: str = Query(...), format: str = Query("best[ext=mp4]/best"), session: str | None = Query(None)):
    # Download+merge on server then return file. Simple and reliable for iPad client.
    out_id = uuid.uuid4().hex[:12]
    out_tpl = str(TMP / f"{out_id}.%(ext)s")
    cf = _cookie_file(session)
    cmd = ytdlp_base(bool(cf))
    if cf:
        cmd += ["--cookies", cf]
    cmd += [
        "-f", format,
        "--merge-output-format", "mp4",
        "-o", out_tpl,
        url,
    ]
    p = subprocess.run(cmd, capture_output=True, text=True, timeout=300)
    if p.returncode != 0:
        return JSONResponse({"ok": False, "error": (p.stderr or p.stdout)[-4000:]}, status_code=502)
    # find output file
    files = list(TMP.glob(f"{out_id}.*"))
    if not files:
        return JSONResponse({"ok": False, "error": "no output file"}, status_code=500)
    f = max(files, key=lambda x: x.stat().st_size)
    name = f.name
    return FileResponse(str(f), media_type="application/octet-stream", filename=name)
