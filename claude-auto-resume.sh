#!/usr/bin/env bash
#
# claude-auto-resume.sh
# =====================
# Claude CLI 额度耗尽自动等待 & 恢复脚本
#
# 支持两种模式：
#   交互模式（默认）：使用 TUI 运行，退出后通过探针检测限流
#   非交互模式（-p）：使用 print 模式运行，直接从输出检测限流
#
# 使用方法:
#   ./claude-auto-resume.sh "帮我重构这个项目"       # 交互模式 + prompt
#   ./claude-auto-resume.sh                          # 交互模式 + 继续上次对话
#   ./claude-auto-resume.sh -p "帮我重构这个项目"    # 非交互模式 + prompt
#   ./claude-auto-resume.sh -p                       # 非交互模式 + 继续上次对话
#
# 环境变量:
#   CLAUDE_EXTRA_WAIT     - 额度恢复后额外等待（秒），默认 60
#   CLAUDE_BIN            - claude 可执行文件路径，默认 "claude"
#   CLAUDE_RESUME_PROMPT  - 非交互模式恢复对话时的默认 prompt，默认 "继续之前的任务"
#

set -euo pipefail

# ─── 配置 ──────────────────────────────────────────────────────────────
EXTRA_WAIT="${CLAUDE_EXTRA_WAIT:-60}"
CLAUDE_BIN="${CLAUDE_BIN:-claude}"
RESUME_PROMPT="${CLAUDE_RESUME_PROMPT:-继续之前的任务}"
LOG_FILE="${HOME}/.claude/logs/claude-auto-resume.log"
OUTPUT_FILE=$(mktemp "${TMPDIR:-/tmp}/claude-output.XXXXXX")
mkdir -p "$(dirname "$LOG_FILE")"
DATE_IS_GNU=false
if date --version >/dev/null 2>&1; then
    DATE_IS_GNU=true
fi
READ_SUPPORTS_INLINE_DEFAULT=false
if help read 2>/dev/null | grep -q -- ' -i '; then
    READ_SUPPORTS_INLINE_DEFAULT=true
fi

# ─── 模式解析 ─────────────────────────────────────────────────────────
PRINT_MODE=false

# ─── 颜色 ──────────────────────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
DIM='\033[2m'
BOLD='\033[1m'
RESET='\033[0m'

# ─── 限流关键词 ────────────────────────────────────────────────────────
LIMIT_PATTERN="rate.limit|hit your limit|over.capacity|too many request|usage limit|429|try again later|throttl"
RESET_TIME_PATTERN="resets?[[:space:]]+[0-9]{1,2}(:[0-9]{2})?[[:space:]]*(am|pm)([[:space:]]*\\([^)]+\\))?"

# ─── 工具函数 ──────────────────────────────────────────────────────────

log() {
    local ts
    ts=$(date '+%Y-%m-%d %H:%M:%S')
    echo -e "${DIM}[${ts}]${RESET} $*"
    echo "[${ts}] $(echo "$*" | sed 's/\x1b\[[0-9;]*m//g')" >> "$LOG_FILE"
}

info()    { log "${BLUE}ℹ${RESET}  $*"; }
success() { log "${GREEN}✓${RESET}  $*"; }
warn()    { log "${YELLOW}⚠${RESET}  $*"; }
error()   { log "${RED}✗${RESET}  $*"; }

date_to_epoch() {
    local datetime=$1
    if $DATE_IS_GNU; then
        date -d "$datetime" "+%s" 2>/dev/null || true
    else
        date -j -f "%Y-%m-%d %H:%M:%S" "$datetime" "+%s" 2>/dev/null || true
    fi
}

format_epoch() {
    local epoch=$1
    local fmt=$2
    if $DATE_IS_GNU; then
        date -d "@$epoch" "$fmt"
    else
        date -r "$epoch" "$fmt"
    fi
}

trim_spaces() {
    echo "$1" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//'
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
        formatted=$(format_epoch "$epoch" "$fmt")
    fi

    echo "$formatted"
}

format_duration() {
    local s=$1
    if (( s < 0 )); then s=0; fi
    local h=$((s / 3600))
    local m=$(( (s % 3600) / 60 ))
    local sec=$((s % 60))
    if (( h > 0 )); then
        printf "%d小时%02d分%02d秒" "$h" "$m" "$sec"
    elif (( m > 0 )); then
        printf "%d分%02d秒" "$m" "$sec"
    else
        printf "%d秒" "$sec"
    fi
}

