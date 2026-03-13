# Claude CLI 限流等待与额度恢复后自动启动脚本

## 简介

当 Claude CLI 出现限流提示（例如 `You've hit your limit · resets 12pm (Asia/Shanghai)`）时，这套脚本会：

1. 解析 Claude 官方恢复时间
2. 计算 `Claude CLI 自动启动时间 = 官方恢复时间 + 缓冲`
3. 到点后自动继续执行

包含两个脚本：

| 脚本 | 模式 | 场景 |
|------|------|------|
| `claude-auto-resume.sh` | 交互 + 非交互（`-p`） | 终端内人工协作（推荐） |
| `claude-bg-resume.sh` | 后台非交互 | 无人值守任务 |

---

## 快速开始

### 1) 赋予执行权限

```bash
chmod +x ~/.claude/shell-scripts/claude-auto-resume.sh
chmod +x ~/.claude/shell-scripts/claude-bg-resume.sh
```

### 2) 交互脚本（推荐）

```bash
# 继续上次对话（交互模式）
bash ~/.claude/shell-scripts/claude-auto-resume.sh

# 带 prompt 启动（交互模式）
bash ~/.claude/shell-scripts/claude-auto-resume.sh "帮我重构这个项目"

# 非交互 print 模式
bash ~/.claude/shell-scripts/claude-auto-resume.sh -p "帮我重构这个项目"
```

### 3) 后台脚本

```bash
# 后台执行
nohup bash ~/.claude/shell-scripts/claude-bg-resume.sh "完成剩余重构" &

# 查看日志
tail -f ~/.claude/logs/claude-bg-*.log
```

---

## `claude -p` 是什么

`-p` 是 print 模式（非交互）：

1. 不进入 TUI 聊天界面
2. 执行一次请求并输出到 stdout
3. 输出后退出，适合脚本和自动化

---

## 最新行为说明

### `claude-auto-resume.sh`

1. 支持交互模式（默认）和 `-p` 非交互模式
2. 检测到限流后，自动填充“Claude CLI 自动启动时间”
3. 输入框可编辑，示例格式：`9am`、`3:30pm`
4. 时区优先取限流信息中的时区；未提供时区则用系统时区
5. 会展示下一次 CLAUDE 命令参数供确认
6. 自动启动时间不允许早于 Claude 官方恢复时间（含缓冲）
7. 恢复循环为持续循环（无重试上限）

确认提示含义：

- `Y（确认）`：按当前时间等待并继续
- `n（重新输入）`：回到输入框重填自动启动时间
- `q（退出脚本）`：立即退出

### `claude-bg-resume.sh`

1. 后台运行，自动检测限流并等待
2. 解析官方恢复时间与时区，计算自动启动时间
3. 若无法解析恢复时间，则回退为“系统时区 + 默认等待 4 小时 + 缓冲”
4. 日志中会记录下一次 CLAUDE 命令参数
5. 恢复循环为持续循环（无重试上限）

---

## 环境变量

### 交互脚本 `claude-auto-resume.sh`

| 变量 | 默认值 | 说明 |
|------|--------|------|
| `CLAUDE_EXTRA_WAIT` | `60` 秒 | 官方恢复时间后的额外缓冲 |
| `CLAUDE_BIN` | `claude` | Claude CLI 可执行文件 |
| `CLAUDE_RESUME_PROMPT` | `继续之前的任务` | 非交互恢复时使用的 prompt |

### 后台脚本 `claude-bg-resume.sh`

| 变量 | 默认值 | 说明 |
|------|--------|------|
| `CLAUDE_EXTRA_WAIT` | `120` 秒 | 官方恢复时间后的额外缓冲 |
| `CLAUDE_BIN` | `claude` | Claude CLI 可执行文件 |
| `CLAUDE_WORK_DIR` | 当前目录 | Claude 执行目录 |
| `CLAUDE_LOG_DIR` | `~/.claude/logs` | 日志目录 |
| `CLAUDE_RESUME_PROMPT` | `继续之前的任务` | 恢复时 `--continue` 使用的 prompt |

---

## 日志

默认日志目录：`~/.claude/logs/`

| 日志文件 | 来源 |
|----------|------|
| `claude-auto-resume.log` | `claude-auto-resume.sh`（追加写入） |
| `claude-bg-YYYYMMDD-HHMMSS.log` | `claude-bg-resume.sh`（每次运行一个新文件） |

---

## 常用示例

```bash
# 交互模式 + 5 分钟缓冲
CLAUDE_EXTRA_WAIT=300 bash ~/.claude/shell-scripts/claude-auto-resume.sh

# 后台模式 + 指定工作目录
CLAUDE_WORK_DIR=~/project \
nohup bash ~/.claude/shell-scripts/claude-bg-resume.sh "继续修复测试失败" &
```
