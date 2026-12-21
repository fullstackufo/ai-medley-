#!/bin/bash
set -euo pipefail

# ==============================================================================
# SPACEPIPE INGEST SCRIPT
# Supports: Twitter/X Spaces, YouTube, Clubhouse, LinkedIn Audio, and more
# Powered by yt-dlp
# Includes: duplicate detection against existing GitHub Releases
# ==============================================================================

WORK_DIR="work"
TARGET_URL=""

# 1. Determine Input Source
if [[ -n "${MANUAL_RELEASE_TAG:-}" ]]; then
    echo "Using Manual Pre-Staged Release Tag: $MANUAL_RELEASE_TAG"
    RELEASE_TAG="$MANUAL_RELEASE_TAG"
    mkdir -p "$WORK_DIR"
    MP3_FILE=$(find "$WORK_DIR" \( -name "*.m4a" -o -name "*.mp3" \) 2>/dev/null | head -n 1 || true)
    if [[ -z "$MP3_FILE" && -n "${GITHUB_TOKEN:-}" && -n "${GITHUB_REPOSITORY:-}" ]]; then
        gh release download "$RELEASE_TAG" --pattern "*.m4a" --dir "$WORK_DIR" || gh release download "$RELEASE_TAG" --pattern "*.mp3" --dir "$WORK_DIR" || true
        MP3_FILE=$(find "$WORK_DIR" \( -name "*.m4a" -o -name "*.mp3" \) 2>/dev/null | head -n 1 || true)
    fi
    if [[ -n "$MP3_FILE" ]]; then
        SPACE_TITLE="$MANUAL_RELEASE_TAG"
        SPACE_ID="${MANUAL_RELEASE_TAG#*_}"
        EPISODE_DATE="${MANUAL_RELEASE_TAG:0:8}"
        if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
            DELIM="EOF_$(date +%s%N)"
            {
                echo "mp3_path=$MP3_FILE"
                echo "release_tag=$RELEASE_TAG"
                echo "space_title<<$DELIM"
                echo "$SPACE_TITLE"
                echo "$DELIM"
                echo "space_id=$SPACE_ID"
                echo "episode_date=$EPISODE_DATE"
                echo "already_exists=false"
            } >> "$GITHUB_OUTPUT"
        fi
        echo "Pre-staged release processed successfully."
        exit 0
    fi
fi

if [[ -n "${MANUAL_URL:-}" ]]; then
    echo "Using Manual URL from Workflow Input"
    TARGET_URL="$MANUAL_URL"
else
    # Prioritize space_queue.txt if it contains a non-comment URL
    if [[ -f "space_queue.txt" ]] && grep -v '^[[:space:]]*#' space_queue.txt | grep -q '[^[:space:]]'; then
        QUEUE_FILE="space_queue.txt"
    else
        QUEUE_FILE="${QUEUE_FILE:-batch_queue.txt}"
    fi

    if [[ ! -f "$QUEUE_FILE" ]]; then
        echo "::notice::Queue file $QUEUE_FILE not found — nothing to ingest."
        if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
            echo "already_exists=true" >> "$GITHUB_OUTPUT"
        fi
        exit 0
    fi
    TARGET_URL=$(grep -v '^[[:space:]]*$' "$QUEUE_FILE" | grep -v '^[[:space:]]*#' | head -n 1 | tr -d '[:space:]' || true)
    if [[ -z "$TARGET_URL" ]]; then
        echo "::notice::Queue file $QUEUE_FILE is empty — nothing to ingest."
        if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
            echo "already_exists=true" >> "$GITHUB_OUTPUT"
        fi
        exit 0
    fi
fi

# 2. Validate URL
if [[ -z "$TARGET_URL" ]]; then
    echo "::error::No URL found in input or queue file!"
    exit 1
fi

echo "Processing URL: $TARGET_URL"

# 3. Detect Platform
if echo "$TARGET_URL" | grep -qi "twitter.com\|x.com"; then
    echo "Platform detected: Twitter/X Spaces"
elif echo "$TARGET_URL" | grep -qi "youtube.com\|youtu.be"; then
    echo "Platform detected: YouTube"
elif echo "$TARGET_URL" | grep -qi "clubhouse.com"; then
    echo "Platform detected: Clubhouse"