# ── 解析类似 11pm / 4:30pm 的时间字符串，返回 epoch ───────────────────
parse_time_input() {
    local time_str=$1
    local timezone=${2:-}
    local m_hour m_minute m_ampm m_epoch m_hour_num

    time_str=$(trim_spaces "$time_str")
    # 去掉末尾可能携带的 "(Asia/Shanghai)" 样式时区
    time_str=$(echo "$time_str" | sed -E 's/[[:space:]]*\([^)]+\)[[:space:]]*$//')

    m_hour=$(echo "$time_str" | grep -oE "^[0-9]{1,2}" || true)
    m_minute=$(echo "$time_str" | grep -oE ":[0-9]{2}" | tr -d ':' || true)
    m_ampm=$(echo "$time_str" | grep -ioE "(am|pm)" || true)
    m_minute=${m_minute:-00}
    m_ampm=$(echo "${m_ampm:-pm}" | tr 'a-z' 'A-Z')

    # 未解析到小时时直接失败，避免把空值算成 12 点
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

    local local_date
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

parse_recovery_time_input() {
    local time_str=$1
    local timezone=${2:-}
    local m_epoch=""

    time_str=$(trim_spaces "$time_str")
    if [ -z "$time_str" ]; then
        echo ""
        return
    fi

    # 支持完整日期时间：2026-03-13 22:30[:SS]
    if [[ "$time_str" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}[[:space:]]+[0-9]{1,2}:[0-9]{2}(:[0-9]{2})?$ ]]; then
        if [[ ! "$time_str" =~ :[0-9]{2}:[0-9]{2}$ ]]; then
            time_str="${time_str}:00"
        fi
        m_epoch=$(date_to_epoch_in_timezone "$time_str" "$timezone")
        echo "$m_epoch"
        return
    fi

    # 支持 24 小时制时间：22:30[:SS]
    if [[ "$time_str" =~ ^[0-9]{1,2}:[0-9]{2}(:[0-9]{2})?$ ]]; then
        local hh mm ss hh_num local_date
        hh=$(echo "$time_str" | cut -d: -f1)
        mm=$(echo "$time_str" | cut -d: -f2)
        ss=$(echo "$time_str" | cut -d: -f3)
        ss=${ss:-00}
        hh_num=$((10#$hh))

        if (( hh_num < 0 || hh_num > 23 )); then
            echo ""
            return
        fi

        local_date=$(format_epoch_in_timezone "$(date +%s)" '+%Y-%m-%d' "$timezone")
        m_epoch=$(date_to_epoch_in_timezone "${local_date} $(printf '%02d' "$hh_num"):${mm}:${ss}" "$timezone")
        if [ -n "$m_epoch" ] && (( m_epoch <= $(date +%s) )); then
            m_epoch=$((m_epoch + 86400))
        fi
        echo "$m_epoch"
        return
    fi

    # 回退到 12 小时制（11pm / 4:30pm）
    m_epoch=$(parse_time_input "$time_str" "$timezone")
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

read_with_prefill() {
    local prompt=$1
    local default_value=$2
    local __result_var=$3
    local input_value=""

    if $READ_SUPPORTS_INLINE_DEFAULT; then
        read -r -e -i "$default_value" -p "$prompt" input_value || input_value=""
        input_value=${input_value:-$default_value}
    else
        read -r -p "${prompt}[${default_value}] " input_value || input_value=""
        input_value=$(trim_spaces "$input_value")
        input_value=${input_value:-$default_value}
    fi

    printf -v "$__result_var" '%s' "$input_value"
}

format_command_preview() {
    local all_args=("$CLAUDE_BIN" "$@")
    local arg cmd_line=""
    for arg in "${all_args[@]}"; do
        cmd_line+="${cmd_line:+ }$(printf '%q' "$arg")"
    done
    echo "$cmd_line"
}

format_epoch_ampm() {
    local epoch=$1
    local timezone=${2:-}
    local ampm_text=""

    if [ -n "$timezone" ]; then
        if $DATE_IS_GNU; then
            ampm_text=$(LC_ALL=C TZ="$timezone" date -d "@$epoch" '+%I:%M%p' 2>/dev/null || true)
        else
            ampm_text=$(LC_ALL=C TZ="$timezone" date -r "$epoch" '+%I:%M%p' 2>/dev/null || true)
        fi
    fi

    if [ -z "$ampm_text" ]; then
        if $DATE_IS_GNU; then
            ampm_text=$(LC_ALL=C date -d "@$epoch" '+%I:%M%p' 2>/dev/null || true)
        else
            ampm_text=$(LC_ALL=C date -r "$epoch" '+%I:%M%p' 2>/dev/null || true)
        fi
    fi

    ampm_text=$(echo "$ampm_text" | tr 'A-Z' 'a-z' | sed -E 's/^0//; s/:00([ap]m)$/\1/')
    echo "$ampm_text"
}

# 结果写入 TARGET_EPOCH/TARGET_TIMEZONE，成功返回 0，失败返回 1
SYSTEM_TIMEZONE=$(detect_system_timezone)
TARGET_EPOCH=0
TARGET_TIMEZONE="$SYSTEM_TIMEZONE"
LAST_LIMIT_OUTPUT=""
prepare_recovery_from_reset_text() {
    local source_label=$1
    local reset_str=$2
    local timezone m_epoch

    timezone=$(extract_timezone_from_reset_text "$reset_str")

    # 提取时间部分（去掉 "resets" 前缀 + 去掉时区括号）
    local time_part
    time_part=$(echo "$reset_str" | sed -E 's/^[[:space:]]*[Rr][Ee][Ss][Ee][Tt][Ss]?[[:space:]]+//; s/[[:space:]]*\([^)]+\)[[:space:]]*$//')
    m_epoch=$(parse_time_input "$time_part" "$timezone")

    if [ -z "$m_epoch" ]; then
        return 1
    fi

    TARGET_TIMEZONE="$timezone"
    TARGET_EPOCH=$((m_epoch + EXTRA_WAIT))
    info "从${source_label}解析到重置时间: ${BOLD}${time_part}${RESET} ${DIM}(${TARGET_TIMEZONE})${RESET} → ${BOLD}$(format_epoch_in_timezone "$m_epoch" '+%Y-%m-%d %H:%M:%S' "$TARGET_TIMEZONE")${RESET}"
    info "默认 Claude CLI 自动启动时间: ${BOLD}$(format_epoch_in_timezone "$TARGET_EPOCH" '+%Y-%m-%d %H:%M:%S' "$TARGET_TIMEZONE")${RESET}（含 $(format_duration "$EXTRA_WAIT") 缓冲）"
    return 0
}

# ── 从输出中自动解析重置时间（如 "resets 3pm (Asia/Shanghai)"）─────────
auto_parse_reset_time() {
    local reset_str
    reset_str=$(grep -ioE "$RESET_TIME_PATTERN" "$OUTPUT_FILE" | tail -1 || true)

    if [ -z "$reset_str" ]; then
        return 1
    fi

    prepare_recovery_from_reset_text "输出" "$reset_str"
}

# ── 从给定文本中自动解析重置时间（交互模式探针输出用）─────────────────
# $1=text
auto_parse_reset_time_from_text() {
    local text=$1
    local reset_str
    reset_str=$(printf '%s\n' "$text" | grep -ioE "$RESET_TIME_PATTERN" | tail -1 || true)

    if [ -z "$reset_str" ]; then
        return 1
    fi

    prepare_recovery_from_reset_text "探针" "$reset_str"
}

confirm_recovery_plan() {
    local default_epoch=$1
    local timezone=$2
    local cmd_preview=$3
    local min_start_text min_start_date
    min_start_text=$(format_epoch_ampm "$default_epoch" "$timezone")
    min_start_date=$(format_epoch_in_timezone "$default_epoch" '+%Y-%m-%d' "$timezone")

    while true; do
        local default_text recovery_input recovery_epoch confirm_text confirm_date user_choice=""
        default_text=$(format_epoch_ampm "$default_epoch" "$timezone")

        echo ""
        echo -e "  ${YELLOW}Claude CLI 自动启动时间已自动填充，可修改后确认：${RESET}"
        read_with_prefill "  Claude CLI 自动启动时间 (${timezone}, 例如 9am, 3:30pm): " "$default_text" recovery_input

        recovery_epoch=$(parse_recovery_time_input "$recovery_input" "$timezone")
        if [ -z "$recovery_epoch" ]; then
            warn "无法解析时间，请输入如 9am 或 3:30pm"
            continue
        fi
        if (( recovery_epoch < default_epoch )); then
            warn "时间不能早于 Claude 官方恢复时间：${BOLD}${min_start_text}${RESET} ${DIM}(${timezone}, ${min_start_date})${RESET}"
            continue
        fi

        TARGET_EPOCH=$recovery_epoch
        TARGET_TIMEZONE="$timezone"
        confirm_text=$(format_epoch_ampm "$TARGET_EPOCH" "$TARGET_TIMEZONE")
        confirm_date=$(format_epoch_in_timezone "$TARGET_EPOCH" '+%Y-%m-%d' "$TARGET_TIMEZONE")

        echo ""
        echo -e "  ${DIM}Claude CLI 自动启动时间:${RESET} ${BOLD}${confirm_text}${RESET} ${DIM}(${TARGET_TIMEZONE}, ${confirm_date})${RESET}"
        echo -e "  ${DIM}CLAUDE 参数:${RESET} ${BOLD}${cmd_preview}${RESET}"
        read -r -p "  确认等待并继续执行？[Y（确认）/n（重新输入）/q（退出脚本）]: " user_choice

        case "$user_choice" in
            ""|y|Y) return 0 ;;
            n|N)    continue ;;
            q|Q)
                warn "用户取消恢复流程，退出脚本"
                exit 130
                ;;
            *) warn "无效输入，请重新确认" ;;
        esac
    done
}

