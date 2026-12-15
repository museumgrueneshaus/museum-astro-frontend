#!/bin/bash
# Downloads the latest frontend build from GitHub Releases and deploys it to nginx.
# Skips the update if the installed version already matches the latest release.

set -e

GITHUB_API="https://api.github.com/repos/museumgrueneshaus/museum-astro-frontend/releases/latest"
DEPLOY_DIR="/var/www/museum"
VERSION_FILE="/etc/museum-kiosk/current-version"
TMP_DIR=$(mktemp -d)
LOG_PREFIX="[sync-build]"

log()  { echo "$LOG_PREFIX $*"; }
error() { echo "$LOG_PREFIX ERROR: $*" >&2; }

cleanup() { rm -rf "$TMP_DIR"; }
trap cleanup EXIT

KIOSK_USER="museumgh"
KIOSK_UID=$(id -u "$KIOSK_USER" 2>/dev/null || echo "1000")

restart_chromium() {
    if XDG_RUNTIME_DIR="/run/user/$KIOSK_UID" sudo -u "$KIOSK_USER" systemctl --user is-active --quiet chromium-kiosk.service 2>/dev/null; then
        log "Restarting chromium-kiosk service..."
        XDG_RUNTIME_DIR="/run/user/$KIOSK_UID" sudo -u "$KIOSK_USER" systemctl --user restart chromium-kiosk.service || true
    fi
}

# Ensures videos are verified at least once per boot (catches boot-time Wi-Fi races
# and script updates without waiting for the 02:00 cron) and nudges tailscaled once
# per boot if internet works (GitHub reachable) but Tailscale is still offline.
ensure_runtime_health() {
    local FORCE_VIDEO_SYNC="${1:-0}"
    local CHROMIUM_ALREADY_RESTARTED="${2:-0}"

    if [ -x /usr/local/bin/sync-videos.sh ]; then
        if [ "$FORCE_VIDEO_SYNC" = "1" ] || [ ! -f /run/museum-videos-synced ]; then
            local BEFORE AFTER
            BEFORE=$(ls -la "$DEPLOY_DIR/videos" 2>/dev/null || true)
            log "Running video sync..."
            if /usr/local/bin/sync-videos.sh; then
                touch /run/museum-videos-synced 2>/dev/null || true
                AFTER=$(ls -la "$DEPLOY_DIR/videos" 2>/dev/null || true)
                if [ "$BEFORE" != "$AFTER" ] && [ "$CHROMIUM_ALREADY_RESTARTED" != "1" ]; then
                    log "Videos changed — restarting Chromium..."
                    restart_chromium
                fi
            else
                log "Video sync failed (will retry on next run)"
            fi
        fi
    fi

    if command -v tailscale >/dev/null 2>&1; then
        local TS_JSON TS_STATE TS_ONLINE
        TS_JSON=$(tailscale status --json 2>/dev/null || true)
        TS_STATE=$(echo "$TS_JSON" | jq -r '.BackendState // empty' 2>/dev/null || true)
        TS_ONLINE=$(echo "$TS_JSON" | jq -r '.Self.Online // false' 2>/dev/null || echo "false")
        if [ "$TS_STATE" != "Running" ] || [ "$TS_ONLINE" != "true" ]; then
            local SANITY_TOKEN_FILE="/etc/museum-kiosk/sanity-token"
            local TS_AUTHKEY=""
            if [ -f "$SANITY_TOKEN_FILE" ]; then
                local SANITY_TOKEN
                SANITY_TOKEN=$(tr -d '[:space:]' < "$SANITY_TOKEN_FILE")
                if [ -n "$SANITY_TOKEN" ]; then
                    TS_AUTHKEY=$(curl -sf --max-time 15 \
                        -H "Authorization: Bearer $SANITY_TOKEN" \
                        'https://832k5je1.api.sanity.io/v2024-01-01/data/query/production?query=*%5B_id%3D%3D%22drafts.tailscale-reauth%22%5D%5B0%5D.authKey' \
                        | jq -r '.result // empty' 2>/dev/null || true)
                fi
            fi

            if [ -n "$TS_AUTHKEY" ]; then
                local KEY_HASH
                KEY_HASH=$(printf '%s' "$TS_AUTHKEY" | sha256sum | awk '{print $1}')
                if [ "$(cat /run/museum-tailscale-auth-tried 2>/dev/null || true)" != "$KEY_HASH" ]; then
                    log "Tailscale offline (state=${TS_STATE:-unknown}, online=${TS_ONLINE}) — re-authenticating via private draft..."
                    systemctl start tailscaled 2>/dev/null || true
                    local TS_ERR
                    if TS_ERR=$(tailscale up --authkey="$TS_AUTHKEY" --ssh --force-reauth --reset --timeout=30s 2>&1); then
                        log "Tailscale re-authenticated successfully."
                    else
                        log "Tailscale re-auth failed: $TS_ERR"
                    fi
                    echo "$KEY_HASH" > /run/museum-tailscale-auth-tried 2>/dev/null || true
                fi
            elif [ ! -f /run/museum-tailscale-nudged ]; then
                log "Tailscale offline (state=${TS_STATE:-unknown}, online=${TS_ONLINE}) — restarting tailscaled..."
                systemctl restart tailscaled 2>/dev/null || true
                tailscale up --timeout=15s >/dev/null 2>&1 || true
                touch /run/museum-tailscale-nudged 2>/dev/null || true
            fi
        fi
    fi
}

