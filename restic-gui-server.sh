#!/bin/bash
# Formatting:
#   Terminal:
#       shfmt -w -i 4 -sr -fn "restic-gui-server.sh"

# ── Configuration ─────────────────────────────────────────
PORT=8181

# ── Parse command-line options (server mode only) ─────────
# Skip getopts when called by socat with --handle.
if [ "$1" != "--handle" ]; then
    while getopts ":p:" opt; do
        case $opt in
        p)
            if ! [[ "$OPTARG" =~ ^[0-9]+$ ]] || [ "$OPTARG" -lt 1 ] || [ "$OPTARG" -gt 65535 ]; then
                echo "ERROR: Invalid port: '$OPTARG' (must be 1–65535)." >&2
                exit 1
            fi
            PORT="$OPTARG"
            ;;
        *)
            echo "Usage: $0 [-p <port>]" >&2
            exit 1
            ;;
        esac
    done
    unset opt
fi
CURRENT_USER="${SUDO_USER:-$USER}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HTML_FILE="${SCRIPT_DIR}/restic-gui.html"
LOG_FILE="${SCRIPT_DIR}/restic-gui.log"
TMPDIR_PRIVATE="/tmp/restic-gui-${CURRENT_USER}-${PORT}"
mkdir -p "$TMPDIR_PRIVATE" && chmod 700 "$TMPDIR_PRIVATE"
PROGRESS_FILE="${TMPDIR_PRIVATE}/backup-progress.txt"
RESTORE_PROGRESS_FILE="${TMPDIR_PRIVATE}/restore-progress.txt"
CMD_FILE="${TMPDIR_PRIVATE}/last-command.txt"
PING_FILE="${TMPDIR_PRIVATE}/ping.txt"
CONFIG_FILE="${SCRIPT_DIR}/restic-gui-server.conf"
INCLUDES_FILE="${SCRIPT_DIR}/restic-gui-includes.txt"
EXCLUDES_FILE="${SCRIPT_DIR}/restic-gui-excludes.txt"

export PORT SCRIPT_DIR HTML_FILE LOG_FILE PROGRESS_FILE RESTORE_PROGRESS_FILE CMD_FILE CONFIG_FILE INCLUDES_FILE EXCLUDES_FILE CURRENT_USER PING_FILE

# ──────────────────────────────────────────────────────────

# ── Prerequisites (server-start only, not per-connection) ─
if [ "$1" != "--handle" ]; then
    if ! command -v socat &> /dev/null; then
        echo "ERROR: socat not installed."
        echo "Install with: sudo apt install socat"
        exit 1
    fi

    if ! command -v restic &> /dev/null; then
        echo "ERROR: restic not installed."
        echo "Install with: sudo apt install restic"
        exit 1
    fi

    if ! command -v mount.cifs &> /dev/null; then
        echo "ERROR: cifs-utils not installed."
        echo "Install with: sudo apt install cifs-utils"
        exit 1
    fi

    if ! command -v rsync &> /dev/null; then
        echo "ERROR: rsync not installed."
        echo "Install with: sudo apt install rsync"
        exit 1
    fi
fi

# ──────────────────────────────────────────────────────────
log()
{
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >> "$LOG_FILE"
}

record_cmd()
{
    printf '%s' "$*" > "$CMD_FILE"
}

# Build the full three-step command sequence shown in the command bar.
# Requires SMB_SHARE, MOUNTPOINT, CREDENTIALS_FILE, SMB_VERSION to be set (via load_conf).
build_full_cmd()
{
    local restic_cmd="$1"
    local mount_opts="credentials=${CREDENTIALS_FILE},iocharset=utf8,uid=root,gid=root"
    [ -n "$SMB_VERSION" ] && mount_opts+=",vers=${SMB_VERSION}"
    printf 'sudo mount.cifs "%s" "%s" -o %s\nRESTIC_PASSWORD=*** %s\nsudo umount "%s"' \
        "$SMB_SHARE" "$MOUNTPOINT" "$mount_opts" "$restic_cmd" "$MOUNTPOINT"
}

url_decode()
{
    python3 -c "import sys, urllib.parse; print(urllib.parse.unquote_plus(sys.argv[1]), end='')" "$1"
}

parse_post_body()
{
    local body="$1"
    local key="$2"
    local value
    value=$(printf '%s\n' "$body" | tr '&' '\n' | grep "^${key}=" | head -1 | cut -d= -f2-)
    url_decode "$value"
}

send_response()
{
    local status="$1"
    local content_type="$2"
    local body="$3"
    local length
    length=$(printf '%s' "$body" | wc -c)
    printf "HTTP/1.1 %s\r\nContent-Type: %s\r\nAccess-Control-Allow-Origin: http://localhost:%s\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s" \
        "$status" "$content_type" "$PORT" "$length" "$body"
}

send_json()
{
    send_response "200 OK" "application/json" "$1"
}

send_html_file()
{
    if [ -f "$HTML_FILE" ]; then
        local content
        content=$(cat "$HTML_FILE")
        send_response "200 OK" "text/html; charset=utf-8" "$content"
    else
        send_response "404 Not Found" "text/plain" "HTML file not found: $HTML_FILE"
    fi
}

msudo()
{
    # Run sudo: with password (SUDO_PW) or non-interactively (-n)
    if [ -n "$SUDO_PW" ]; then
        sudo -S -p "" "$@" <<< "$SUDO_PW"
    else
        sudo -n "$@"
    fi
}

msudo_e()
{
    # Like msudo but with -E (preserve environment variables, e.g. RESTIC_PASSWORD)
    if [ -n "$SUDO_PW" ]; then
        sudo -S -E -p "" "$@" <<< "$SUDO_PW"
    else
        sudo -n -E "$@"
    fi
}