# ── 倒计时 ─────────────────────────────────────────────────────────────
countdown_wait() {
    local target_epoch=$1
    local reason=$2

    echo ""
    info "${BOLD}${reason}${RESET}"
    info "预计 Claude CLI 自动启动时间: ${CYAN}$(format_epoch_in_timezone "$target_epoch" '+%Y-%m-%d %H:%M:%S' "$TARGET_TIMEZONE")${RESET} ${DIM}(${TARGET_TIMEZONE})${RESET}"
    info "按 ${YELLOW}Ctrl+C${RESET} 可随时取消等待"
    echo ""

    while true; do
        local now_ts remaining fmt
        now_ts=$(date +%s)
        remaining=$((target_epoch - now_ts))

        if (( remaining <= 0 )); then
            break
        fi

        fmt=$(format_duration "$remaining")
        printf "\r  ${CYAN}⏳ 剩余等待时间: ${BOLD}%-20s${RESET}" "$fmt"
        sleep 1
    done
    printf "\r  ${GREEN}✓  等待完成！                        ${RESET}\n"
    echo ""
}

# ── 从捕获的输出中检测限流（非交互模式用）─────────────────────────────
# 返回值: 0=限流, 1=未限流
check_output_for_limit() {
    if grep -qiE "$LIMIT_PATTERN" "$OUTPUT_FILE" 2>/dev/null; then
        local matched_line matched_preview
        matched_line=$(grep -iE "$LIMIT_PATTERN" "$OUTPUT_FILE" | tail -1 || true)
        matched_preview=$(echo "$matched_line" | cut -c1-100)
        LAST_LIMIT_OUTPUT="$matched_line"
        warn "检测到限流: ${DIM}${matched_preview}${RESET}"
        return 0
    fi
    return 1
}

