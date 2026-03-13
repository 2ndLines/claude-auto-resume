#!/usr/bin/env bash
#
# claude-bg-resume.sh
# ====================
# Claude CLI 非交互式后台自动恢复脚本
#
# 适用于无人值守的批处理场景，使用 claude -p（print 模式）运行。
# 额度耗尽时，Claude -p 会输出限流信息并退出。
# 本脚本捕获输出，解析官方恢复时间，等待后自动重启 Claude CLI。
#
# 使用方法:
#   ./claude-bg-resume.sh "请完成剩余的重构任务"     # 后台执行指定 prompt
#   nohup ./claude-bg-resume.sh "任务" &             # 完全后台运行
#
# 环境变量:
#   CLAUDE_EXTRA_WAIT     - 官方恢复时间后的额外等待（秒），默认 120
#   CLAUDE_BIN            - claude 可执行文件路径，默认 "claude"
#   CLAUDE_WORK_DIR       - claude 工作目录，默认当前目录
#   CLAUDE_LOG_DIR        - 日志输出目录，默认 ~/.claude/logs
#   CLAUDE_RESUME_PROMPT  - 恢复时使用的 prompt，默认 "继续之前的任务"
#

set -euo pipefail

# ─── 配置 ──────────────────────────────────────────────────────────────
EXTRA_WAIT="${CLAUDE_EXTRA_WAIT:-120}"
CLAUDE_BIN="${CLAUDE_BIN:-claude}"
WORK_DIR="${CLAUDE_WORK_DIR:-$(pwd)}"
LOG_DIR="${CLAUDE_LOG_DIR:-${HOME}/.claude/logs}"
RESUME_PROMPT="${CLAUDE_RESUME_PROMPT:-继续之前的任务}"

mkdir -p "$LOG_DIR"
LOG_FILE="${LOG_DIR}/claude-bg-$(date '+%Y%m%d-%H%M%S').log"
OUTPUT_FILE="/tmp/.claude-bg-output-$$"

DATE_IS_GNU=false
if date --version >/dev/null 2>&1; then
    DATE_IS_GNU=true
fi

LIMIT_PATTERN="rate.limit|hit your limit|over.capacity|too many request|usage limit|429|try again later|throttl|quota|overloaded"
RESET_TIME_PATTERN="resets?[[:space:]]+[0-9]{1,2}(:[0-9]{2})?[[:space:]]*(am|pm)([[:space:]]*\\([^)]+\\))?"

# ─── 工具函数 ──────────────────────────────────────────────────────────

log() {
    local timestamp
    timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    echo "[${timestamp}] $*" | tee -a "$LOG_FILE"
}

trim_spaces() {
    echo "$1" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//'
}

date_to_epoch() {
    local datetime=$1
    if $DATE_IS_GNU; then
        date -d "$datetime" "+%s" 2>/dev/null || true
    else
        date -j -f "%Y-%m-%d %H:%M:%S" "$datetime" "+%s" 2>/dev/null || true
    fi
}

date_to_epoch_in_timezone() {
    local datetime=$1
    local timezone=${2:-}
    local epoch=""

    if [ -n "$timezone" ]; then
        if $DATE_IS_GNU; then
            epoch=$(TZ="$timezone" date -d "$datetime" "+%s" 2>/dev/null || true)
        else
            epoch=$(TZ="$timezone" date -j -f "%Y-%m-%d %H:%M:%S" "$datetime" "+%s" 2>/dev/null || true)
        fi
    fi

    if [ -z "$epoch" ]; then
        epoch=$(date_to_epoch "$datetime")
    fi

    echo "$epoch"
}

format_epoch_in_timezone() {
    local epoch=$1
    local fmt=$2
    local timezone=${3:-}
    local formatted=""

    if [ -n "$timezone" ]; then
        if $DATE_IS_GNU; then
            formatted=$(TZ="$timezone" date -d "@$epoch" "$fmt" 2>/dev/null || true)
        else
            formatted=$(TZ="$timezone" date -r "$epoch" "$fmt" 2>/dev/null || true)
        fi
    fi

    if [ -z "$formatted" ]; then
        if $DATE_IS_GNU; then
            formatted=$(date -d "@$epoch" "$fmt" 2>/dev/null || true)
        else
            formatted=$(date -r "$epoch" "$fmt" 2>/dev/null || true)
        fi
    fi

    echo "$formatted"
}

format_duration() {
    local seconds=$1
    if (( seconds < 0 )); then seconds=0; fi
    local hours=$((seconds / 3600))
    local minutes=$(( (seconds % 3600) / 60 ))
    local secs=$((seconds % 60))
    printf "%02d:%02d:%02d" "$hours" "$minutes" "$secs"
}