mount_smb()
{
    local mountpoint="$1"
    local smb_share="$2"
    local credentials="$3"
    local out

    if ! out=$(msudo mkdir -p "$mountpoint" 2>&1); then
        echo "mkdir failed: $out"
        return 1
    fi

    if mountpoint -q "$mountpoint"; then
        return 0
    fi

    local base_opts="credentials=${credentials},iocharset=utf8,uid=root,gid=root"
    local rc

    # If a specific version is configured, use it directly.
    if [ -n "$SMB_VERSION" ]; then
        out=$(msudo mount.cifs "$smb_share" "$mountpoint" \
            -o "${base_opts},vers=${SMB_VERSION}" 2>&1)
        rc=$?
        [ $rc -ne 0 ] && echo "$out"
        return $rc
    fi

    # Auto-detect: try common SMB versions in order.
    local vers
    for vers in "" "3.0" "2.1" "2.0" "1.0"; do
        local opts="$base_opts"
        [ -n "$vers" ] && opts="${opts},vers=${vers}"
        out=$(msudo mount.cifs "$smb_share" "$mountpoint" -o "$opts" 2>&1)
        rc=$?
        if [ $rc -eq 0 ]; then
            return 0
        fi
        # Stop early if the share is already mounted (not a version issue)
        echo "$out" | grep -q "already mounted" && {
            echo "$out"
            return $rc
        }
    done
    unset vers
    echo "$out"
    return $rc
}

umount_smb()
{
    local mountpoint="$1"
    if mountpoint -q "$mountpoint"; then
        msudo umount "$mountpoint" 2>&1
    fi
}

escape_json()
{
    printf '%s' "$1" | python3 -c "import json,sys; print(json.dumps(sys.stdin.read())[1:-1], end='')"
}

load_conf()
{
    [ -f "$CONFIG_FILE" ] || return
    _read_conf()
    {
        # sed strip is kept for compatibility with old configs that used "..." quoting.
        grep -m1 "^$1=" "$CONFIG_FILE" 2> /dev/null | cut -d= -f2- | sed 's/^"\(.*\)"$/\1/'
    }
    SMB_SHARE=$(_read_conf SMB_SHARE)
    MOUNTPOINT=$(_read_conf MOUNTPOINT)
    CREDENTIALS_FILE=$(_read_conf CREDENTIALS_FILE)
    REPO_PATH=$(_read_conf REPO_PATH)
    SMB_VERSION=$(_read_conf SMB_VERSION)
}

valid_snapshot_id()
{
    # Allowed: hex IDs (4-64 chars) or "latest"
    [[ "$1" =~ ^([0-9a-f]{4,64}|latest)$ ]]
}