# ── 探针检测限流（交互模式用）─────────────────────────────────────────
# 返回值: 0=限流, 1=正常, 2=探针失败(无法判断)
check_rate_limit_probe() {
    info "🔍 正在探测 Claude 额度状态..."

    local probe_output probe_exit=0
    probe_output=$("$CLAUDE_BIN" -p "say ok" --max-turns 1 --output-format text 2>&1) || probe_exit=$?

    if echo "$probe_output" | grep -qiE "$LIMIT_PATTERN"; then
        LAST_LIMIT_OUTPUT="$probe_output"
        warn "探测到限流: ${DIM}$(echo "$probe_output" | grep -iE "$LIMIT_PATTERN" | tail -1 | cut -c1-100)${RESET}"
        return 0
    fi

    if (( probe_exit == 0 )) && [ -n "$probe_output" ]; then
        success "Claude 额度正常"
        return 1
    fi

    warn "探针异常 (exit=$probe_exit)，无法自动判断"
    return 2
}

# ── 运行 Claude：非交互模式（-p，输出通过 tee 捕获）──────────────────
RUN_EXIT_CODE=0
run_claude_print() {
    RUN_EXIT_CODE=0
    > "$OUTPUT_FILE"

    "$CLAUDE_BIN" -p --dangerously-skip-permissions "$@" 2>&1 | tee "$OUTPUT_FILE" || true
    RUN_EXIT_CODE=${PIPESTATUS[0]}
}