detect_system_timezone() {
    local tz_candidate=""

    if [ -n "${TZ:-}" ]; then
        tz_candidate="$TZ"
    fi

    if [ -z "$tz_candidate" ] && [ -L /etc/localtime ]; then
        tz_candidate=$(readlink /etc/localtime 2>/dev/null | sed -nE 's#.*zoneinfo/([^[:space:]]+)$#\1#p')
    fi

    if [ -z "$tz_candidate" ] && command -v timedatectl >/dev/null 2>&1; then
        tz_candidate=$(timedatectl show -p Timezone --value 2>/dev/null || true)
    fi

    if [ -z "$tz_candidate" ]; then
        tz_candidate=$(date +%Z 2>/dev/null || true)
    fi

    echo "${tz_candidate:-Local}"
}

parse_time_input() {
    local time_str=$1
    local timezone=${2:-}
    local m_hour m_hour_num m_minute m_ampm m_epoch local_date

    time_str=$(trim_spaces "$time_str")
    time_str=$(echo "$time_str" | sed -E 's/[[:space:]]*\([^)]+\)[[:space:]]*$//')

    m_hour=$(echo "$time_str" | grep -oE "^[0-9]{1,2}" || true)
    m_minute=$(echo "$time_str" | grep -oE ":[0-9]{2}" | tr -d ':' || true)
    m_ampm=$(echo "$time_str" | grep -ioE "(am|pm)" || true)
    m_minute=${m_minute:-00}
    m_ampm=$(echo "${m_ampm:-pm}" | tr 'a-z' 'A-Z')

    if [ -z "$m_hour" ]; then
        echo ""
        return
    fi

    m_hour_num=$((10#$m_hour))
    if (( m_hour_num < 1 || m_hour_num > 12 )); then
        echo ""
        return
    fi

    if [[ "$m_ampm" == "PM" && "$m_hour_num" -ne 12 ]]; then
        m_hour_num=$((m_hour_num + 12))
    elif [[ "$m_ampm" == "AM" && "$m_hour_num" -eq 12 ]]; then
        m_hour_num=0
    fi

    local_date=$(format_epoch_in_timezone "$(date +%s)" '+%Y-%m-%d' "$timezone")
    m_epoch=$(date_to_epoch_in_timezone "${local_date} $(printf '%02d' "$m_hour_num"):${m_minute}:00" "$timezone")

    if [ -z "$m_epoch" ]; then
        echo ""
        return
    fi

    if (( m_epoch <= $(date +%s) )); then
        m_epoch=$((m_epoch + 86400))
    fi

    echo "$m_epoch"
}

extract_timezone_from_reset_text() {
    local reset_text=$1
    local tz_candidate=""

    tz_candidate=$(echo "$reset_text" | sed -nE 's/.*\(([A-Za-z0-9_+\-\/]+)\).*/\1/p' | tail -1 || true)

    if [ -z "$tz_candidate" ]; then
        tz_candidate=$(echo "$reset_text" | grep -oE '(Asia|Europe|America|Africa|Pacific|Atlantic|Australia|Indian|Etc)/[A-Za-z0-9_+\-]+' | tail -1 || true)
    fi

    if [ -z "$tz_candidate" ]; then
        tz_candidate="$SYSTEM_TIMEZONE"
    fi

    echo "$tz_candidate"
}

format_command_preview() {
    local all_args=("$CLAUDE_BIN" "$@")
    local arg cmd_line=""
    for arg in "${all_args[@]}"; do
        cmd_line+="${cmd_line:+ }$(printf '%q' "$arg")"
    done
    echo "$cmd_line"
}

is_rate_limited() {
    local output_file=$1
    if [ -f "$output_file" ] && grep -qiE "$LIMIT_PATTERN" "$output_file" 2>/dev/null; then
        return 0
    fi
    return 1
}

# 结果写入 OFFICIAL_RESET_EPOCH/TARGET_EPOCH/TARGET_TIMEZONE，成功返回 0
OFFICIAL_RESET_EPOCH=0
TARGET_EPOCH=0
SYSTEM_TIMEZONE=$(detect_system_timezone)
TARGET_TIMEZONE="$SYSTEM_TIMEZONE"
parse_reset_plan_from_output() {
    local output_file=$1
    local reset_str timezone time_part reset_epoch

    reset_str=$(grep -ioE "$RESET_TIME_PATTERN" "$output_file" 2>/dev/null | tail -1 || true)
    if [ -z "$reset_str" ]; then
        return 1
    fi

    timezone=$(extract_timezone_from_reset_text "$reset_str")
    time_part=$(echo "$reset_str" | sed -E 's/^[[:space:]]*[Rr][Ee][Ss][Ee][Tt][Ss]?[[:space:]]+//; s/[[:space:]]*\([^)]+\)[[:space:]]*$//')
    reset_epoch=$(parse_time_input "$time_part" "$timezone")
    if [ -z "$reset_epoch" ]; then
        return 1
    fi

    OFFICIAL_RESET_EPOCH=$reset_epoch
    TARGET_TIMEZONE="$timezone"
    TARGET_EPOCH=$((OFFICIAL_RESET_EPOCH + EXTRA_WAIT))
    return 0
}

send_notification() {
    local title=$1
    local message=$2
    osascript -e "display notification \"${message}\" with title \"${title}\"" 2>/dev/null || true
}

# ─── 清理 ──────────────────────────────────────────────────────────────
cleanup() {
    rm -f "$OUTPUT_FILE"
    log "[INFO] 脚本退出"
}
trap cleanup EXIT

# ─── 主逻辑 ─────────────────────────────────────────────────────────────

main() {
    local prompt="$*"
    local is_continuation=false

    log "=========================================="
    log "[START] Claude 后台自动恢复脚本"
    log "[CONFIG] 工作目录: $WORK_DIR"
    log "[CONFIG] 日志文件: $LOG_FILE"
    log "[CONFIG] 系统时区: $SYSTEM_TIMEZONE"
    log "[CONFIG] 恢复缓冲: $(format_duration "$EXTRA_WAIT")"
    log "[CONFIG] 恢复循环: 持续循环（无重试上限）"
    if [ -n "$prompt" ]; then
        log "[CONFIG] 首次 CLAUDE 参数: $(format_command_preview -p "$prompt")"
    else
        log "[CONFIG] 首次 CLAUDE 参数: $(format_command_preview -p --continue "$RESUME_PROMPT")"
    fi
    log "=========================================="

    while true; do
        local exit_code=0
        local wait_seconds next_cmd_preview

        cd "$WORK_DIR"

        if $is_continuation; then
            log "[RUN] $(format_command_preview -p --continue "$RESUME_PROMPT")"
            "$CLAUDE_BIN" -p --continue "$RESUME_PROMPT" > "$OUTPUT_FILE" 2>&1 || exit_code=$?
        else
            if [ -n "$prompt" ]; then
                log "[RUN] $(format_command_preview -p "$prompt")"
                "$CLAUDE_BIN" -p "$prompt" > "$OUTPUT_FILE" 2>&1 || exit_code=$?
            else
                log "[RUN] $(format_command_preview -p --continue "$RESUME_PROMPT")"
                "$CLAUDE_BIN" -p --continue "$RESUME_PROMPT" > "$OUTPUT_FILE" 2>&1 || exit_code=$?
            fi
        fi

        if [ -f "$OUTPUT_FILE" ]; then
            log "[OUTPUT] ---- 开始 ----"
            cat "$OUTPUT_FILE" >> "$LOG_FILE"
            log "[OUTPUT] ---- 结束 ----"
        fi

        if (( exit_code == 0 )) && ! is_rate_limited "$OUTPUT_FILE"; then
            log "[SUCCESS] Claude 任务完成 ✓"
            send_notification "Claude 后台任务" "✅ 任务已完成！"
            exit 0
        fi

        if is_rate_limited "$OUTPUT_FILE"; then
            is_continuation=true
            log "[WARN] 检测到 Claude 额度耗尽，进入等待流程"
            send_notification "Claude 后台任务" "⚠️ Claude 额度耗尽，等待后自动恢复..."

            if parse_reset_plan_from_output "$OUTPUT_FILE"; then
                log "[WAIT] Claude 官方恢复时间: $(format_epoch_in_timezone "$OFFICIAL_RESET_EPOCH" '+%Y-%m-%d %H:%M:%S' "$TARGET_TIMEZONE") (${TARGET_TIMEZONE})"
                log "[WAIT] Claude CLI 自动启动时间: $(format_epoch_in_timezone "$TARGET_EPOCH" '+%Y-%m-%d %H:%M:%S' "$TARGET_TIMEZONE") (${TARGET_TIMEZONE})"
                log "[WAIT] 延迟缓冲: $(format_duration "$EXTRA_WAIT")"
            else
                TARGET_TIMEZONE="$SYSTEM_TIMEZONE"
                TARGET_EPOCH=$(( $(date +%s) + 14400 + EXTRA_WAIT ))
                log "[WAIT] 未能解析官方恢复时间，使用系统时区 ${TARGET_TIMEZONE} 默认等待 4 小时"
                log "[WAIT] Claude CLI 自动启动时间: $(format_epoch_in_timezone "$TARGET_EPOCH" '+%Y-%m-%d %H:%M:%S' "$TARGET_TIMEZONE") (${TARGET_TIMEZONE})"
            fi

            next_cmd_preview=$(format_command_preview -p --continue "$RESUME_PROMPT")
            log "[PLAN] 下次 CLAUDE 参数: $next_cmd_preview"

            wait_seconds=$((TARGET_EPOCH - $(date +%s)))
            if (( wait_seconds < 0 )); then
                wait_seconds=0
            fi

            log "[WAIT] 剩余等待时长: $(format_duration "$wait_seconds")"
            if (( wait_seconds > 0 )); then
                sleep "$wait_seconds"
            fi

            log "[RESUME] 到达 Claude CLI 自动启动时间，准备恢复任务..."
            continue
        fi

        log "[ERROR] Claude 异常退出 (退出码: $exit_code)"
        send_notification "Claude 后台任务" "❌ 任务异常退出 (退出码: $exit_code)"
        exit "$exit_code"
    done
}

main "$@"