elif echo "$TARGET_URL" | grep -qi "linkedin.com"; then
    echo "Platform detected: LinkedIn Audio"
else
    echo "Platform: Generic URL (yt-dlp will attempt download)"
fi

# 4. Duplicate & Quarantine Detection
echo "--- Duplicate check ---"

# Optional Cookie Authentication Support
COOKIE_ARGS=()
if [[ -f "cookies.txt" ]]; then
    COOKIE_ARGS=(--cookies "cookies.txt")
elif [[ -n "${TWITTER_COOKIES:-}" ]]; then
    COOKIE_TMP=$(mktemp)
    echo "$TWITTER_COOKIES" > "$COOKIE_TMP"
    COOKIE_ARGS=(--cookies "$COOKIE_TMP")
elif [[ -n "${COOKIES_DATA:-}" ]]; then
    COOKIE_TMP=$(mktemp)
    echo "$COOKIES_DATA" > "$COOKIE_TMP"
    COOKIE_ARGS=(--cookies "$COOKIE_TMP")
fi

SPACE_ID=$(yt-dlp "${COOKIE_ARGS[@]}" --get-id "$TARGET_URL" 2>/dev/null | head -n 1 | tr -d '[:space:]' || echo "")
# Fallback to URL regex if yt-dlp query fails (e.g. rate limit, access control denial)
if [[ -z "$SPACE_ID" ]]; then
    if [[ "$TARGET_URL" =~ (twitter.com|x.com)/i/spaces/([a-zA-Z0-9]{12,14}) ]]; then
        SPACE_ID="${BASH_REMATCH[2]}"
    elif [[ "$TARGET_URL" =~ (youtu.be/|watch?v=|shorts/)([a-zA-Z0-9_-]{11}) ]]; then
        SPACE_ID="${BASH_REMATCH[2]}"
    fi
fi
# Host handle (yt-dlp uploader_id), stored in the release body so the transcript list can show who hosted
HOST_HANDLE=$(yt-dlp "${COOKIE_ARGS[@]}" --print uploader_id --no-warnings "$TARGET_URL" 2>/dev/null | head -n 1 | tr -d '[:space:]' || echo "")