# Fetch latest release metadata
log "Checking GitHub for latest release..."
HTTP_CODE=$(curl -s -o "$TMP_DIR/release.json" -w "%{http_code}" --max-time 30 "$GITHUB_API") || HTTP_CODE="000"

if [ "$HTTP_CODE" = "000" ]; then
    # Network unreachable
    if [ -f "$VERSION_FILE" ] || [ -f "$DEPLOY_DIR/index.html" ]; then
        log "GitHub not reachable — using existing build ($(cat "$VERSION_FILE" 2>/dev/null || echo 'unknown'))"
        exit 0
    fi
    error "GitHub not reachable and no existing build found"
    exit 1
elif [ "$HTTP_CODE" = "404" ]; then
    # Repo or releases not found yet
    log "No GitHub releases found yet — skipping build sync"
    exit 0
elif [ "$HTTP_CODE" != "200" ]; then
    log "GitHub API returned HTTP $HTTP_CODE — skipping build sync"
    exit 0
fi

RELEASE_JSON=$(cat "$TMP_DIR/release.json")

LATEST_TAG=$(echo "$RELEASE_JSON" | jq -r '.tag_name')
ASSET_URL=$(echo "$RELEASE_JSON" | jq -r '.assets[] | select(.name | endswith(".zip")) | .browser_download_url' | head -1)

if [ -z "$LATEST_TAG" ] || [ "$LATEST_TAG" = "null" ]; then
    error "Could not determine latest release tag"
    exit 1
fi

if [ -z "$ASSET_URL" ] || [ "$ASSET_URL" = "null" ]; then
    error "No .zip asset found in release $LATEST_TAG"
    exit 1
fi

# Compare with installed version
CURRENT_VERSION=""
if [ -f "$VERSION_FILE" ]; then
    CURRENT_VERSION=$(cat "$VERSION_FILE")
fi

if [ "$CURRENT_VERSION" = "$LATEST_TAG" ]; then
    log "Already on latest version: $LATEST_TAG."
    ensure_runtime_health 0 0
    exit 0
fi

log "New version available: $LATEST_TAG (current: ${CURRENT_VERSION:-none})"

# Download the release zip
ZIP_PATH="$TMP_DIR/build.zip"
log "Downloading build artifact..."
wget -q --timeout=120 --tries=3 -O "$ZIP_PATH" "$ASSET_URL" || {
    error "Failed to download build artifact from $ASSET_URL"
    exit 1
}