valid_target_path()
{
    # Must be absolute, no ".." components, at least 3 levels deep (e.g. /home/user/dir).
    # Blocks accidental rm -rf on system roots like /home, /etc, /var.
    local p="$1"
    [[ "$p" == /* ]] || return 1
    [[ "$p" == *".."* ]] && return 1
    local depth
    depth=$(printf '%s' "$p" | tr -cd '/' | wc -c)
    [ "$depth" -ge 3 ]
}

restic_version_ge()
{
    # Returns 0 (true) if installed restic version >= major.minor passed as $1.$2
    local required_major="$1" required_minor="$2"
    local ver
    ver=$(restic version 2> /dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
    local maj min
    maj=$(printf '%s\n' "$ver" | cut -d. -f1)
    min=$(printf '%s\n' "$ver" | cut -d. -f2)
    [ "${maj:-0}" -gt "$required_major" ] ||
        {
            [ "${maj:-0}" -eq "$required_major" ] && [ "${min:-0}" -ge "$required_minor" ]
        }
}

# ── API handler functions ──────────────────────────────────
# All handlers access $body and $SUDO_PW via bash dynamic scoping
# (set without 'local' in handle_request).
api_index()
{
    send_html_file
}

api_config_load()
{
    local includes="" excludes=""
    [ -f "$INCLUDES_FILE" ] && includes=$(cat "$INCLUDES_FILE")
    [ -f "$EXCLUDES_FILE" ] && excludes=$(cat "$EXCLUDES_FILE")
    load_conf

    # Default credentials file path if not configured
    local homedir
    homedir=$(getent passwd "$CURRENT_USER" | cut -d: -f6)
    [ -z "$CREDENTIALS_FILE" ] && CREDENTIALS_FILE="${homedir}/.smbcredentials"

    # Read existing credentials file if present
    local smb_user="" smb_password=""
    if [ -f "$CREDENTIALS_FILE" ]; then
        smb_user=$(grep -m1 '^username=' "$CREDENTIALS_FILE" | cut -d= -f2-)
        smb_password=$(grep -m1 '^password=' "$CREDENTIALS_FILE" | cut -d= -f2-)
    fi

    local inc_esc exc_esc user_esc pw_esc share_esc mp_esc cred_esc repo_esc ver_esc
    inc_esc=$(escape_json "$includes")
    exc_esc=$(escape_json "$excludes")
    user_esc=$(escape_json "$smb_user")
    pw_esc=$(escape_json "$smb_password")
    share_esc=$(escape_json "$SMB_SHARE")
    mp_esc=$(escape_json "$MOUNTPOINT")
    cred_esc=$(escape_json "$CREDENTIALS_FILE")
    repo_esc=$(escape_json "$REPO_PATH")
    ver_esc=$(escape_json "$SMB_VERSION")

    send_json "{\"includes\":\"${inc_esc}\",\"excludes\":\"${exc_esc}\",\"smb_share\":\"${share_esc}\",\"mountpoint\":\"${mp_esc}\",\"credentials\":\"${cred_esc}\",\"repo_path\":\"${repo_esc}\",\"smb_user\":\"${user_esc}\",\"smb_password\":\"${pw_esc}\",\"smb_version\":\"${ver_esc}\"}"
}

api_config_save()
{
    local includes excludes smb_share mountpoint credentials repo_path smb_user smb_password smb_version
    includes=$(parse_post_body "$body" "includes")
    excludes=$(parse_post_body "$body" "excludes")
    smb_share=$(parse_post_body "$body" "smb_share")
    mountpoint=$(parse_post_body "$body" "mountpoint")
    credentials=$(parse_post_body "$body" "credentials")
    repo_path=$(parse_post_body "$body" "repo_path")
    smb_user=$(parse_post_body "$body" "smb_user")
    smb_password=$(parse_post_body "$body" "smb_password")
    smb_version=$(parse_post_body "$body" "smb_version")
    case "$smb_version" in
    "" | "1.0" | "2.0" | "2.1" | "3.0") ;;
    *)
        send_json "{\"ok\":false,\"msg\":\"Invalid SMB version: '${smb_version}'. Allowed: 1.0, 2.0, 2.1, 3.0 or empty.\"}"
        return
        ;;
    esac

    # Default credentials file path
    if [ -z "$credentials" ]; then
        local homedir
        homedir=$(getent passwd "$CURRENT_USER" | cut -d: -f6)
        credentials="${homedir}/.smbcredentials"
    fi

    # Write credentials file if username or password provided.
    # Written directly as the current user (no sudo needed for ~/.smbcredentials).
    # For system paths like /etc/restic/ sudo is used as fallback.
    if [ -n "$smb_user" ] || [ -n "$smb_password" ]; then
        local cred_dir
        cred_dir=$(dirname "$credentials")
        mkdir -p "$cred_dir" 2> /dev/null || msudo mkdir -p "$cred_dir" 2> /dev/null
        if ! printf 'username=%s\npassword=%s\n' "$smb_user" "$smb_password" \
            > "$credentials" 2> /dev/null; then
            # Fallback: target may be in a system directory requiring sudo.
            # Write to a temp file first to avoid stdin conflict with sudo -S.
            local tmp err
            tmp=$(mktemp)
            printf 'username=%s\npassword=%s\n' "$smb_user" "$smb_password" > "$tmp"
            if ! err=$(msudo cp "$tmp" "$credentials" 2>&1); then
                rm -f "$tmp"
                send_json "{\"ok\":false,\"msg\":\"Error saving credentials file: $(escape_json "$err")\"}"
                return
            fi
            rm -f "$tmp"
            msudo chmod 600 "$credentials"
        else
            chmod 600 "$credentials"
        fi
    fi

    # Write includes, excludes and config via temp files to avoid
    # stdin conflict between pipe content and sudo -S password (<<<).
    local tmp_inc tmp_exc tmp_cfg
    tmp_inc=$(mktemp)
    tmp_exc=$(mktemp)
    tmp_cfg=$(mktemp)
    printf "%s\n" "$includes" > "$tmp_inc"
    printf "%s\n" "$excludes" > "$tmp_exc"
    printf 'SMB_SHARE=%s\nMOUNTPOINT=%s\nCREDENTIALS_FILE=%s\nREPO_PATH=%s\nSMB_VERSION=%s\n' \
        "$smb_share" "$mountpoint" "$credentials" "$repo_path" "$smb_version" > "$tmp_cfg"

    err=$(msudo cp "$tmp_inc" "$INCLUDES_FILE" 2>&1)
    local rc=$?
    rm -f "$tmp_inc"
    [ $rc -ne 0 ] && {
        send_json "{\"ok\":false,\"msg\":\"Error saving includes: $(escape_json "$err")\"}"
        rm -f "$tmp_exc" "$tmp_cfg"
        return
    }

    err=$(msudo cp "$tmp_exc" "$EXCLUDES_FILE" 2>&1)
    rc=$?
    rm -f "$tmp_exc"
    [ $rc -ne 0 ] && {
        send_json "{\"ok\":false,\"msg\":\"Error saving excludes: $(escape_json "$err")\"}"
        rm -f "$tmp_cfg"
        return
    }

    err=$(msudo cp "$tmp_cfg" "$CONFIG_FILE" 2>&1)
    rc=$?
    rm -f "$tmp_cfg"
    [ $rc -ne 0 ] && {
        send_json "{\"ok\":false,\"msg\":\"Error saving configuration: $(escape_json "$err")\"}"
        return
    }

    send_json '{"ok":true,"msg":"Configuration saved."}'
}

api_backup_start()
{
    local password dry_run custom_tag
    password=$(parse_post_body "$body" "password")
    dry_run=$(parse_post_body "$body" "dry_run")
    custom_tag=$(parse_post_body "$body" "tag" | tr -d '\000-\037\177"' | cut -c1-128)

    if [ -n "$dry_run" ] && ! restic_version_ge 0 14; then
        local ver
        ver=$(restic version 2> /dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
        send_json "{\"ok\":false,\"msg\":\"Dry run requires restic >= 0.14.0 (installed: ${ver:-unknown}). Update with: sudo apt install restic or download from restic.net.\"}"
        return
    fi

    load_conf
    : > "$PROGRESS_FILE"

    (
        echo "STATUS:mount" >> "$PROGRESS_FILE"
        local mount_out
        if ! mount_out=$(mount_smb "$MOUNTPOINT" "$SMB_SHARE" "$CREDENTIALS_FILE" 2>&1); then
            echo "ERROR:SMB error: $mount_out" >> "$PROGRESS_FILE"
            exit 1
        fi
        echo "STATUS:running" >> "$PROGRESS_FILE"
        log "Backup gestartet"

        local dry_opt=()
        [ -n "$dry_run" ] && dry_opt=("--dry-run")

        local ts
        ts=$(date +'%Y-%m-%d_%H-%M-%S')
        local tag_opts=()
        tag_opts+=("--tag" "$ts")
        [ -n "$custom_tag" ] && tag_opts+=("--tag" "$custom_tag")
        local cmd_str="restic -r \"${MOUNTPOINT}/${REPO_PATH}\" backup --files-from \"$INCLUDES_FILE\" --exclude-file \"$EXCLUDES_FILE\" --tag \"$ts\""
        [ -n "$custom_tag" ] && cmd_str+=" --tag \"$custom_tag\""
        [ -n "$dry_run" ] && cmd_str+=" --dry-run"
        cmd_str+=" --json"
        local full_cmd
        full_cmd=$(build_full_cmd "$cmd_str")
        local cmd_line="${full_cmd//$'\n'/\\n}"
        echo "CMD:$cmd_line" >> "$PROGRESS_FILE"
        record_cmd "$full_cmd"

        RESTIC_PASSWORD="$password" msudo_e restic \
            -r "${MOUNTPOINT}/${REPO_PATH}" \
            backup \
            --files-from "$INCLUDES_FILE" \
            --exclude-file "$EXCLUDES_FILE" \
            "${tag_opts[@]}" \
            "${dry_opt[@]}" \
            --json 2>&1 | while IFS= read -r line; do
            echo "DATA:$line" >> "$PROGRESS_FILE"
        done

        if [ "${PIPESTATUS[0]}" -eq 0 ]; then
            echo "STATUS:done" >> "$PROGRESS_FILE"
            log "Backup abgeschlossen"
        else
            echo "STATUS:error" >> "$PROGRESS_FILE"
            log "Backup fehlgeschlagen"
        fi

        umount_smb "$MOUNTPOINT"
    ) &
    disown

    send_json '{"ok":true,"msg":"Backup started."}'
}

api_backup_progress()
{
    # Only send STATUS/ERROR/CMD lines + last DATA line to avoid
    # escape_json becoming slow as the progress file grows.
    local content=""
    if [ -f "$PROGRESS_FILE" ]; then
        local meta last_data
        meta=$(grep -E '^(STATUS:|ERROR:|CMD:)' "$PROGRESS_FILE")
        last_data=$(grep '^DATA:' "$PROGRESS_FILE" | tail -n 1)
        content="${meta}"$'\n'"${last_data}"
    fi
    local esc
    esc=$(escape_json "$content")
    send_json "{\"ok\":true,\"data\":\"${esc}\"}"
}

api_snapshots_list()
{
    local password
    password=$(parse_post_body "$body" "password")
    load_conf

    local mount_out
    if ! mount_out=$(mount_smb "$MOUNTPOINT" "$SMB_SHARE" "$CREDENTIALS_FILE" 2>&1); then
        send_json "{\"ok\":false,\"msg\":\"SMB error: $(escape_json "$mount_out")\"}"
        return
    fi

    record_cmd "$(build_full_cmd "restic -r \"${MOUNTPOINT}/${REPO_PATH}\" snapshots --json")"
    local result exit_code
    result=$(RESTIC_PASSWORD="$password" msudo_e restic \
        -r "${MOUNTPOINT}/${REPO_PATH}" snapshots --json 2>&1)
    exit_code=$?
    umount_smb "$MOUNTPOINT"

    if [ $exit_code -eq 0 ]; then
        send_json "{\"ok\":true,\"data\":${result}}"
    else
        send_json "{\"ok\":false,\"msg\":\"$(escape_json "$result")\"}"
    fi
}

api_snapshots_delete()
{
    local password snapshot_id
    password=$(parse_post_body "$body" "password")
    snapshot_id=$(parse_post_body "$body" "snapshot_id")
    if ! valid_snapshot_id "$snapshot_id"; then
        send_json "{\"ok\":false,\"msg\":\"Invalid snapshot ID.\"}"
        return
    fi
    load_conf

    local mount_out
    if ! mount_out=$(mount_smb "$MOUNTPOINT" "$SMB_SHARE" "$CREDENTIALS_FILE" 2>&1); then
        send_json "{\"ok\":false,\"msg\":\"SMB error: $(escape_json "$mount_out")\"}"
        return
    fi

    record_cmd "$(build_full_cmd "restic -r \"${MOUNTPOINT}/${REPO_PATH}\" forget \"$snapshot_id\" --prune")"
    local result exit_code
    result=$(RESTIC_PASSWORD="$password" msudo_e restic \
        -r "${MOUNTPOINT}/${REPO_PATH}" forget "$snapshot_id" --prune 2>&1)
    exit_code=$?
    umount_smb "$MOUNTPOINT"

    local esc
    esc=$(escape_json "$result")
    if [ $exit_code -eq 0 ]; then
        send_json "{\"ok\":true,\"msg\":\"${esc}\"}"
    else
        send_json "{\"ok\":false,\"msg\":\"${esc}\"}"
    fi
}

api_restore_start()
{
    local password snapshot_id target include_path clear_target
    password=$(parse_post_body "$body" "password")
    snapshot_id=$(parse_post_body "$body" "snapshot_id")
    target=$(parse_post_body "$body" "target")
    include_path=$(parse_post_body "$body" "include_path")
    clear_target=$(parse_post_body "$body" "clear_target")
    if ! valid_snapshot_id "$snapshot_id"; then
        send_json "{\"ok\":false,\"msg\":\"Invalid snapshot ID.\"}"
        return
    fi
    load_conf
    : > "$RESTORE_PROGRESS_FILE"

    (
        echo "STATUS:mount" >> "$RESTORE_PROGRESS_FILE"
        local mount_out
        if ! mount_out=$(mount_smb "$MOUNTPOINT" "$SMB_SHARE" "$CREDENTIALS_FILE" 2>&1); then
            echo "ERROR:SMB error: $mount_out" >> "$RESTORE_PROGRESS_FILE"
            exit 1
        fi

        if [ -n "$clear_target" ]; then
            if ! valid_target_path "$target"; then
                echo "ERROR:Unsafe target path (must be absolute, no '..', at least 3 levels deep): $target" >> "$RESTORE_PROGRESS_FILE"
                echo "STATUS:error" >> "$RESTORE_PROGRESS_FILE"
                umount_smb "$MOUNTPOINT"
                exit 1
            fi
            echo "DATA:Clearing target directory: $target" >> "$RESTORE_PROGRESS_FILE"
            msudo rm -rf "$target"
        fi
        msudo mkdir -p "$target"
        echo "STATUS:running" >> "$RESTORE_PROGRESS_FILE"
        log "Restore gestartet (Snapshot: $snapshot_id)"

        local include_opt=()
        [ -n "$include_path" ] && include_opt=("--include" "$include_path")

        local cmd_str="restic -r \"${MOUNTPOINT}/${REPO_PATH}\" restore \"$snapshot_id\" --target \"$target\""
        [ -n "$include_path" ] && cmd_str+=" --include \"$include_path\""
        cmd_str+=" --json"
        local full_cmd
        full_cmd=$(build_full_cmd "$cmd_str")
        local cmd_line="${full_cmd//$'\n'/\\n}"
        echo "CMD:$cmd_line" >> "$RESTORE_PROGRESS_FILE"
        record_cmd "$full_cmd"

        local files_restored=-1
        # Write restic exit code to a temp file because $? after process
        # substitution captures the while-loop exit, not restic's exit code.
        local restic_exit_file
        restic_exit_file=$(mktemp)
        while IFS= read -r line; do
            # Reformat restic's plain-text "restoring <Snapshot...> to <target>" line
            if [[ "$line" == restoring\ \<Snapshot* ]]; then
                if [ -n "$include_path" ]; then
                    line="restoring ${include_path} from ${line#restoring }"
                else
                    line="restoring from ${line#restoring }"
                fi
            fi
            echo "DATA:$line" >> "$RESTORE_PROGRESS_FILE"
            # Extract files_restored from the summary line (handle spaces in JSON)
            if printf '%s\n' "$line" | grep -qE '"message_type"\s*:\s*"summary"'; then
                local val
                val=$(printf '%s\n' "$line" | grep -oE '"files_restored"\s*:\s*[0-9]+' | grep -oE '[0-9]+$')
                # Fallback: restic may use "restored_files" in some versions
                [ -z "$val" ] && val=$(printf '%s\n' "$line" | grep -oE '"restored_files"\s*:\s*[0-9]+' | grep -oE '[0-9]+$')
                [ -n "$val" ] && files_restored=$val
            fi
            # Detect restic error messages
            if printf '%s\n' "$line" | grep -qE '"message_type"\s*:\s*"error"'; then
                local errmsg
                errmsg=$(printf '%s\n' "$line" | grep -o '"message":"[^"]*"' | head -1 | cut -d'"' -f4)
                echo "ERROR:${errmsg:-Restic error}" >> "$RESTORE_PROGRESS_FILE"
            fi
        done < <(
            RESTIC_PASSWORD="$password" msudo_e restic \
                -r "${MOUNTPOINT}/${REPO_PATH}" \
                restore "$snapshot_id" \
                --target "$target" \
                "${include_opt[@]}" \
                --json 2>&1
            echo "$?" > "$restic_exit_file"
        )
        unset line val errmsg
        local restic_exit
        restic_exit=$(cat "$restic_exit_file" 2> /dev/null)
        rm -f "$restic_exit_file"
        [ -z "$restic_exit" ] && restic_exit=1

        if [ "$restic_exit" -ne 0 ]; then
            echo "STATUS:error" >> "$RESTORE_PROGRESS_FILE"
            log "Restore fehlgeschlagen (Snapshot: $snapshot_id)"
        elif [ -n "$include_path" ]; then
            local expected="${target%/}${include_path}"
            if [ ! -e "$expected" ]; then
                echo "ERROR:No files restored – '${include_path}' not found in snapshot." >> "$RESTORE_PROGRESS_FILE"
                echo "STATUS:error" >> "$RESTORE_PROGRESS_FILE"
                log "Restore fehlgeschlagen – Pfad nicht gefunden (Snapshot: $snapshot_id)"
            else
                msudo chown "${CURRENT_USER}:" "$target"
                echo "STATUS:done" >> "$RESTORE_PROGRESS_FILE"
                log "Restore abgeschlossen (Snapshot: $snapshot_id)"
            fi
        elif [ "$files_restored" = "0" ]; then
            echo "ERROR:No files restored – path not found in snapshot?" >> "$RESTORE_PROGRESS_FILE"
            echo "STATUS:error" >> "$RESTORE_PROGRESS_FILE"
            log "Restore fehlgeschlagen – keine Dateien wiederhergestellt (Snapshot: $snapshot_id)"
        else
            msudo chown "${CURRENT_USER}:" "$target"
            echo "STATUS:done" >> "$RESTORE_PROGRESS_FILE"
            log "Restore abgeschlossen (Snapshot: $snapshot_id)"
        fi

        umount_smb "$MOUNTPOINT"
    ) &
    disown

    send_json '{"ok":true,"msg":"Restore started."}'
}

api_restore_progress()
{
    local content=""
    if [ -f "$RESTORE_PROGRESS_FILE" ]; then
        local meta last_data
        meta=$(grep -E '^(STATUS:|ERROR:|CMD:)' "$RESTORE_PROGRESS_FILE")
        last_data=$(grep '^DATA:' "$RESTORE_PROGRESS_FILE" | tail -n 1)
        content="${meta}"$'\n'"${last_data}"
    fi
    local esc
    esc=$(escape_json "$content")
    send_json "{\"ok\":true,\"data\":\"${esc}\"}"
}

api_restore_compare()
{
    local target include_path
    target=$(parse_post_body "$body" "target")
    include_path=$(parse_post_body "$body" "include_path")
    if [ -z "$target" ] || [ "$target" = "/" ]; then
        send_json '{"ok":false,"msg":"Invalid target directory for comparison (must not be /)."}'
        return
    fi
    if [[ "$target" != /* ]] || [[ "$target" == *".."* ]]; then
        send_json '{"ok":false,"msg":"Invalid target path."}'
        return
    fi
    if [ -z "$include_path" ]; then
        send_json '{"ok":false,"msg":"No path specified for comparison."}'
        return
    fi
    if [[ "$include_path" == *".."* ]]; then
        send_json '{"ok":false,"msg":"Invalid include path."}'
        return
    fi
    # Normalise: strip trailing slash from target, ensure include_path starts with /
    target="${target%/}"
    [[ "$include_path" != /* ]] && include_path="/$include_path"
    local restored_path="${target}${include_path}"
    local original_path="$include_path"
    if [ ! -e "$restored_path" ]; then
        local esc_r esc_i
        esc_r=$(escape_json "$restored_path")
        esc_i=$(escape_json "$include_path")
        send_json "{\"ok\":false,\"msg\":\"Path was not restored: ${esc_r}\\nPossible cause: '${esc_i}' is not contained in the snapshot.\"}"
        return
    fi
    if [ ! -e "$original_path" ]; then
        local esc
        esc=$(escape_json "$original_path")
        send_json "{\"ok\":false,\"msg\":\"Original path not found: ${esc}\"}"
        return
    fi
    # rsync dry-run: compare content (checksum), permissions, owner, group.
    # --delete ensures files present in original but missing in restore are reported.
    # Trailing slashes compare directory contents (not the directory name itself).
    local rsync_out rsync_rc
    rsync_out=$(msudo rsync -rvnc --perms --owner --group --delete \
        "${restored_path%/}/" "${original_path%/}/" 2>&1)
    rsync_rc=$?
    if [ $rsync_rc -ne 0 ]; then
        local esc
        esc=$(escape_json "$rsync_out")
        send_json "{\"ok\":false,\"msg\":\"${esc}\"}"
        return
    fi
    # Evaluate the output list: strip rsync's header and stats summary lines;
    # any remaining lines represent actual differences.
    local diff_lines
    diff_lines=$(printf '%s\n' "$rsync_out" |
        grep -Ev '^(sending incremental file list|sent |total size is |$)')
    local esc
    esc=$(escape_json "$rsync_out")
    if [ -z "$diff_lines" ]; then
        send_json "{\"ok\":true,\"identical\":true,\"data\":\"${esc}\"}"
    else
        send_json "{\"ok\":true,\"identical\":false,\"data\":\"${esc}\"}"
    fi
}

api_repo_check()
{
    local password
    password=$(parse_post_body "$body" "password")
    load_conf

    local mount_out
    if ! mount_out=$(mount_smb "$MOUNTPOINT" "$SMB_SHARE" "$CREDENTIALS_FILE" 2>&1); then
        send_json "{\"ok\":false,\"msg\":\"SMB error: $(escape_json "$mount_out")\"}"
        return
    fi

    record_cmd "$(build_full_cmd "restic -r \"${MOUNTPOINT}/${REPO_PATH}\" check")"
    local result exit_code
    result=$(RESTIC_PASSWORD="$password" msudo_e restic \
        -r "${MOUNTPOINT}/${REPO_PATH}" check 2>&1)
    exit_code=$?
    umount_smb "$MOUNTPOINT"

    local esc
    esc=$(escape_json "$result")
    if [ $exit_code -eq 0 ]; then
        send_json "{\"ok\":true,\"msg\":\"${esc}\"}"
    else
        send_json "{\"ok\":false,\"msg\":\"${esc}\"}"
    fi
}

api_repo_prune()
{
    local password
    password=$(parse_post_body "$body" "password")
    load_conf

    local mount_out
    if ! mount_out=$(mount_smb "$MOUNTPOINT" "$SMB_SHARE" "$CREDENTIALS_FILE" 2>&1); then
        send_json "{\"ok\":false,\"msg\":\"SMB error: $(escape_json "$mount_out")\"}"
        return
    fi

    record_cmd "$(build_full_cmd "restic -r \"${MOUNTPOINT}/${REPO_PATH}\" prune")"
    local result exit_code
    result=$(RESTIC_PASSWORD="$password" msudo_e restic \
        -r "${MOUNTPOINT}/${REPO_PATH}" prune 2>&1)
    exit_code=$?
    umount_smb "$MOUNTPOINT"

    local esc
    esc=$(escape_json "$result")
    if [ $exit_code -eq 0 ]; then
        send_json "{\"ok\":true,\"msg\":\"${esc}\"}"
    else
        send_json "{\"ok\":false,\"msg\":\"${esc}\"}"
    fi
}

api_repo_stats()
{
    local password
    password=$(parse_post_body "$body" "password")
    load_conf

    local mount_out
    if ! mount_out=$(mount_smb "$MOUNTPOINT" "$SMB_SHARE" "$CREDENTIALS_FILE" 2>&1); then
        send_json "{\"ok\":false,\"msg\":\"SMB error: $(escape_json "$mount_out")\"}"
        return
    fi

    record_cmd "$(build_full_cmd "restic -r \"${MOUNTPOINT}/${REPO_PATH}\" stats --mode raw-data --json")"
    local result_raw result_restore exit_code exit_code_restore snap_count
    result_raw=$(RESTIC_PASSWORD="$password" msudo_e restic \
        -r "${MOUNTPOINT}/${REPO_PATH}" stats --mode raw-data --json 2>&1)
    exit_code=$?

    result_restore=$(RESTIC_PASSWORD="$password" msudo_e restic \
        -r "${MOUNTPOINT}/${REPO_PATH}" stats --mode restore-size --json 2>&1)
    exit_code_restore=$?

    snap_count=$(RESTIC_PASSWORD="$password" msudo_e restic \
        -r "${MOUNTPOINT}/${REPO_PATH}" snapshots --json 2> /dev/null |
        grep -o '"short_id"' | wc -l)
    umount_smb "$MOUNTPOINT"

    if [ $exit_code -eq 0 ] && [ $exit_code_restore -eq 0 ]; then
        send_json "{\"ok\":true,\"snap_count\":${snap_count},\"data_raw\":${result_raw},\"data_restore\":${result_restore}}"
    elif [ $exit_code -ne 0 ]; then
        send_json "{\"ok\":false,\"msg\":\"$(escape_json "$result_raw")\"}"
    else
        send_json "{\"ok\":false,\"msg\":\"$(escape_json "$result_restore")\"}"
    fi
}

api_repo_init()
{
    local password
    password=$(parse_post_body "$body" "password")
    load_conf

    local mount_out
    if ! mount_out=$(mount_smb "$MOUNTPOINT" "$SMB_SHARE" "$CREDENTIALS_FILE" 2>&1); then
        send_json "{\"ok\":false,\"msg\":\"SMB error: $(escape_json "$mount_out")\"}"
        return
    fi

    msudo mkdir -p "${MOUNTPOINT}/${REPO_PATH}"

    record_cmd "$(build_full_cmd "restic -r \"${MOUNTPOINT}/${REPO_PATH}\" init")"
    local result exit_code
    result=$(RESTIC_PASSWORD="$password" msudo_e restic \
        -r "${MOUNTPOINT}/${REPO_PATH}" init 2>&1)
    exit_code=$?
    umount_smb "$MOUNTPOINT"

    local esc
    esc=$(escape_json "$result")
    if [ $exit_code -eq 0 ]; then
        send_json "{\"ok\":true,\"msg\":\"${esc}\"}"
    else
        send_json "{\"ok\":false,\"msg\":\"${esc}\"}"
    fi
}

api_last_command()
{
    local cmd=""
    [ -f "$CMD_FILE" ] && cmd=$(cat "$CMD_FILE")
    local esc
    esc=$(escape_json "$cmd")
    send_json "{\"ok\":true,\"cmd\":\"${esc}\"}"
}

api_homedir()
{
    local homedir
    homedir=$(getent passwd "$CURRENT_USER" | cut -d: -f6)
    [ -z "$homedir" ] && homedir="/"
    send_json "{\"ok\":true,\"dir\":\"$(escape_json "$homedir")\"}"
}

api_browse()
{
    local dir
    dir=$(parse_post_body "$body" "dir")
    [ -z "$dir" ] && dir="/"

    if [[ "$dir" != /* ]] || [[ "$dir" == *".."* ]]; then
        send_json '{"ok":false,"msg":"Invalid directory path."}'
        return
    fi

    if [ ! -d "$dir" ]; then
        send_json "{\"ok\":false,\"msg\":\"Directory not found: $(escape_json "$dir")\"}"
        return
    fi

    local parent
    parent=$(dirname "$dir")
    [ "$dir" = "/" ] && parent=""

    local entries=""

    # Regular directories first (alphabetical)
    while IFS= read -r -d '' entry; do
        local name esc_entry esc_name
        name=$(basename "$entry")
        esc_entry=$(escape_json "$entry")
        esc_name=$(escape_json "$name")
        entries="${entries}{\"path\":\"${esc_entry}\",\"name\":\"${esc_name}\"},"
    done < <(find "$dir" -maxdepth 1 -mindepth 1 -type d -not -name ".*" \
        -printf "%p\0" 2> /dev/null | sort -z)

    # Hidden directories after (alphabetical)
    while IFS= read -r -d '' entry; do
        local name esc_entry esc_name
        name=$(basename "$entry")
        esc_entry=$(escape_json "$entry")
        esc_name=$(escape_json "$name")
        entries="${entries}{\"path\":\"${esc_entry}\",\"name\":\"${esc_name}\",\"hidden\":true},"
    done < <(find "$dir" -maxdepth 1 -mindepth 1 -type d -name ".*" \
        -printf "%p\0" 2> /dev/null | sort -z)
    unset entry name esc_entry esc_name

    entries="${entries%,}"
    local esc_dir esc_parent
    esc_dir=$(escape_json "$dir")
    esc_parent=$(escape_json "$parent")
    send_json "{\"ok\":true,\"dir\":\"${esc_dir}\",\"parent\":\"${esc_parent}\",\"entries\":[${entries}]}"
}

api_shutdown()
{
    send_json '{"ok":true}'
    # Kurze Verzögerung damit die HTTP-Antwort noch zugestellt werden kann,
    # dann den socat-Prozess (= den GUI-Server) beenden.
    (sleep 1 && pkill -f restic-gui-server.sh) &
}

api_ping()
{
    date +%s > "$PING_FILE"
    send_json '{"ok":true}'
}

# ──────────────────────────────────────────────────────────

handle_request()
{
    local method=""
    local path=""
    local content_length=0
    local line

    # Read HTTP headers
    while IFS= read -r line; do
        line="${line%$'\r'}"
        [ -z "$line" ] && break
        if [ -z "$method" ]; then
            method=$(printf '%s\n' "$line" | cut -d' ' -f1)
            path=$(printf '%s\n' "$line" | cut -d' ' -f2)
        fi
        if printf '%s\n' "$line" | grep -qi "^content-length:"; then
            content_length=$(printf '%s\n' "$line" | grep -oi '[0-9]*$')
        fi
    done
    unset line

    # Read HTTP body (max. 1 MB)
    if [ "$content_length" -gt 1048576 ]; then
        send_response "413 Content Too Large" "text/plain" "Request too large (max. 1 MB)."
        return
    fi
    # body and SUDO_PW are intentionally not declared local so that
    # the api_* handler functions can access them via dynamic scoping.
    body=""
    if [ "$content_length" -gt 0 ]; then
        body=$(head -c "$content_length")
    fi
    SUDO_PW=$(parse_post_body "$body" "sudo_password")

    case "$path" in
    "/" | "/index.html") api_index ;;
    "/api/config/load") api_config_load ;;
    "/api/config/save") api_config_save ;;
    "/api/backup/start") api_backup_start ;;
    "/api/backup/progress") api_backup_progress ;;
    "/api/snapshots/list") api_snapshots_list ;;
    "/api/snapshots/delete") api_snapshots_delete ;;
    "/api/restore/start") api_restore_start ;;
    "/api/restore/progress") api_restore_progress ;;
    "/api/restore/compare") api_restore_compare ;;
    "/api/repo/check") api_repo_check ;;
    "/api/repo/prune") api_repo_prune ;;
    "/api/repo/stats") api_repo_stats ;;
    "/api/repo/init") api_repo_init ;;
    "/api/last-command") api_last_command ;;
    "/api/homedir") api_homedir ;;
    "/api/browse") api_browse ;;
    "/api/shutdown") api_shutdown ;;
    "/api/ping") api_ping ;;
    *) send_response "404 Not Found" "text/plain" "Not found: $path" ;;
    esac
    unset SUDO_PW
}

# ── Called by socat for each connection ───────────────────
if [ "$1" = "--handle" ]; then
    handle_request
    exit 0
fi

# ── Main ───────────────────────────────────────────────────
echo "[$(date '+%Y-%m-%d %H:%M:%S')] Restic GUI Server starting on port $PORT"
echo "[$(date '+%Y-%m-%d %H:%M:%S')] Open http://localhost:$PORT in your browser"
log "Restic GUI Server starting on port $PORT"

# Browser automatisch öffnen (nach kurzer Verzögerung damit der Server bereit ist)
(sleep 1 && {
    if command -v xdg-open &> /dev/null; then
        xdg-open "http://localhost:${PORT}"
    elif command -v firefox &> /dev/null; then
        firefox "http://localhost:${PORT}"
    elif command -v chromium-browser &> /dev/null; then
        chromium-browser "http://localhost:${PORT}"
    elif command -v google-chrome &> /dev/null; then
        google-chrome "http://localhost:${PORT}"
    else
        echo "No browser found. Please open manually: http://localhost:${PORT}"
    fi
} 2> /dev/null) &

SELF=$(printf '%q' "${BASH_SOURCE[0]}")
rm -f "$PING_FILE"

socat "TCP-LISTEN:${PORT},bind=127.0.0.1,reuseaddr,fork" \
    EXEC:"bash $SELF --handle" &
SOCAT_PID=$!

# Sicherstellen, dass socat beim Beenden des Skripts immer mitbeendet wird.
trap 'kill $SOCAT_PID 2>/dev/null; rm -f "$PING_FILE"' EXIT

# Watchdog: beendet den Server wenn kein Heartbeat mehr vom Browser kommt.
# Wartet zunächst auf den ersten Ping (Browser geöffnet), dann prüft alle 15 s.
# Kein Ping für 60 s → Server beenden.
PING_TIMEOUT=60
while kill -0 $SOCAT_PID 2> /dev/null; do
    sleep 15
    [ ! -f "$PING_FILE" ] && continue # noch kein erster Ping empfangen
    last=$(cat "$PING_FILE")
    now=$(date +%s)
    if [ $((now - last)) -gt $PING_TIMEOUT ]; then
        # Keine laufende Backup- oder Restore-Aktion abbrechen
        if {
            grep '^STATUS:' "$PROGRESS_FILE" 2> /dev/null | tail -1 | grep -q 'running'
        } ||
            {
                grep '^STATUS:' "$RESTORE_PROGRESS_FILE" 2> /dev/null | tail -1 | grep -q 'running'
            }; then
            log "Kein Heartbeat, aber Aktion läuft noch – warte..."
            continue
        fi
        log "Kein Heartbeat seit ${PING_TIMEOUT}s – Server wird beendet."
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] Kein Heartbeat – Server wird beendet."
        break
    fi
done
unset last now