if [[ -n "$SPACE_ID" ]]; then
    echo "Source ID: $SPACE_ID"

    # Fast-check 0: Check config/quarantined_spaces.json
    if [[ -f "config/quarantined_spaces.json" ]]; then
        QUARANTINE_REASON=$(python3 -c "
import json, sys
sid = sys.argv[1]
try:
    with open('config/quarantined_spaces.json', 'r', encoding='utf-8') as f:
        data = json.load(f)
    items = data.get('quarantined_spaces', []) if isinstance(data, dict) else data
    match = next((item for item in items if item.get('space_id') == sid), None)
    if match:
        print(match.get('reason', 'Quarantined space'))
except Exception:
    pass
" "$SPACE_ID" 2>/dev/null || echo "")

        if [[ -n "$QUARANTINE_REASON" ]]; then
            echo "::warning::Source $SPACE_ID is quarantined ($QUARANTINE_REASON) — skipping ingest."
            if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
                echo "already_exists=true" >> "$GITHUB_OUTPUT"
                echo "space_id=$SPACE_ID" >> "$GITHUB_OUTPUT"
                echo "quarantined=true" >> "$GITHUB_OUTPUT"
            fi
            exit 0
        fi
    fi

    if [[ -n "${GITHUB_TOKEN:-}" && -n "${GITHUB_REPOSITORY:-}" ]]; then
        ALREADY_EXISTS=$(SPACE_ID="$SPACE_ID" GH_TOKEN="$GITHUB_TOKEN" REPO="$GITHUB_REPOSITORY" \
            python3 - <<'PYEOF'
import os, urllib.request, json
token = os.environ.get("GH_TOKEN", "")
repo  = os.environ.get("REPO", "")
sid   = os.environ.get("SPACE_ID", "")
if not (token and repo and sid):
    print("no"); exit()
found = False
page = 1
while True:
    req = urllib.request.Request(
        f"https://api.github.com/repos/{repo}/releases?per_page=100&page={page}"
    )
    req.add_header("Authorization", f"token {token}")
    req.add_header("Accept", "application/vnd.github.v3+json")
    try:
        with urllib.request.urlopen(req) as r:
            releases = json.loads(r.read())
    except Exception:
        break
    if not releases:
        break
    if any(f"SOURCE_ID::{sid}" in (rel.get("body") or "") for rel in releases):
        found = True
        break
    if len(releases) < 100:
        break
    page += 1
print("yes" if found else "no")
PYEOF
        )
        if [[ "$ALREADY_EXISTS" == "yes" ]]; then
            echo "::warning::Source $SPACE_ID is already in GitHub Releases — skipping to avoid duplicate."
            if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
                echo "already_exists=true" >> "$GITHUB_OUTPUT"
                echo "space_id=$SPACE_ID" >> "$GITHUB_OUTPUT"
            fi
            exit 0
        fi
        echo "No duplicate found — proceeding with download."
    else
        echo "::notice::No GitHub context — skipping duplicate check."
    fi
else
    echo "::notice::Could not extract source ID — skipping duplicate check."
fi
echo "--- End duplicate check ---"

# 5. Live Broadcast Check
RECORD_LIVE="${RECORD_LIVE:-false}"
echo "Checking live stream status..."
LIVE_STATUS=$(yt-dlp "${COOKIE_ARGS[@]}" --print live_status --no-warnings "$TARGET_URL" 2>/dev/null | tail -n 1 | tr -d '[:space:]' || echo "unknown")
echo "Live status: $LIVE_STATUS (RECORD_LIVE=$RECORD_LIVE)"

if [[ "$LIVE_STATUS" == "is_live" && "$RECORD_LIVE" != "true" ]]; then
    echo "::warning::Space is currently broadcasting live. Automated live ingestion is disabled."
    echo "::notice::To record an in-progress Space, trigger this workflow manually with 'Record Live Stream' enabled."
    if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
        echo "already_exists=true" >> "$GITHUB_OUTPUT"
        echo "space_id=${SPACE_ID:-}" >> "$GITHUB_OUTPUT"
    fi
    exit 0
fi

if [[ "$LIVE_STATUS" == "is_upcoming" && "$RECORD_LIVE" != "true" ]]; then
    echo "::warning::Space is scheduled/upcoming. Ingestion deferred until broadcast completes."
    if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
        echo "already_exists=true" >> "$GITHUB_OUTPUT"
        echo "space_id=${SPACE_ID:-}" >> "$GITHUB_OUTPUT"
    fi
    exit 0
fi

if [[ "$LIVE_STATUS" == "is_live" && "$RECORD_LIVE" == "true" ]]; then
    echo "🔴 Manual live capture requested: proceeding to record live broadcast."
fi

# 6. Prepare Work Directory & Download
mkdir -p "$WORK_DIR"
echo "Starting download..."
DOWNLOAD_LOG=$(mktemp)
set +e
yt-dlp \
    "${COOKIE_ARGS[@]}" \
    --retries 5 \
    --fragment-retries 5 \
    --no-playlist \
    --restrict-filenames \
    --extract-audio \
    --audio-format m4a \
    --audio-quality 0 \
    --postprocessor-args "ExtractAudio:-movflags +faststart" \
    --embed-metadata \
    --embed-thumbnail \
    --output "$WORK_DIR/%(release_date,upload_date)s_%(id)s_%(title)s.%(ext)s" \
    "$TARGET_URL" 2>&1 | tee "$DOWNLOAD_LOG"
YTDLP_STATUS=${PIPESTATUS[0]}
set -e

# 7. Verify Output & Auto-Quarantine Permanent Errors
MP3_FILE=$(find "$WORK_DIR" \( -name "*.m4a" -o -name "*.mp3" \) 2>/dev/null | head -n 1 || echo "")
if [[ -z "$MP3_FILE" || "$YTDLP_STATUS" -ne 0 ]]; then
    DL_ERROR=$(grep -i "ERROR:" "$DOWNLOAD_LOG" 2>/dev/null | head -n 2 | tr '\n' ' ' || echo "Unknown download error")
    rm -f "$DOWNLOAD_LOG"

    # Detect permanently unavailable / access-restricted / deleted audio
    IS_PERMANENT=false
    if echo "$DL_ERROR" | grep -qi "Denied by access control\|replay is disabled\|not found\|no longer available\|Private video"; then
        IS_PERMANENT=true
    fi

    if [[ "$IS_PERMANENT" == "true" ]]; then
        CLEAN_ERR=$(echo "$DL_ERROR" | sed -E 's/.*ERROR: *(\[[^\]]+\])? *//' | cut -c1-120)
        echo "::warning::Space $SPACE_ID is permanently unavailable: $CLEAN_ERR. Adding to quarantine."

        if [[ -n "$SPACE_ID" && -f "config/quarantined_spaces.json" ]]; then
            python3 -c "
import json, sys
from datetime import datetime, timezone
sid = sys.argv[1]
url = sys.argv[2]
reason = sys.argv[3]
try:
    with open('config/quarantined_spaces.json', 'r', encoding='utf-8') as f:
        data = json.load(f)
    items = data.get('quarantined_spaces', []) if isinstance(data, dict) else data
    if not any(item.get('space_id') == sid for item in items):
        items.append({
            'space_id': sid,
            'url': url,
            'reason': reason,
            'quarantined_at': datetime.now(timezone.utc).isoformat(),
            'permanent': True
        })
        with open('config/quarantined_spaces.json', 'w', encoding='utf-8') as f:
            json.dump({'quarantined_spaces': items}, f, indent=2, ensure_ascii=False)
except Exception:
    pass
" "$SPACE_ID" "$TARGET_URL" "$CLEAN_ERR"
            if [[ -n "${GITHUB_TOKEN:-}" && -n "${GITHUB_REPOSITORY:-}" ]]; then
                git config user.name "github-actions[bot]" 2>/dev/null || true
                git config user.email "github-actions[bot]@users.noreply.github.com" 2>/dev/null || true
                git add config/quarantined_spaces.json 2>/dev/null || true
                git commit -m "chore(dlq): auto-quarantine dead space $SPACE_ID [skip ci]" 2>/dev/null || true
                git push 2>/dev/null || true
            fi
        fi

        if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
            echo "already_exists=true" >> "$GITHUB_OUTPUT"
            echo "space_id=$SPACE_ID" >> "$GITHUB_OUTPUT"
            echo "quarantined=true" >> "$GITHUB_OUTPUT"
        fi
        exit 0
    fi

    echo "::error::Download failed and no audio file was generated: $DL_ERROR"
    exit 1
fi
rm -f "$DOWNLOAD_LOG"
echo "Successfully created: $MP3_FILE"

# 8. Extract Metadata
BASENAME=$(basename "$MP3_FILE")
BASENAME="${BASENAME%.*}"
EPISODE_DATE="${BASENAME:0:8}"
if [[ -n "$SPACE_ID" ]]; then
    RELEASE_TAG="${BASENAME:0:8}_$SPACE_ID"
    DATE_ID_PREFIX="${BASENAME:0:9}${SPACE_ID}_"
    SPACE_TITLE="${BASENAME#$DATE_ID_PREFIX}"
else
    RELEASE_TAG="${BASENAME:0:8}_$(date +%s%N | cut -c1-13)"
    SPACE_TITLE="${BASENAME:9}"
fi
if [[ -z "$SPACE_TITLE" ]] || [[ "$SPACE_TITLE" == "$BASENAME" ]]; then
    SPACE_TITLE="$BASENAME"
fi
# Strip carriage returns and collapse multiple spaces into clean single line
SPACE_TITLE=$(echo "$SPACE_TITLE" | tr -d '
' | tr '
' ' ' | sed 's/[[:space:]]+/ /g' | sed 's/^ //;s/ $//')

# 9. Set GitHub Output Variables with Delimiter Guard
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    DELIM="EOF_$(date +%s%N)"
    {
        echo "mp3_path=$MP3_FILE"
        echo "release_tag=$RELEASE_TAG"
        echo "space_title<<$DELIM"
        echo "$SPACE_TITLE"
        echo "$DELIM"
        echo "space_id=$SPACE_ID"
        echo "host_handle=${HOST_HANDLE:-}"
        echo "episode_date=$EPISODE_DATE"
        echo "already_exists=false"
    } >> "$GITHUB_OUTPUT"
fi

echo "Done."