# Deploy: extract into a staging directory, then swap
STAGE_DIR="$TMP_DIR/stage"
mkdir -p "$STAGE_DIR"
unzip -q "$ZIP_PATH" -d "$STAGE_DIR" || {
    error "Failed to extract build zip"
    exit 1
}

# Preserve the videos directory across deployments
mkdir -p "$DEPLOY_DIR/videos"

log "Deploying to $DEPLOY_DIR..."
# Copy everything except videos (persistent) and pi-setup (system scripts, not web content)
rsync -a --delete --exclude='/videos/' --exclude='/pi-setup/' --exclude='kiosk-content.json' "$STAGE_DIR/" "$DEPLOY_DIR/" || {
    error "rsync deploy failed"
    exit 1
}

# ── Self-update: install pi scripts shipped with the build ──────────────────
# Allows fixing every Pi via `git push` — no SSH needed.
SCRIPTS_SRC="$STAGE_DIR/pi-setup"
if [ -d "$SCRIPTS_SRC" ]; then
    for s in sync-content.sh sync-videos.sh heartbeat.sh; do
        if [ -f "$SCRIPTS_SRC/$s" ] && ! cmp -s "$SCRIPTS_SRC/$s" "/usr/local/bin/$s"; then
            install -m 755 "$SCRIPTS_SRC/$s" "/usr/local/bin/$s"
            log "Updated script: $s"
        fi
    done

    # User services (e.g. new chromium flags, wayvnc remote desktop)
    UNITS_CHANGED=0
    USER_UNIT_DIR="/home/$KIOSK_USER/.config/systemd/user"
    for u in chromium-kiosk.service wayvnc.service; do
        UNIT_SRC="$SCRIPTS_SRC/$u"
        UNIT_DST="$USER_UNIT_DIR/$u"
        if [ -f "$UNIT_SRC" ] && [ -d "$USER_UNIT_DIR" ] && ! cmp -s "$UNIT_SRC" "$UNIT_DST"; then
            install -o "$KIOSK_USER" -g "$KIOSK_USER" -m 644 "$UNIT_SRC" "$UNIT_DST"
            UNITS_CHANGED=1
            log "Updated unit: $u"
        fi
    done
    if [ "$UNITS_CHANGED" = "1" ]; then
        XDG_RUNTIME_DIR="/run/user/$KIOSK_UID" sudo -u "$KIOSK_USER" \
            systemctl --user daemon-reload 2>/dev/null || true
    fi

    # labwc autostart (starts the user services)
    AUTO_SRC="$SCRIPTS_SRC/labwc-autostart"
    AUTO_DST="/home/$KIOSK_USER/.config/labwc/autostart"
    if [ -f "$AUTO_SRC" ] && [ -d "$(dirname "$AUTO_DST")" ] && ! cmp -s "$AUTO_SRC" "$AUTO_DST"; then
        install -o "$KIOSK_USER" -g "$KIOSK_USER" -m 644 "$AUTO_SRC" "$AUTO_DST"
        log "Updated: labwc autostart"
    fi

    # Update self LAST, atomically via mv (running script keeps its old inode;
    # the new version takes effect on the next run)
    if [ -f "$SCRIPTS_SRC/sync-build.sh" ] && ! cmp -s "$SCRIPTS_SRC/sync-build.sh" "/usr/local/bin/sync-build.sh"; then
        install -m 755 "$SCRIPTS_SRC/sync-build.sh" "/usr/local/bin/.sync-build.sh.new"
        mv -f "/usr/local/bin/.sync-build.sh.new" "/usr/local/bin/sync-build.sh"
        log "Updated script: sync-build.sh (active on next run)"
    fi
fi

# Record the new version
echo "$LATEST_TAG" > "$VERSION_FILE"
log "Deployed version: $LATEST_TAG"

# Verify videos (picks up script updates immediately) and check Tailscale health
ensure_runtime_health 1 1

# Restart Chromium so it picks up the new build and any repaired videos
restart_chromium

log "Update complete."
