# Pull the newest built .ipa off GitHub Actions and drop it in Downloads.
#
# The app never builds on this PC (see AGENTS.md) — CI does, and this script is
# the last mile: it waits for the run, fetches the artifact, and copies it to
# your Downloads folder so it's sitting there ready for Sideloadly.
#
# Usage:
#   powershell -File tools/get-ipa.ps1            # latest run (waits if building)
#   powershell -File tools/get-ipa.ps1 -RunId 47364496890
#   powershell -File tools/get-ipa.ps1 -NoWait    # fail instead of waiting
#
# Output: <Downloads>\VideoDownloader-<stamp>.ipa
#
# The name is deliberately unique per build. A fixed `VideoDownloader.ipa` gets
# swept out of Downloads by Overlord (the file-tending system on this machine),
# which ate the stable name during testing — timestamped names are left alone.
param(
    [string]$RunId,
    [switch]$NoWait
)

$ErrorActionPreference = 'Stop'

$Repo    = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$Workflow = 'build-ipa.yml'
$Artifact = 'VideoDownloader-ipa'
$Downloads = Join-Path ([Environment]::GetFolderPath('UserProfile')) 'Downloads'

if (-not (Get-Command gh -ErrorAction SilentlyContinue)) {
    Write-Error "gh (GitHub CLI) not found. Install it first: winget install GitHub.cli"
    exit 1
}

Push-Location $Repo
try {
    # ---- 1. locate the run -------------------------------------------------
    if (-not $RunId) {
        Write-Host "==> finding latest $Workflow run"
        $runs = gh run list --workflow $Workflow --limit 1 --json databaseId,status,conclusion `
                | ConvertFrom-Json
        if (-not $runs) { Write-Error "No runs found for $Workflow."; exit 1 }
        $RunId = $runs[0].databaseId
        $status = $runs[0].status
        $conclusion = $runs[0].conclusion
    } else {
        $info = gh run view $RunId --json status,conclusion | ConvertFrom-Json
        $status = $info.status
        $conclusion = $info.conclusion
    }

    # ---- 2. wait for it to finish -----------------------------------------
    if ($status -ne 'completed') {
        if ($NoWait) {
            Write-Error "Run $RunId is still $status. Re-run without -NoWait."
            exit 1
        }
        Write-Host "==> run $RunId is $status — waiting"
        gh run watch $RunId --exit-status --interval 15 | Out-Null
        $info = gh run view $RunId --json status,conclusion | ConvertFrom-Json
        $status = $info.status
        $conclusion = $info.conclusion
    }

    if ($conclusion -ne 'success') {
        Write-Error "Run $RunId finished '$conclusion' — no artifact to fetch. See: gh run view $RunId --log-failed"
        exit 1
    }
    Write-Host "==> run $RunId succeeded"

    # ---- 3. fetch the artifact into a FRESH temp dir -----------------------
    # A clean dir every time: reusing one trips gh's "file exists" extraction
    # error when a previous .ipa is still sitting there.
    $tmp = Join-Path $env:TEMP ("ipa-get-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmp -Force | Out-Null
    try {
        gh run download $RunId -n $Artifact -D $tmp
        $src = Get-ChildItem -Path $tmp -Filter '*.ipa' -Recurse | Select-Object -First 1
        if (-not $src) { Write-Error "Artifact $Artifact had no .ipa in it."; exit 1 }

        # ---- 4. land it in Downloads --------------------------------------
        if (-not (Test-Path $Downloads)) { New-Item -ItemType Directory -Path $Downloads -Force | Out-Null }

        $stamp  = Get-Date -Format 'yyyy-MM-dd_HHmmss'
        $dest   = Join-Path $Downloads "VideoDownloader-$stamp.ipa"
        Copy-Item $src.FullName $dest -Force

        $kb = [math]::Round((Get-Item $dest).Length / 1KB, 1)
        Write-Host ""
        Write-Host "==> ready for Sideloadly:" -ForegroundColor Green
        Write-Host "    $dest  ($kb KB)"
    }
    finally {
        Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}
finally {
    Pop-Location
}