# ── 运行 Claude：交互模式（TUI）─────────────────────────────────────
run_claude_interactive() {
    RUN_EXIT_CODE=0

    "$CLAUDE_BIN" "$@" || RUN_EXIT_CODE=$?
}

# ─── 清理 ──────────────────────────────────────────────────────────────
remove_output_file() {
    rm -f "$OUTPUT_FILE"
}

cleanup() {
    echo ""
    warn "用户中断，退出脚本"
    remove_output_file
    exit 130
}
trap cleanup INT TERM
trap remove_output_file EXIT

# ─── 限流后处理：确定等待时间 & 倒计时 ────────────────────────────────
# $1=模式 ("print" 或 "interactive"), $2=下一次执行的 CLAUDE 参数预览
handle_rate_limit() {
    local mode=${1:-interactive}
    local next_cmd_preview=${2:-}
    local default_epoch default_timezone

    # 清空输入缓冲区残留字符
    while read -r -t 0 _flush; do :; done

    if [[ "$mode" == "print" ]]; then
        if auto_parse_reset_time; then
            default_epoch=$TARGET_EPOCH
            default_timezone=$TARGET_TIMEZONE
        else
            default_timezone="$SYSTEM_TIMEZONE"
            default_epoch=$(( $(date +%s) + 14400 + EXTRA_WAIT ))
            warn "无法从输出中自动解析重置时间，使用系统时区 ${BOLD}${default_timezone}${RESET} 并默认等待 4 小时"
        fi
    else
        if auto_parse_reset_time_from_text "$LAST_LIMIT_OUTPUT"; then
            default_epoch=$TARGET_EPOCH
            default_timezone=$TARGET_TIMEZONE
        else
            default_timezone="$SYSTEM_TIMEZONE"
            default_epoch=$(( $(date +%s) + 14400 + EXTRA_WAIT ))
            warn "无法从探针输出自动解析重置时间，使用系统时区 ${BOLD}${default_timezone}${RESET} 并默认等待 4 小时"
        fi
    fi

    confirm_recovery_plan "$default_epoch" "$default_timezone" "$next_cmd_preview"
    countdown_wait "$TARGET_EPOCH" "等待额度刷新..."
    success "额度应该已经刷新，准备恢复对话..."
    sleep 3
}

# ═══════════════════════════════════════════════════════════════════════
# 非交互模式主循环
# ═══════════════════════════════════════════════════════════════════════
main_print() {
    local user_args=("$@")
    local is_resume_run=false
    local resume_cmd_preview
    resume_cmd_preview=$(format_command_preview -p --dangerously-skip-permissions --continue "$RESUME_PROMPT")

    while true; do
        LAST_LIMIT_OUTPUT=""

        if ! $is_resume_run; then
            if (( ${#user_args[@]} > 0 )); then
                info "🚀 启动 Claude: ${BOLD}$(format_command_preview -p --dangerously-skip-permissions "${user_args[@]}")${RESET}"
                echo ""
                run_claude_print "${user_args[@]}"
            else
                info "🚀 启动 Claude（继续上次对话）: ${BOLD}${resume_cmd_preview}${RESET}"
                echo ""
                run_claude_print --continue "$RESUME_PROMPT"
            fi
        else
            info "🔄 恢复对话: ${BOLD}${resume_cmd_preview}${RESET}"
            echo ""
            run_claude_print --continue "$RESUME_PROMPT"
        fi

        echo ""
        info "Claude 退出（退出码: ${RUN_EXIT_CODE}）"

        # 直接从输出检测限流
        if check_output_for_limit; then
            warn "确认额度耗尽，进入等待流程"
        else
            if (( RUN_EXIT_CODE == 0 )); then
                success "Claude 正常完成 ✨"
                rm -f "$OUTPUT_FILE"
                exit 0
            fi
            echo -e "  ${YELLOW}未检测到限流，但退出码非零 (${RUN_EXIT_CODE})。是否仍要等待恢复？${RESET}"
            echo -e "  ${DIM}[y] 等待恢复  [N] 退出脚本  [直接回车默认 N]${RESET}"
            local user_choice=""
            read -r -t 20 -p "  请选择 [y/N]: " user_choice || user_choice=""

            if [[ "$user_choice" != "y" && "$user_choice" != "Y" ]]; then
                warn "退出脚本 (退出码: $RUN_EXIT_CODE)"
                rm -f "$OUTPUT_FILE"
                exit "$RUN_EXIT_CODE"
            fi
        fi

        is_resume_run=true
        handle_rate_limit print "$resume_cmd_preview"
    done
}

# ═══════════════════════════════════════════════════════════════════════
# 交互模式主循环
# ═══════════════════════════════════════════════════════════════════════
main_interactive() {
    local user_args=("$@")
    local is_resume_run=false
    local resume_cmd_preview
    resume_cmd_preview=$(format_command_preview --continue)

    echo -e "  ${DIM}💡 当看到 \"You've hit your limit\" 提示后，${RESET}"
    echo -e "  ${DIM}   请退出 Claude（Ctrl+C 或 /exit），脚本会自动探测限流并等待恢复${RESET}"
    echo ""

    while true; do
        LAST_LIMIT_OUTPUT=""

        if ! $is_resume_run; then
            if (( ${#user_args[@]} > 0 )); then
                info "🚀 启动 Claude CLI: ${BOLD}$(format_command_preview "${user_args[@]}")${RESET}"
                echo ""
                run_claude_interactive "${user_args[@]}"
            else
                info "🚀 启动 Claude CLI（继续上次对话）: ${BOLD}${resume_cmd_preview}${RESET}"
                echo ""
                run_claude_interactive --continue
            fi
        else
            info "🔄 恢复对话: ${BOLD}${resume_cmd_preview}${RESET}"
            echo ""
            run_claude_interactive --continue
        fi

        echo ""

        # 探针检测限流
        local probe_result=0
        if check_rate_limit_probe; then
            probe_result=0
        else
            probe_result=$?
        fi

        if (( probe_result == 1 )); then
            # Claude 额度正常
            echo -e "  ${GREEN}Claude 额度正常${RESET}，Claude 非因限流退出（退出码: ${RUN_EXIT_CODE}）"
            echo -e "  ${DIM}[Y] 继续对话  [n] 退出脚本  [w] 仍然等待恢复  [直接回车默认 y]${RESET}"
            local user_choice=""
            read -r -t 20 -p "  请选择 [Y/n/w]: " user_choice || user_choice=""

            if [[ "$user_choice" == "n" || "$user_choice" == "N" ]]; then
                if (( RUN_EXIT_CODE == 0 )); then
                    success "Claude CLI 正常退出 ✨"
                else
                    warn "Claude CLI 退出 (退出码: $RUN_EXIT_CODE)"
                fi
                exit "$RUN_EXIT_CODE"
            elif [[ "$user_choice" == "w" || "$user_choice" == "W" ]]; then
                : # 继续进入等待流程
            else
                is_resume_run=true
                continue
            fi

        elif (( probe_result == 2 )); then
            # 探针失败，回退手动确认
            echo -e "  ${YELLOW}Claude 已退出（退出码: ${RUN_EXIT_CODE}）。是否因为额度耗尽？${RESET}"
            echo -e "  ${DIM}[Y] 是，等待恢复  [n] 否，退出脚本  [直接回车默认 y]${RESET}"
            local user_choice=""
            read -r -t 20 -p "  请选择 [Y/n]: " user_choice || user_choice=""

            if [[ "$user_choice" == "n" || "$user_choice" == "N" ]]; then
                if (( RUN_EXIT_CODE == 0 )); then
                    success "Claude CLI 正常退出 ✨"
                else
                    warn "Claude CLI 退出 (退出码: $RUN_EXIT_CODE)"
                fi
                exit "$RUN_EXIT_CODE"
            fi
        else
            # 确认限流
            warn "确认额度耗尽，进入等待流程"
        fi

        is_resume_run=true
        handle_rate_limit interactive "$resume_cmd_preview"
    done
}

# ═══════════════════════════════════════════════════════════════════════
# 帮助信息
# ═══════════════════════════════════════════════════════════════════════
show_help() {
    echo -e "${BOLD}claude-auto-resume.sh${RESET} - Claude CLI 额度耗尽自动等待 & 恢复脚本"
    echo ""
    echo -e "${BOLD}${CYAN}用法:${RESET}"
    echo -e "  ./claude-auto-resume.sh [选项] [prompt]"
    echo ""
    echo -e "${BOLD}${CYAN}选项:${RESET}"
    echo -e "  ${BOLD}-p, --print${RESET}       非交互模式（使用 -p --dangerously-skip-permissions 运行）"
    echo -e "                    输出直接到 stdout，自动从输出中检测限流"
    echo -e "  ${BOLD}-h, --help${RESET}        显示此帮助信息"
    echo ""
    echo -e "  不带 -p 时默认使用${BOLD}交互模式${RESET}（TUI），退出后通过探针请求检测限流"
    echo ""
    echo -e "${BOLD}${CYAN}示例:${RESET}"
    echo -e "  ./claude-auto-resume.sh                          交互模式，继续上次对话"
    echo -e "  ./claude-auto-resume.sh \"帮我重构这个项目\"       交互模式，指定 prompt"
    echo -e "  ./claude-auto-resume.sh -p                       非交互模式，继续上次对话"
    echo -e "  ./claude-auto-resume.sh -p \"帮我重构这个项目\"    非交互模式，指定 prompt"
    echo ""
    echo -e "${BOLD}${CYAN}两种模式对比:${RESET}"
    echo -e "  ${BOLD}交互模式（默认）${RESET}"
    echo -e "    · 完整 TUI 体验，支持补全、工具确认等"
    echo -e "    · 退出后发送探针请求检测限流（消耗极少 token）"
    echo -e "    · 探针失败时回退到手动确认"
    echo ""
    echo -e "  ${BOLD}非交互模式 (-p)${RESET}"
    echo -e "    · 输出直接到 stdout，适合管道和自动化"
    echo -e "    · 直接从实际输出 grep 限流关键词，零额外消耗"
    echo -e "    · 自动跳过所有权限确认（--dangerously-skip-permissions）"
    echo ""
    echo -e "${BOLD}${CYAN}环境变量:${RESET}"
    echo -e "  CLAUDE_EXTRA_WAIT      额度恢复后额外等待秒数（默认: 60）"
    echo -e "  CLAUDE_BIN             claude 可执行文件路径（默认: claude）"
    echo -e "  CLAUDE_RESUME_PROMPT   非交互模式恢复对话时的 prompt（默认: 继续之前的任务）"
    echo ""
    echo -e "${BOLD}${CYAN}工作原理:${RESET}"
    echo -e "  1. 启动 Claude CLI 执行任务"
    echo -e "  2. Claude 退出后自动检测是否因限流退出"
    echo -e "  3. 若确认限流，自动填充 Claude CLI 自动启动时间（含时区）并二次确认"
    echo -e "  4. 展示下一次 CLAUDE 命令参数，确认后倒计时等待"
    echo -e "  5. 等待结束后自动 --continue 恢复对话（循环直到任务完成）"
}

# ═══════════════════════════════════════════════════════════════════════
# 入口
# ═══════════════════════════════════════════════════════════════════════
main() {
    # 解析参数
    local args=()
    for arg in "$@"; do
        case "$arg" in
            -p|--print) PRINT_MODE=true ;;
            -h|--help)  show_help; exit 0 ;;
            *)          args+=("$arg") ;;
        esac
    done

    echo ""
    echo -e "${BOLD}${CYAN}╔══════════════════════════════════════════════════╗${RESET}"
    echo -e "${BOLD}${CYAN}║     Claude CLI Auto-Resume Script 🤖            ║${RESET}"
    if $PRINT_MODE; then
    echo -e "${BOLD}${CYAN}║     非交互模式 · 自动检测限流 · 自动恢复        ║${RESET}"
    else
    echo -e "${BOLD}${CYAN}║     交互模式 · 探针检测限流 · 自动恢复          ║${RESET}"
    fi
    echo -e "${BOLD}${CYAN}╚══════════════════════════════════════════════════╝${RESET}"
    echo ""

    if $PRINT_MODE; then
        info "模式: ${BOLD}非交互 (-p --dangerously-skip-permissions)${RESET}"
    else
        info "模式: ${BOLD}交互 (TUI + 探针检测)${RESET}"
    fi
    info "系统时区: ${BOLD}${SYSTEM_TIMEZONE}${RESET}"
    info "恢复循环: ${BOLD}持续循环（无重试上限）${RESET}"
    info "恢复缓冲: ${BOLD}$(format_duration "$EXTRA_WAIT")${RESET}"
    echo ""

    if $PRINT_MODE; then
        main_print "${args[@]+"${args[@]}"}"
    else
        main_interactive "${args[@]+"${args[@]}"}"
    fi
}

main "$@"
