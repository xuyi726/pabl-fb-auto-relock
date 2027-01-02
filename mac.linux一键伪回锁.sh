#!/usr/bin/env bash
# ==============================================================================
# PABL-FB 自动化伪回锁一键脚本（macOS / Linux 版，完全兼容 macOS 自带 Bash 3.2）
# 原作者: coolapk@WASD_Destroy (https://github.com/WASDDestroy/post-abl-fastboot)
# 二改及封装自动化脚本: coolapk@許憶 (https://github.com/xuyi726/pabl-fb-auto-relock)
# 合作者: coolapk@小鑫不会玩机呀 (https://github.com/xiaoxin-creator)
# 本脚本完全免费开源，严禁使用此脚本给他人收费代刷！
# ==============================================================================

set -u
set -o pipefail

WINDOW_TITLE="原作者coolapk@WASD_Destroy 二改及封装自动化脚本coolapk@許憶 合作者:coolapk@小鑫不会玩机呀 此脚本已在github开源"
REPO_URL="https://github.com/xuyi726/pabl-fb-auto-relock"
UPSTREAM_URL="https://github.com/WASDDestroy/post-abl-fastboot"
UPDATE_JSON_URL="https://raw.githubusercontent.com/WASDDestroy/post-abl-fastboot/main/update.json"
NIGHTLY_SUMS_URL="https://github.com/WASDDestroy/post-abl-fastboot/releases/download/nightly/SHA256SUMS.txt"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CORE_PY="$SCRIPT_DIR/scripts/pabl_core.py"
DOWNLOAD_DIR="$SCRIPT_DIR/downloads"
BACKUPS_ROOT="$SCRIPT_DIR/backups"
OLD_ABL_XBL_DIR="$SCRIPT_DIR/old_abl_xbl"

OS_TYPE="$(uname -s)"
if [ "$OS_TYPE" = "Darwin" ]; then
    TOOLS_DIR="$SCRIPT_DIR/platform-tools-mac"
    PT_ZIP_NAME="platform-tools-latest-darwin.zip"
else
    TOOLS_DIR="$SCRIPT_DIR/platform-tools-linux"
    PT_ZIP_NAME="platform-tools-latest-linux.zip"
fi

mkdir -p "$DOWNLOAD_DIR" "$BACKUPS_ROOT"

# CLI 参数
OPT_MENU=0
OPT_RESTORE=0
OPT_FLASH_ABL=0
OPT_DRY_RUN=0
OPT_MIRROR=""
OPT_SERIAL=""
OPT_LOCAL_IMG=""

while [ $# -gt 0 ]; do
    case "$1" in
        --menu|-m)          OPT_MENU=1 ;;
        --restore|-r)       OPT_RESTORE=1 ;;
        --flash-abl-xbl)    OPT_FLASH_ABL=1 ;;
        --dry-run)          OPT_DRY_RUN=1 ;;
        --mirror)           shift; OPT_MIRROR="${1:-}" ;;
        --serial|-s)        shift; OPT_SERIAL="${1:-}" ;;
        --local-img)        shift; OPT_LOCAL_IMG="${1:-}" ;;
        --help|-h)
            echo "用法: bash mac.linux一键伪回锁.sh [--restore] [--flash-abl-xbl] [--menu] [--dry-run] [--mirror URL] [--serial ID] [--local-img PATH]"
            exit 0
            ;;
        *)
            echo "[!] 忽略未知参数: $1"
            ;;
    esac
    shift || true
done

# 颜色定义
C_RESET='\033[0m'
C_RED='\033[1;31m'
C_GREEN='\033[1;32m'
C_YELLOW='\033[1;33m'
C_CYAN='\033[1;36m'
C_GRAY='\033[0;37m'

LOG_FILE=""
DEVICE_MODIFIED=0
CURRENT_BACKUP_DIR=""
ADB_BIN=""
FASTBOOT_BIN=""

set_window_title() {
    printf '\033]0;%s\007\033]1;%s\007\033]2;%s\007' "$WINDOW_TITLE" "$WINDOW_TITLE" "$WINDOW_TITLE"
}

log_line() {
    if [ -n "$LOG_FILE" ]; then
        printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" >> "$LOG_FILE" 2>/dev/null || true
    fi
}

info() { printf "${C_CYAN}[*] %s${C_RESET}\n" "$1"; log_line "INFO: $1"; }
ok()   { printf "${C_GREEN}[+] %s${C_RESET}\n" "$1"; log_line "OK: $1"; }
warn() { printf "${C_YELLOW}[!] %s${C_RESET}\n" "$1"; log_line "WARN: $1"; }
err()  { printf "${C_RED}[X] %s${C_RESET}\n" "$1"; log_line "ERROR: $1"; }

to_lower() {
    printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

to_upper() {
    printf '%s' "$1" | tr '[:lower:]' '[:upper:]'
}

json_get() {
    local json_str="$1"
    local expr="$2"
    python3 -c '
import json, sys
data = json.loads(sys.argv[1])
keys = sys.argv[2].split(".")
cur = data
for k in keys:
    if isinstance(cur, dict):
        cur = cur.get(k, "")
    elif isinstance(cur, list) and k.isdigit():
        cur = cur[int(k)]
    else:
        cur = ""
        break
if isinstance(cur, bool):
    print("true" if cur else "false")
elif cur is None:
    print("")
elif isinstance(cur, (dict, list)):
    print(json.dumps(cur, ensure_ascii=False))
else:
    print(cur)
' "$json_str" "$expr"
}

show_failure_advice() {
    local msg="$1"
    echo ""
    printf "${C_RED}================================================================================${C_RESET}\n"
    printf "${C_RED}【操作中断 / 失败提示与应对方案】${C_RESET}\n"
    printf "${C_YELLOW}错误详情: %s${C_RESET}\n" "$msg"
    printf "${C_RED}--------------------------------------------------------------------------------${C_RESET}\n"
    if [ "$DEVICE_MODIFIED" -eq 0 ]; then
        printf "${C_GREEN}[OK] 手机安全状态: 【未修改任何分区】！您的手机未被更改，放心吧，老铁。${C_RESET}\n"
        printf "${C_CYAN}排查建议:${C_RESET}\n"
        echo "  1. 若提示无 Root：请先在 KernelSU / Magisk / APatch 授予 Shell(ADB) Root 权限，或进入 Fastboot 模式运行。"
        echo "  2. 若提示下载失败：可加国内加速前缀重跑，例如: bash mac.linux一键伪回锁.sh --mirror https://gh-proxy.com"
        echo "  3. 若提示 OTA 未完成：请先重启手机使系统更新生效后再运行。"
        echo "  4. 若提示电量不足：请先充电至 20% 以上再执行。"
    else
        printf "${C_RED}[警告] 手机安全状态: 写盘阶段发生中断！请勿立刻拔线或盲目重启！${C_RESET}\n"
        if [ -n "$CURRENT_BACKUP_DIR" ]; then
            printf "${C_YELLOW}请立即查看已自动生成的详细救援指南:${C_RESET}\n"
            echo "  $CURRENT_BACKUP_DIR/失败救援指南.txt"
        fi
        printf "${C_YELLOW}若手机仍在线，请使用 bash mac.linux一键伪回锁.sh --restore 按『先 GPT 后 boot』顺序恢复原厂备份！${C_RESET}\n"
    fi
    if [ -n "$LOG_FILE" ]; then
        echo "完整运行日志: $LOG_FILE"
    fi
    printf "${C_RED}================================================================================${C_RESET}\n"
}

die() {
    local msg="$1"
    err "$msg"
    show_failure_advice "$msg"
    echo ""
    read -r -p "请仔细阅读上方提示后按回车键退出..." _ || true
    exit 1
}

# ==============================================================================
# 1. 环境前置检查（python3 / curl / unzip + platform-tools）
# ==============================================================================
check_base_deps() {
    if [ ! -f "$CORE_PY" ]; then
        die "未找到核心辅助文件: $CORE_PY，请完整解压整个仓库后再运行！"
    fi
    if ! command -v python3 >/dev/null 2>&1; then
        die "未检测到 python3！在 macOS 上请先运行 xcode-select --install 或从官网安装 Python 3。"
    fi
}

http_download() {
    local url="$1"
    local outfile="$2"
    local timeout_sec="${3:-60}"
    local range_spec="${4:-}"
    local conn_timeout="${5:-15}"
    if command -v curl >/dev/null 2>&1; then
        if [ -n "$range_spec" ]; then
            local http_code
            http_code="$(curl -fL --progress-bar --connect-timeout "$conn_timeout" --speed-time 15 --speed-limit 4096 --max-time "$timeout_sec" -r "$range_spec" -w '%{http_code}' -A "pabl-fb-auto-relock/3.0.6" -o "$outfile" "$url" || true)"
            [ "$http_code" = "206" ]
            return $?
        fi
        if [ "$conn_timeout" -le 8 ]; then
            curl -fsSL --connect-timeout "$conn_timeout" --max-time "$timeout_sec" -A "pabl-fb-auto-relock/3.1" -o "$outfile" "$url" 2>/dev/null
            return $?
        fi
        curl -fL --progress-bar --connect-timeout "$conn_timeout" --speed-time 15 --speed-limit 4096 --max-time "$timeout_sec" -A "pabl-fb-auto-relock/3.0.6" -o "$outfile" "$url"
        return $?
    fi
    python3 -c '
import sys, urllib.request
url, out, t, rng = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4]
hdrs = {"User-Agent": "pabl-fb-auto-relock/3.1"}
if rng: hdrs["Range"] = f"bytes={rng}"
req = urllib.request.Request(url, headers=hdrs)
with urllib.request.urlopen(req, timeout=t) as r, open(out, "wb") as f:
    if rng and getattr(r, "status", 200) != 206:
        sys.exit(2)
    while True:
        chunk = r.read(65536)
        if not chunk: break
        f.write(chunk)
' "$url" "$outfile" "$timeout_sec" "$range_spec" 2>/dev/null
}

ensure_platform_tools() {
    if [ -x "$TOOLS_DIR/adb" ] && [ -x "$TOOLS_DIR/fastboot" ]; then
        ADB_BIN="$TOOLS_DIR/adb"
        FASTBOOT_BIN="$TOOLS_DIR/fastboot"
        ok "已加载内置 platform-tools: $TOOLS_DIR"
        return 0
    fi
    if [ -x "$SCRIPT_DIR/platform-tools/adb" ] && [ -x "$SCRIPT_DIR/platform-tools/fastboot" ]; then
        ADB_BIN="$SCRIPT_DIR/platform-tools/adb"
        FASTBOOT_BIN="$SCRIPT_DIR/platform-tools/fastboot"
        ok "已加载同目录 platform-tools: $SCRIPT_DIR/platform-tools"
        return 0
    fi
    if command -v adb >/dev/null 2>&1 && command -v fastboot >/dev/null 2>&1; then
        ADB_BIN="$(command -v adb)"
        FASTBOOT_BIN="$(command -v fastboot)"
        ok "已加载系统 PATH 中的 ADB/Fastboot: $(dirname "$ADB_BIN")"
        return 0
    fi

    warn "未检测到 adb / fastboot，正在自动下载 Google 官方 platform-tools ($OS_TYPE)..."
    local zip_path="$DOWNLOAD_DIR/$PT_ZIP_NAME"
    local dl_ok=0
    local u
    for u in "https://dl.google.com/android/repository/$PT_ZIP_NAME" \
             "https://googledownloads.cn/android/repository/$PT_ZIP_NAME"; do
        info "下载 platform-tools: $u"
        if http_download "$u" "$zip_path" 180; then
            dl_ok=1
            break
        fi
        warn "下载失败，切换备用地址..."
    done
    if [ "$dl_ok" -ne 1 ]; then
        die "无法自动下载 Google platform-tools！在 macOS 上也可以通过 brew install android-platform-tools 安装，或手动解压到 $TOOLS_DIR"
    fi

    info "正在解压 platform-tools..."
    local tmp_ext="$DOWNLOAD_DIR/.pt_extract"
    rm -rf "$tmp_ext" "$TOOLS_DIR"
    mkdir -p "$tmp_ext"
    python3 -c '
import sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as z:
    z.extractall(sys.argv[2])
' "$zip_path" "$tmp_ext"
    mv "$tmp_ext/platform-tools" "$TOOLS_DIR"
    rm -rf "$tmp_ext"
    chmod +x "$TOOLS_DIR/adb" "$TOOLS_DIR/fastboot" 2>/dev/null || true
    # macOS 移除下载隔离属性，防止 Gatekeeper 拦截
    if [ "$OS_TYPE" = "Darwin" ] && command -v xattr >/dev/null 2>&1; then
        xattr -dr com.apple.quarantine "$TOOLS_DIR" 2>/dev/null || true
    fi
    if [ -x "$TOOLS_DIR/adb" ] && [ -x "$TOOLS_DIR/fastboot" ]; then
        ADB_BIN="$TOOLS_DIR/adb"
        FASTBOOT_BIN="$TOOLS_DIR/fastboot"
        ok "platform-tools 自动配置完成！"
        return 0
    fi
    die "platform-tools 解压异常，请手动安装 adb / fastboot。"
}

# ==============================================================================
# 2. 官方 manifest 拉取（含多镜像加速 + v3.0.0 离线兜底）与多节点下载校验
# ==============================================================================
MANIFEST_FILE="$DOWNLOAD_DIR/update_latest.json"
NIGHTLY_SUMS_FILE="$DOWNLOAD_DIR/nightly_sha256sums.txt"
MANIFEST_SOURCE=""

write_fallback_manifest() {
    cat > "$MANIFEST_FILE" <<'EOF'
{
  "schemaVersion": 2,
  "version": "v3.0.0",
  "versionCode": 235,
  "zipUrl": "https://github.com/WASDDestroy/post-abl-fastboot/releases/download/v3.0.0/pabl_ota_bridge.zip",
  "devices": {
    "sm8750/lenovo-tb522": {
      "version": "v3.0.0",
      "versionCode": 235,
      "imgUrl": "https://github.com/WASDDestroy/post-abl-fastboot/releases/download/v3.0.0/PABL-FB_TB522_20261226.img",
      "sha256": "b0b27ab9144bcb25c73e55669d9fd0d94b3847b362f69bb37684d6b0ef2461ed",
      "aliases": ["mojito", "TB522FU", "lenovo-tb522"]
    },
    "sm8750/xiaomi-haotian": {
      "version": "v3.0.0",
      "versionCode": 235,
      "imgUrl": "https://github.com/WASDDestroy/post-abl-fastboot/releases/download/v3.0.0/PABL-FB_HAOTIAN_20261226.img",
      "sha256": "45e3a2e149e4984254a2210864bd5162bb2f497e04746495d6a63842848ccd29",
      "aliases": ["haotian", "24101PNB7C", "2410DPN6CC", "Xiaomi 15 Pro", "xiaomi-haotian"]
    },
    "sm8750/xiaomi-dada": {
      "version": "v3.0.0",
      "versionCode": 235,
      "imgUrl": "https://github.com/WASDDestroy/post-abl-fastboot/releases/download/v3.0.0/PABL-FB_DADA_20261226.img",
      "sha256": "4174fd6397a3f0d377ceea5e6b8cfbf9b1fa38b3557793fb34ad97dbd757c08b",
      "aliases": ["dada", "24129PN74C", "24129PN74G", "24129PN74I", "Xiaomi 15", "xiaomi-dada"]
    },
    "sm8750/xiaomi-warsaw": {
      "version": "v3.0.0",
      "versionCode": 235,
      "imgUrl": "https://github.com/WASDDestroy/post-abl-fastboot/releases/download/v3.0.0/PABL-FB_WARSAW_20261226.img",
      "sha256": "177c8a1b08407a5a636cb46083c169dbb88a557e71c7b4018292c905999c595d",
      "aliases": ["warsaw", "M332BF", "Redmi K90 Ultra", "xiaomi-warsaw"]
    },
    "sm8475/xiaomi-mayfly": {
      "version": "v3.0.0",
      "versionCode": 235,
      "imgUrl": "https://github.com/WASDDestroy/post-abl-fastboot/releases/download/v3.0.0/PABL-FB_MAYFLY_20261226.img",
      "sha256": "b67a93f8ed8b609a3eee99a11db11f6dbc5c6e087cf4fea46c5afe3fe5141075",
      "aliases": ["mayfly", "2206123SC", "L3S", "Xiaomi 12S", "xiaomi-mayfly"]
    }
  }
}
EOF
}

MANIFEST_ONLINE_TS_FILE="$DOWNLOAD_DIR/.manifest_online_ts"
NIGHTLY_ONLINE_TS_FILE="$DOWNLOAD_DIR/.nightly_online_ts"
MANIFEST_CACHE_TTL_SEC=300

is_online_cache_fresh() {
    local data_file="$1"
    local ts_file="$2"
    [ -z "$OPT_MIRROR" ] || return 1
    [ -f "$data_file" ] && [ -f "$ts_file" ] || return 1
    local ts now age
    ts="$(cat "$ts_file" 2>/dev/null || echo 0)"
    now="$(date +%s 2>/dev/null || echo 0)"
    case "$ts" in ''|*[!0-9]*) return 1 ;; esac
    case "$now" in ''|*[!0-9]*) return 1 ;; esac
    age=$((now - ts))
    [ "$age" -ge 0 ] && [ "$age" -le "$MANIFEST_CACHE_TTL_SEC" ]
}

fetch_manifest() {
    local tmp="$MANIFEST_FILE.tmp"
    local urls=()
    if [ -n "$OPT_MIRROR" ]; then
        urls+=("${OPT_MIRROR%/}/$UPDATE_JSON_URL")
    fi
    urls+=(
        "$UPDATE_JSON_URL"
        "https://cdn.gh-proxy.com/$UPDATE_JSON_URL"
        "https://gh-proxy.com/$UPDATE_JSON_URL"
        "https://hk.gh-proxy.com/$UPDATE_JSON_URL"
    )
    local u ver
    for u in "${urls[@]}"; do
        if http_download "$u" "$tmp" 8 "" 5; then
            ver="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1], encoding="utf-8")); assert "devices" in d and "version" in d; print(d["version"])' "$tmp" 2>/dev/null || true)"
            if [ -n "$ver" ]; then
                mv "$tmp" "$MANIFEST_FILE"
                date +%s > "$MANIFEST_ONLINE_TS_FILE" 2>/dev/null || true
                MANIFEST_SOURCE="在线同步最新官方清单 ($ver)"
                return 0
            fi
        fi
        rm -f "$tmp"
    done

    if [ -f "$MANIFEST_FILE" ]; then
        ver="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1], encoding="utf-8")); assert "devices" in d; print(d.get("version","unknown"))' "$MANIFEST_FILE" 2>/dev/null || true)"
        if [ -n "$ver" ]; then
            MANIFEST_SOURCE="本地缓存官方清单 ($ver)"
            return 0
        fi
    fi
    write_fallback_manifest
    rm -f "$MANIFEST_ONLINE_TS_FILE"
    MANIFEST_SOURCE="内置兜底官方清单 (v3.0.0)"
}

write_fallback_nightly_sums() {
    cat > "$NIGHTLY_SUMS_FILE" <<'EOF'
b06e2e7408a2633c16734ac2ac77df3ed998c3b8997179c0d3220ba99fcc797d  PABL-FB_ANNIBALE_20261231.img
62949d9a5f5b8f6d7145716cc617a56d828a3d1bc32c7dce0bb427060013f3dc  PABL-FB_BIXI_20261231.img
2272240483a2f8497c63e5f47882d990befa43cfaccd42af776e647fbb7362bb  PABL-FB_DADA_20261231.img
25ece166a496db336023fd56623e9a7f3a4c81a666fdf63c14f3a0b84ed4ece4  PABL-FB_HAOTIAN_20261231.img
78085473373e6b34c9abb235052b5da226a8e3ee2c4a998a3df47d26dca4f0ba  PABL-FB_ONYX_20261231.img
541f2ca3eb8e208845a26657872a1ea3d4fd6b1dbaee8e12efa7da6e20e9e9d8  PABL-FB_PIANO_20261231.img
8e95bef87902f8de38cb6efc6678abc73e1537b84c73980a1e4866148cee45c1  PABL-FB_TB522_20261231.img
5b08538bc9a2c1d75f915524e91812db63aeda5fc0611094c836f8474d1f1c0c  PABL-FB_WARSAW_20261231.img
fffb2ae66f987f22ef2d2e590ef3109991ed2b32e05385b3f3b7830132fb944c  PABL-FB_XUANYUAN_20261231.img
2898d3ff13da9a6dbfb5d82969daa39221d21deff93eff6ad3cb1758daafcd6b  pabl_ota_bridge.zip
EOF
}

fetch_nightly_sums() {
    local tmp="$NIGHTLY_SUMS_FILE.tmp"
    local urls=()
    if [ -n "$OPT_MIRROR" ]; then
        urls+=("${OPT_MIRROR%/}/$NIGHTLY_SUMS_URL")
    fi
    urls+=(
        "$NIGHTLY_SUMS_URL"
        "https://cdn.gh-proxy.com/$NIGHTLY_SUMS_URL"
        "https://gh-proxy.com/$NIGHTLY_SUMS_URL"
        "https://hk.gh-proxy.com/$NIGHTLY_SUMS_URL"
    )
    local u ndate
    for u in "${urls[@]}"; do
        if http_download "$u" "$tmp" 8 "" 5; then
            ndate="$(python3 -c '
import re, sys
txt = open(sys.argv[1], encoding="utf-8", errors="ignore").read()
dates = re.findall(r"(?m)^\s*[0-9a-fA-F]{64}\s+\*?PABL-FB_[A-Z0-9]+_(\d{8})\.img\s*$", txt)
print(max(dates) if dates else "")
' "$tmp" 2>/dev/null || true)"
            if [ -n "$ndate" ]; then
                mv "$tmp" "$NIGHTLY_SUMS_FILE"
                date +%s > "$NIGHTLY_ONLINE_TS_FILE" 2>/dev/null || true
                MANIFEST_SOURCE="Nightly ($ndate) 优先 + $MANIFEST_SOURCE"
                return 0
            fi
        fi
        rm -f "$tmp"
    done

    if [ -f "$NIGHTLY_SUMS_FILE" ]; then
        ndate="$(python3 -c '
import re, sys
txt = open(sys.argv[1], encoding="utf-8", errors="ignore").read()
dates = re.findall(r"(?m)^\s*[0-9a-fA-F]{64}\s+\*?PABL-FB_[A-Z0-9]+_(\d{8})\.img\s*$", txt)
print(max(dates) if dates else "")
' "$NIGHTLY_SUMS_FILE" 2>/dev/null || true)"
        if [ -n "$ndate" ]; then
            MANIFEST_SOURCE="本地缓存Nightly ($ndate) 优先 + $MANIFEST_SOURCE"
            return 0
        fi
    fi

    write_fallback_nightly_sums
    rm -f "$NIGHTLY_ONLINE_TS_FILE"
    MANIFEST_SOURCE="内置兜底Nightly (20261231) 优先 + $MANIFEST_SOURCE"
}

fetch_manifests_parallel() {
    if is_online_cache_fresh "$MANIFEST_FILE" "$MANIFEST_ONLINE_TS_FILE" && \
       is_online_cache_fresh "$NIGHTLY_SUMS_FILE" "$NIGHTLY_ONLINE_TS_FILE"; then
        local cached_meta
        cached_meta="$(python3 -c '
import json, re, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert "devices" in d and "version" in d
txt = open(sys.argv[2], encoding="utf-8", errors="ignore").read()
dates = re.findall(r"(?m)^\s*[0-9a-fA-F]{64}\s+\*?PABL-FB_[A-Z0-9]+_(\d{8})\.img\s*$", txt)
if not dates: sys.exit(1)
print(d["version"] + "\t" + max(dates))
' "$MANIFEST_FILE" "$NIGHTLY_SUMS_FILE" 2>/dev/null || true)"
        if [ -n "$cached_meta" ]; then
            local c_ver c_ndate
            c_ver="$(printf '%s' "$cached_meta" | cut -f1)"
            c_ndate="$(printf '%s' "$cached_meta" | cut -f2)"
            MANIFEST_SOURCE="Nightly ($c_ndate) [缓存] 优先 + 本地缓存官方清单 ($c_ver)"
            return 0
        fi
    fi

    info "正在并行同步官方清单与 Nightly 校验表..."
    local m_src_file="$DOWNLOAD_DIR/.m_src.tmp"
    local n_src_file="$DOWNLOAD_DIR/.n_src.tmp"
    rm -f "$m_src_file" "$n_src_file"

    (
        fetch_manifest
        printf '%s' "$MANIFEST_SOURCE" > "$m_src_file"
    ) &
    local pid_m=$!
    (
        MANIFEST_SOURCE=""
        fetch_nightly_sums
        printf '%s' "$MANIFEST_SOURCE" > "$n_src_file"
    ) &
    local pid_n=$!

    wait "$pid_m" || true
    wait "$pid_n" || true

    local m_src n_src
    m_src="$(cat "$m_src_file" 2>/dev/null || echo "内置兜底官方清单 (v3.0.0)")"
    n_src="$(cat "$n_src_file" 2>/dev/null || echo "")"
    rm -f "$m_src_file" "$n_src_file"
    MANIFEST_SOURCE="${n_src}${m_src}"
}

download_with_fallback() {
    local url="$1"
    local outfile="$2"
    local exp_sha="${3:-}"

    if [ -f "$outfile" ] && [ -n "$exp_sha" ]; then
        local cur_sha
        cur_sha="$(python3 "$CORE_PY" sha256 "$outfile" 2>/dev/null || true)"
        if [ "$(to_lower "$cur_sha")" = "$(to_lower "$exp_sha")" ]; then
            ok "本地缓存文件 SHA-256 校验通过，直接复用: $(basename "$outfile")"
            return 0
        fi
        rm -f "$outfile"
    fi

    local urls=()
    if [ -n "$OPT_MIRROR" ]; then
        urls+=("${OPT_MIRROR%/}/$url")
    fi
    urls+=("$url")
    case "$url" in
        https://github.com/*|https://raw.githubusercontent.com/*)
            urls+=(
                "https://cdn.gh-proxy.com/$url"
                "https://gh-proxy.com/$url"
                "https://hk.gh-proxy.com/$url"
            )
            ;;
    esac

    local tmp="$outfile.downloading"
    local u
    for u in "${urls[@]}"; do
        rm -f "$tmp"
        info "尝试下载: $u"
        if http_download "$u" "$tmp" 180; then
            if [ -n "$exp_sha" ]; then
                local got
                got="$(python3 "$CORE_PY" sha256 "$tmp" 2>/dev/null || true)"
                if [ "$(to_lower "$got")" != "$(to_lower "$exp_sha")" ]; then
                    warn "SHA-256 不匹配 (got=${got:0:16}..., exp=${exp_sha:0:16}...)，切换下一节点..."
                    rm -f "$tmp"
                    continue
                fi
            fi
            mv "$tmp" "$outfile"
            ok "下载并校验完成: $(basename "$outfile")"
            return 0
        fi
        warn "节点下载失败，切换下一节点..."
        rm -f "$tmp"
    done
    return 1
}

download_target_pabl_image() {
    local outfile="$1"
    if [ -f "$outfile" ] && [ -n "$TARGET_SHA256" ]; then
        local cur_sha
        cur_sha="$(python3 "$CORE_PY" sha256 "$outfile" 2>/dev/null || true)"
        if [ "$(to_lower "$cur_sha")" = "$(to_lower "$TARGET_SHA256")" ]; then
            ok "本地缓存镜像 SHA-256 校验通过，直接复用: $(basename "$outfile")"
            return 0
        fi
        rm -f "$outfile"
    fi

    # 极速 HTTP Range 分片直拉（例如 K80 Pro 仅需下载 2.58 MiB 而非整包 55 MiB）
    if [ -n "$TARGET_RANGE_START" ] && [ "$TARGET_RANGE_START" -ge 0 ] 2>/dev/null && [ -n "$TARGET_RANGE_END" ] && [ "$TARGET_RANGE_END" -gt "$TARGET_RANGE_START" ] 2>/dev/null; then
        local exp_len=$((TARGET_RANGE_END - TARGET_RANGE_START + 1))
        info "启用极速分片直拉模式（仅需下载 $((exp_len / 1024)) KiB，无需下载完整压缩包）..."
        local rurls=()
        if [ -n "$OPT_MIRROR" ]; then
            rurls+=("${OPT_MIRROR%/}/$TARGET_IMG_URL")
        fi
        rurls+=(
            "$TARGET_IMG_URL"
            "https://cdn.gh-proxy.com/$TARGET_IMG_URL"
            "https://gh-proxy.com/$TARGET_IMG_URL"
            "https://hk.gh-proxy.com/$TARGET_IMG_URL"
        )
        local rtmp="${outfile}.range.deflate" ru inf_json got_sz
        for ru in "${rurls[@]}"; do
            rm -f "$rtmp"
            info "尝试分片直拉: $ru"
            if http_download "$ru" "$rtmp" 90 "${TARGET_RANGE_START}-${TARGET_RANGE_END}"; then
                got_sz="$(python3 -c 'import os,sys; print(os.path.getsize(sys.argv[1]))' "$rtmp" 2>/dev/null || echo 0)"
                if [ "$got_sz" = "$exp_len" ]; then
                    inf_json="$(python3 "$CORE_PY" raw-inflate --input "$rtmp" --out "$outfile" --expected-sha256 "$TARGET_SHA256")"
                    rm -f "$rtmp"
                    if [ "$(json_get "$inf_json" "ok")" = "true" ]; then
                        ok "极速分片直拉、解压并校验完成: $(basename "$outfile")"
                        return 0
                    fi
                    warn "分片解压校验失败: $(json_get "$inf_json" "error")，切换下一节点..."
                    continue
                fi
            fi
            warn "分片节点失败，切换下一节点..."
            rm -f "$rtmp"
        done
        warn "分片直拉未成功，自动回退为完整压缩包下载提取..."
    fi

    if [ -n "$TARGET_EXTRACT_ENTRY" ]; then
        local zip_tmp="${outfile}.src.zip"
        rm -f "$zip_tmp"
        if ! download_with_fallback "$TARGET_IMG_URL" "$zip_tmp" ""; then
            rm -f "$zip_tmp"
            return 1
        fi
        info "正在从 Release 压缩包提取 $TARGET_EXTRACT_ENTRY 并校验 SHA-256..."
        local ex_json
        ex_json="$(python3 "$CORE_PY" extract-from-zip --zip "$zip_tmp" --entry "$TARGET_EXTRACT_ENTRY" --out "$outfile" --expected-sha256 "$TARGET_SHA256")"
        rm -f "$zip_tmp"
        if [ "$(json_get "$ex_json" "ok")" = "true" ]; then
            ok "已从压缩包自动提取并校验完成: $(basename "$outfile")"
            return 0
        fi
        warn "压缩包提取或校验失败: $(json_get "$ex_json" "error")"
        return 1
    fi
    download_with_fallback "$TARGET_IMG_URL" "$outfile" "$TARGET_SHA256"
}

# ===================＝================================================================================
show_banner_and_devices() {
    clear 2>/dev/null || true
    set_window_title

    printf "${C_CYAN}================================================================================${C_RESET}\n"
    printf "${C_CYAN}原作者coolapk@WASD_Destroy 二改及封装自动化脚本coolapk@許憶 合作者:coolapk@小鑫不会玩机呀${C_RESET}\n"
    printf "${C_RED}此脚本已在github开源 如您是收费获取的 请要回来并拉黑 收费司马 收费司马 收费司马 不止司马还司全价${C_RESET}\n"
    printf "${C_CYAN}--------------------------------------------------------------------------------${C_RESET}\n"
    printf "${C_GREEN}免费开源地址 : %s${C_RESET}\n" "$REPO_URL"
    printf "${C_GRAY}上游原版项目 : %s${C_RESET}\n" "$UPSTREAM_URL"
    printf "${C_YELLOW}合规声明     : 本脚本免费开源，严禁使用此脚本给他人使用/代刷收费！${C_RESET}\n"
    printf "${C_GRAY}               所有固件均直接从原作者官方 GitHub Release 下载并强校验，不做二次打包。${C_RESET}\n"
    printf "${C_CYAN}================================================================================${C_RESET}\n"
    echo ""
    printf "【当前支持 NO_AVB 伪回锁的机型列表】 (%s)\n" "$MANIFEST_SOURCE"
    echo "--------------------------------------------------------------------------------"
    python3 -c '
import json, os, sys
from pathlib import Path
core_py = sys.argv[1]
sys.path.insert(0, os.path.dirname(os.path.abspath(core_py)))
import pabl_core
data = json.loads(Path(sys.argv[2]).read_text(encoding="utf-8"))
nightly = pabl_core.load_nightly_sums(sys.argv[3])
devices, pending = pabl_core.build_device_catalog(data, nightly)
for i, d in enumerate(devices, 1):
    aliases = ", ".join(d["aliases"])
    ch_tag = "[OK][Nightly]" if d.get("channel") == "nightly" else "[OK]"
    disp = d["display"]
    spec = d["spec"]
    ver = d.get("version", "")
    print(f"\033[1;32m  [{i}] {ch_tag} {disp}\033[0m")
    print(f"\033[0;37m        档案: {spec} | 版本: {ver} | 识别代号: {aliases}\033[0m")
if pending:
    print("--------------------------------------------------------------------------------")
    print("\033[1;36m【上游待合入/待发版机型(合入 Nightly 或正式版后自动解锁)】(发版前也可配 --local-img 导入自建镜像)\033[0m")
    for p in pending:
        is_comm = p.get("category") == "COMMUNITY_RESERVED"
        tag = "[社区预留]" if is_comm else "[PR待合入/本地镜像]"
        clr = "\033[1;33m" if is_comm else "\033[1;36m"
        aliases = ", ".join(p["aliases"])
        pdisp = p["display"]
        pspec = p["spec"]
        print(f"{clr}  [-] {tag} {pdisp}\033[0m")
        print(f"\033[0;37m        档案: {pspec} | 识别代号: {aliases}\033[0m")
' "$CORE_PY" "$MANIFEST_FILE" "$NIGHTLY_SUMS_FILE"
    echo "--------------------------------------------------------------------------------"
    printf "${C_YELLOW}  [!] [不支持] 不支持伪回锁: Xiaomi 12S (sm8475/xiaomi-mayfly) —— 官方仅支持 AVB2 透传${C_RESET}\n"
    printf "${C_YELLOW}  [!] 电池安全提示: PABL-FB 界面期间温控保护未启用，切勿无人看管停留该界面充电！${C_RESET}\n"
    printf "${C_CYAN}================================================================================${C_RESET}\n"
    echo ""
}

# ==============================================================================
# 3. ADB / Fastboot 封装调用
# ==============================================================================
adb_run() {
    local ser="$1"; shift
    if [ -n "$ser" ]; then
        "$ADB_BIN" -s "$ser" "$@"
    else
        "$ADB_BIN" "$@"
    fi
}

adb_sh() {
    local ser="$1"
    local use_su="$2"
    local cmd="$3"
    if [ "$use_su" -eq 1 ]; then
        local sq
        sq="$(python3 -c 'import shlex,sys; print("su -c " + shlex.quote(sys.argv[1]))' "$cmd")"
        adb_run "$ser" shell "$sq" | tr -d '\r'
    else
        adb_run "$ser" shell "$cmd" | tr -d '\r'
    fi
}

fb_run() {
    local ser="$1"; shift
    if [ -n "$ser" ]; then
        "$FASTBOOT_BIN" -s "$ser" "$@"
    else
        "$FASTBOOT_BIN" "$@"
    fi
}

fb_getvar() {
    local ser="$1"
    local var="$2"
    fb_run "$ser" getvar "$var" 2>&1 | sed -n "s/^${var}:[[:space:]]*//p" | head -n 1 | tr -d '\r'
}

# ==============================================================================
# 4. 自动探测设备连接与机型识别（含伪装机型模块暂停警告机制）
# ==============================================================================
CONN_MODE=""
CONN_SERIAL=""

wait_for_device() {
    info "正在自动探测已连接的 Android 设备（支持开机 ADB 模式 与 Fastboot 模式）..."
    while true; do
        local adb_out
        adb_out="$("$ADB_BIN" devices 2>/dev/null | tail -n +2 | tr -d '\r' || true)"
        local adb_online=()
        local adb_unauth=0
        local line ser st
        while IFS= read -r line; do
            [ -z "$line" ] && continue
            ser="$(printf '%s' "$line" | awk '{print $1}')"
            st="$(printf '%s' "$line" | awk '{print $2}')"
            if [ "$st" = "device" ]; then
                adb_online+=("$ser")
            elif [ "$st" = "unauthorized" ]; then
                adb_unauth=1
            fi
        done <<EOF
$adb_out
EOF

        if [ "$adb_unauth" -eq 1 ] && [ "${#adb_online[@]}" -eq 0 ]; then
            warn "检测到未授权 ADB 设备！请在手机屏幕勾选『一律允许』并点击允许 USB 调试..."
            sleep 2
            continue
        fi

        if [ "${#adb_online[@]}" -gt 0 ]; then
            if [ -n "$OPT_SERIAL" ]; then
                CONN_SERIAL="$OPT_SERIAL"
            elif [ "${#adb_online[@]}" -eq 1 ]; then
                CONN_SERIAL="${adb_online[0]}"
            else
                warn "检测到多台 ADB 设备，请选择序号："
                local i=1
                for ser in "${adb_online[@]}"; do
                    echo "  [$i] $ser"
                    i=$((i + 1))
                done
                local pick
                read -r -p "请输入序号: " pick
                if [ "$pick" -ge 1 ] 2>/dev/null && [ "$pick" -le "${#adb_online[@]}" ] 2>/dev/null; then
                    CONN_SERIAL="${adb_online[$((pick - 1))]}"
                else
                    die "无效的设备序号。"
                fi
            fi
            CONN_MODE="adb"
            ok "已连接到 ADB 设备: $CONN_SERIAL"
            return 0
        fi

        local fb_out
        fb_out="$("$FASTBOOT_BIN" devices 2>/dev/null | tr -d '\r' || true)"
        local fb_online=()
        while IFS= read -r line; do
            [ -z "$line" ] && continue
            ser="$(printf '%s' "$line" | awk '{print $1}')"
            [ -n "$ser" ] && fb_online+=("$ser")
        done <<EOF
$fb_out
EOF

        if [ "${#fb_online[@]}" -gt 0 ]; then
            if [ -n "$OPT_SERIAL" ]; then
                CONN_SERIAL="$OPT_SERIAL"
            elif [ "${#fb_online[@]}" -eq 1 ]; then
                CONN_SERIAL="${fb_online[0]}"
            else
                warn "检测到多台 Fastboot 设备，请选择序号："
                local i=1
                for ser in "${fb_online[@]}"; do
                    echo "  [$i] $ser"
                    i=$((i + 1))
                done
                local pick
                read -r -p "请输入序号: " pick
                if [ "$pick" -ge 1 ] 2>/dev/null && [ "$pick" -le "${#fb_online[@]}" ] 2>/dev/null; then
                    CONN_SERIAL="${fb_online[$((pick - 1))]}"
                else
                    die "无效的设备序号。"
                fi
            fi
            CONN_MODE="fastboot"
            ok "已连接到 Fastboot 设备: $CONN_SERIAL"
            return 0
        fi

        printf "${C_GRAY}  等待连接手机...（请开启 USB 调试连接电脑，或进入 Fastboot 模式；按 Ctrl+C 退出）${C_RESET}\n"
        sleep 2
    done
}

TARGET_SPEC=""
TARGET_DISPLAY=""
TARGET_VERSION=""
TARGET_IMG_URL=""
TARGET_IMG_NAME=""
TARGET_EXTRACT_ENTRY=""
TARGET_RANGE_START="-1"
TARGET_RANGE_END="-1"
TARGET_SHA256=""
TARGET_FALLBACK_IMG_URL=""
TARGET_FALLBACK_IMG_NAME=""
TARGET_FALLBACK_SHA256=""
TARGET_FALLBACK_VER=""
TARGET_CHANNEL=""
TARGET_OTA_ZIP_URL=""
TARGET_OTA_ZIP_SHA256=""
TARGET_OTA_ZIP_VER=""
TARGET_LOCAL_IMG=""
ANDROID_SLOT_PROP=""

has_device_special_notes() {
    case "$1" in
        sm8750/xiaomi-haotian|sm8750/xiaomi-dada|sm8750/xiaomi-xuanyuan|sm8750/xiaomi-warsaw|sm8750/xiaomi-annibale|sm8750/xiaomi-bixi|sm8735/xiaomi-onyx|sm8550/xiaomi-socrates|sm8550/xiaomi-vermeer|sm8750/xiaomi-miro)
            return 0 ;;
        *)
            return 1 ;;
    esac
}

print_device_special_notes() {
    case "$1" in
        sm8750/xiaomi-haotian)
            printf "${C_YELLOW}  1. 澎湃 4 / 2026 年 2 月及之后版本原厂 abl 默认收紧 AVB2 校验，可能导致 NO_AVB 反复重启。${C_RESET}\n"
            printf "${C_YELLOW}  2. 如重启遇到黄色报错或反复重启，请先核对防回滚 (ARB=0) 后配用 2026 年 1 月官方签名旧版 abl（可运行 bash mac.linux一键伪回锁.sh --flash-abl-xbl 安全刷入）。${C_RESET}\n"
            ;;
        sm8750/xiaomi-dada)
            printf "${C_YELLOW}  1. OS4.0.5.0 等新版原厂 abl (2026-11-01) 默认拦截 NO_AVB 引导。${C_RESET}\n"
            printf "${C_YELLOW}  2. 请先核对防回滚 (ARB=0)，再配用 2026-01-30 官方签名旧版 abl（无需更换 xbl，可用 bash mac.linux一键伪回锁.sh --flash-abl-xbl 安全刷入）。${C_RESET}\n"
            ;;
        sm8750/xiaomi-xuanyuan)
            printf "${C_YELLOW}  1. OS4.0.5.0 及之后版本原厂 abl 默认拦截 NO_AVB，须先核对防回滚 (ARB) 后配用 OS4.0.4.0 官方签名 abl（保留原版 xbl，可用 bash mac.linux一键伪回锁.sh --flash-abl-xbl 安全刷入）。${C_RESET}\n"
            ;;
        sm8750/xiaomi-warsaw)
            printf "${C_YELLOW}  1. 严正确认：本机型仅支持 REDMI K90 Ultra (warsaw / M332BF)，绝不是同样代号为 warsaw 的 REDMI K100！${C_RESET}\n"
            printf "${C_YELLOW}  2. 运行环境硬要求：必须使用 3.0.302.0 版本的 ABL 和 XBL，否则重启进入 NO_AVB 会失败/反复重启。${C_RESET}\n"
            ;;
        sm8750/xiaomi-annibale)
            printf "${C_YELLOW}  1. 2026 年 2 月及之后安全补丁版本原厂 abl/xbl 可能拦截 NO_AVB 引导。${C_RESET}\n"
            printf "${C_YELLOW}  2. 本脚本支持从小米官方 CDN 流式按需提取 OS3.0.24.0.WPKCNXM 旧版 abl/xbl（仅约 708 KiB，不搬运 OEM 二进制），下一步交互选 Y 即可自动提取校验并通过 Fastboot 刷入（操作前请核对 ARB）。${C_RESET}\n"
            ;;
        sm8750/xiaomi-bixi)
            printf "${C_YELLOW}  1. OS4.0.4.0.XOHCNXM 原厂 abl 已移除 LoadImageNoAuth 路径，须配用 OS3.0.6.0.WOHCNXM 官方签名旧版 abl（本脚本支持从小米官方 CDN 流式按需提取对应旧版 abl/xbl，仅约 708 KiB，下一步交互选 Y 即可自动提取校验并通过 Fastboot 刷入；操作前请核对 ARB）。${C_RESET}\n"
            printf "${C_YELLOW}  2. 折叠屏进入 PABL-FB 菜单时必须展开内屏 (1224x2912)；国行机锁态冷启会触发约 1 秒 CheckSwRom 双跳（PABL-FB 自动清理），按 Vol Up + Vol Down 进菜单须持续按住跨过首次重跳，锁态须保持原厂 Recovery。${C_RESET}\n"
            ;;
        sm8735/xiaomi-onyx)
            printf "${C_YELLOW}  1. NO_AVB 伪回锁运行环境须使用兼容旧版官方签名 abl（如 OS3.0.11.0.WOLCNXM / 3.0.306.0），本脚本支持从小米官方 CDN 流式按需提取对应旧版 abl/xbl（仅约 704 KiB），下一步交互选 Y 即可自动提取校验并通过 Fastboot 刷入（请先核对 ARB）。${C_RESET}\n"
            printf "${C_YELLOW}  2. 请务必确认当前活动槽位为 _a；切勿在小米机型原厂 Fastboot 下盲目执行 fastboot --set-active=a！${C_RESET}\n"
            ;;
        sm8550/xiaomi-socrates)
            printf "${C_YELLOW}  1. 仅适用于 Redmi K60 Pro (socrates / 22127RK46C / SM8550)，切勿用于 K60 / K60E / K60 至尊版！适配来源：合作者 coolapk@小鑫不会玩机呀 (https://github.com/xiaoxin-creator/k60pro-pabl-fb)。${C_RESET}\n"
            printf "${C_YELLOW}  2. 实机验证基线为 OS3.0.304.0.WMKCNXM (Android 16，256 GB，A 槽，anti=1)，须配用 OS3.0.4.0.VMKCNXM 官方签名旧版 abl（本脚本支持从小米官方 CDN 流式按需提取 OS3.0.4.0.VMKCNXM 旧版 abl/xbl，仅约 651 KiB，下一步交互选 Y 即可自动提取校验并通过 Fastboot 刷入）。${C_RESET}\n"
            printf "${C_YELLOW}  3. 固件镜像在运行时直接从合作者 GitHub Release (k70-k60-pabl-20261231) 自动拉取 socrates_fakelock.img 并执行 SHA-256 + ARMd/_FVH + pabl_fb.device=sm8550/xiaomi-socrates 三重校验（也可通过 --local-img 指定自建镜像）。${C_RESET}\n"
            printf "${C_YELLOW}  4. 重要提醒：切勿执行任何真实回锁命令 (oem lock / flashing lock)；当前 K60 Pro 电池电压上报未完全适配，切勿在 PABL-FB 菜单长时间停留充电。若原数据在解锁 ORANGE 态初始化，首次切入 NO_AVB 可能需要清空 metadata/userdata 重建数据，请提前备份个人资料。${C_RESET}\n"
            ;;
        sm8550/xiaomi-vermeer)
            printf "${C_YELLOW}  1. 仅适用于 Redmi K70 (vermeer / 23113RKC6C / SM8550)，切勿用于 K70 Pro / K70E / K70 至尊版！适配来源：合作者 coolapk@小鑫不会玩机呀 (https://github.com/WASDDestroy/post-abl-fastboot/pull/18)。${C_RESET}\n"
            printf "${C_YELLOW}  2. 实机验证基线为 OS3.0.308.0.WNKCNXM (Android 16，A 槽，anti=1)，须配用 OS3.0.9.0.WNKCNXM 官方签名旧版 abl（本脚本支持从小米官方 CDN 流式按需提取 OS3.0.9.0.WNKCNXM 旧版 abl/xbl，仅约 651 KiB，下一步交互选 Y 即可自动提取校验并通过 Fastboot 刷入）。${C_RESET}\n"
            printf "${C_YELLOW}  3. 固件镜像在运行时直接从合作者 GitHub Release (k70-k60-pabl-20261231) 自动拉取 vermeer_fakelock.img 并执行 SHA-256 + ARMd/_FVH + pabl_fb.device=sm8550/xiaomi-vermeer 三重校验（也可通过 --local-img 指定自建镜像）。${C_RESET}\n"
            printf "${C_YELLOW}  4. 重要提醒：切勿在原厂 Fastboot 直接刷未展开的 GPT4 或执行任何真实回锁命令 (oem lock / flashing lock)；推荐直接走本脚本开机 Root (ADB) 模式实时读取本机展开后的 LUN4 GPT4。若原数据是在解锁 ORANGE 态初始化的，首次切入 NO_AVB 可能需要清空 metadata/userdata 重建数据，请提前备份个人资料。${C_RESET}\n"
            ;;
        sm8750/xiaomi-miro)
            printf "${C_YELLOW}  1. 本机型适配收编自 coolapk@陈情安（仓库 https://github.com/zhangtielei1-alt/redmi-k80-pro-pabl-fb），2026-12-30 已有社区真机实测成功反馈（样本有限，首次使用仍建议先备份并优先尝试 fastboot boot）。${C_RESET}\n"
            printf "${C_YELLOW}  2. OS4.0.4.0.XOMCNXM 原厂 abl (2026-11-01) 已关闭 NO_AVB 支持，须先核对 ARB 后配用 OS3.0.5.0.WOMCNXM 官方签名 abl（本脚本支持从小米官方 CDN 流式按需提取对应旧版 abl/xbl，仅约 672 KiB，下一步交互选 Y 即可自动提取校验并通过 Fastboot 刷入）。${C_RESET}\n"
            printf "${C_YELLOW}  3. 固件镜像在运行时直接从作者 GitHub Release 自动下载、提取 uefi_miro_nosb_v4.img 并执行 SHA-256 + ARMd/_FVH + pabl_fb.device=sm8750/xiaomi-miro 三重校验（也可通过 --local-img 指定自建镜像）。${C_RESET}\n"
            ;;
    esac
}

confirm_device_special_notes() {
    local spec="$1"
    if has_device_special_notes "$spec"; then
        echo ""
        printf "${C_YELLOW}======================= 【该机型重要专项提示】 =======================${C_RESET}\n"
        print_device_special_notes "$spec"
        printf "${C_YELLOW}======================================================================${C_RESET}\n"
        local ans
        read -r -p "请仔细阅读上方机型提示，确认已知晓并满足条件后输入 yes 继续（其他任意输入退出）: " ans
        if [ "$(to_lower "$ans")" != "yes" ]; then
            die "用户未确认该机型专项前置要求，已安全中止（未对手机做任何修改）。"
        fi
    fi
}

check_soc_mismatch_and_guard() {
    local spec="$1"
    local p_soc="$2"
    local p_plat="$3"
    [ "$CONN_MODE" = "adb" ] || return 0
    local soc_up expected_soc bad_re=""
    soc_up="$(to_upper "$p_soc $p_plat")"
    case "$spec" in
        sm8750/*)
            expected_soc="SM8750"
            bad_re='MT[0-9]{4}|EXYNOS|KIRIN|TENSOR|SM8450|SM8475|SM8550|SM8650|SM8735'
            ;;
        sm8735/*)
            expected_soc="SM8735"
            bad_re='MT[0-9]{4}|EXYNOS|KIRIN|TENSOR|SM8450|SM8475|SM8550|SM8650|SM8750'
            ;;
        sm8550/*)
            expected_soc="SM8550"
            bad_re='MT[0-9]{4}|EXYNOS|KIRIN|TENSOR|SM8450|SM8475|SM8650|SM8735|SM8750'
            ;;
        *)
            return 0
            ;;
    esac
    if printf '%s' "$soc_up" | grep -Eq "$bad_re"; then
        echo ""
        printf "${C_RED}!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!${C_RESET}\n"
        printf "${C_RED}[严重警报] 机型名称看似匹配 %s，但底层 SoC/平台 (%s) 不符合 %s！${C_RESET}\n" "$spec" "$soc_up" "$expected_soc"
        printf "${C_RED}您可能安装了将其他手机伪装为该机型的模块！强行刷入必变黑砖！${C_RESET}\n"
        printf "${C_YELLOW}如装了伪装机型等模块导致识别错误，确认自己为支持机型，可按回车继续${C_RESET}\n"
        printf "${C_RED}（若非真实 %s 支持机型，请立刻关闭本窗口退出！）${C_RESET}\n" "$expected_soc"
        printf "${C_RED}!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!${C_RESET}\n"
        read -r -p "按回车继续手动选择真实机型，或按 Ctrl+C 退出: " _
        return 1
    fi
    return 0
}

select_device_manually() {
    echo ""
    printf "${C_YELLOW}【手动选择真实支持机型】请务必核对您的真实物理硬件型号：${C_RESET}\n"
    local mjson combined_json count
    mjson="$(python3 "$CORE_PY" manifest-devices "$MANIFEST_FILE" --nightly-sums "$NIGHTLY_SUMS_FILE")"
    combined_json="$(python3 -c '
import json, sys
d = json.loads(sys.argv[1])
all_devs = d.get("devices", []) + d.get("pending_devices", [])
print(json.dumps({"all": all_devs}, ensure_ascii=False))
' "$mjson")"
    count="$(python3 -c 'import json,sys; print(len(json.loads(sys.argv[1])["all"]))' "$combined_json")"
    python3 -c '
import json, sys
for i, d in enumerate(json.loads(sys.argv[1])["all"], 1):
    cat = d.get("category", "SUPPORTED")
    if cat == "SUPPORTED":
        print(f"\033[1;36m  [{i}] {d[\"display\"]}  ({d[\"spec\"]})\033[0m")
    else:
        tag = "[社区预留/需本地镜像]" if cat == "COMMUNITY_RESERVED" else "[v3.1.0待发版/需本地镜像]"
        print(f"\033[1;33m  [{i}] {tag} {d[\"display\"]}  ({d[\"spec\"]})\033[0m")
' "$combined_json"
    echo "  [0] 退出脚本（安全放弃）"
    local pick
    read -r -p "请输入真实机型对应序号: " pick
    if [ "$pick" = "0" ]; then
        die "用户选择退出（未对手机做任何修改）。"
    fi
    if ! [ "$pick" -ge 1 ] 2>/dev/null || ! [ "$pick" -le "$count" ] 2>/dev/null; then
        die "输入序号无效，已安全退出（未对手机做任何修改）。"
    fi
    local idx=$((pick - 1))
    local chosen_cat
    TARGET_SPEC="$(json_get "$combined_json" "all.$idx.spec")"
    TARGET_DISPLAY="$(json_get "$combined_json" "all.$idx.display")"
    TARGET_VERSION="$(json_get "$combined_json" "all.$idx.version")"
    TARGET_IMG_URL="$(json_get "$combined_json" "all.$idx.imgUrl")"
    TARGET_IMG_NAME="$(json_get "$combined_json" "all.$idx.imgFileName")"
    TARGET_EXTRACT_ENTRY="$(json_get "$combined_json" "all.$idx.extractZipEntry")"
    TARGET_RANGE_START="$(json_get "$combined_json" "all.$idx.rangeStart")"
    TARGET_RANGE_END="$(json_get "$combined_json" "all.$idx.rangeEnd")"
    TARGET_SHA256="$(json_get "$combined_json" "all.$idx.sha256")"
    TARGET_FALLBACK_IMG_URL="$(json_get "$combined_json" "all.$idx.fallbackImgUrl")"
    TARGET_FALLBACK_IMG_NAME="$(json_get "$combined_json" "all.$idx.fallbackImgFileName")"
    TARGET_FALLBACK_SHA256="$(json_get "$combined_json" "all.$idx.fallbackSha256")"
    TARGET_FALLBACK_VER="$(json_get "$combined_json" "all.$idx.fallbackVersion")"
    TARGET_CHANNEL="$(json_get "$combined_json" "all.$idx.channel")"
    TARGET_OTA_ZIP_URL="$(json_get "$combined_json" "all.$idx.otaZipUrl")"
    TARGET_OTA_ZIP_SHA256="$(json_get "$combined_json" "all.$idx.otaZipSha256")"
    TARGET_OTA_ZIP_VER="$(json_get "$combined_json" "all.$idx.otaZipVersion")"
    chosen_cat="$(json_get "$combined_json" "all.$idx.category")"

    local short_tag="${TARGET_SPEC##*/}"
    warn "二次安全防误操作确认：您手动选择了 $TARGET_DISPLAY"
    if has_device_special_notes "$TARGET_SPEC"; then
        print_device_special_notes "$TARGET_SPEC"
    fi
    local confirm
    read -r -p "为防止误按回车导致刷错机型变砖，请完整输入 '$short_tag' 确认继续: " confirm
    if [ "$(to_lower "$confirm")" != "$(to_lower "$short_tag")" ]; then
        die "机型代号确认不匹配，已安全退出（未对手机做任何修改）。"
    fi

    if [ "$chosen_cat" != "SUPPORTED" ]; then
        local lp="$OPT_LOCAL_IMG"
        if [ -z "$lp" ]; then
            read -r -p "该机型尚未在官方 update.json 发布，请拖入本地自建 .img 路径（留空安全退出）: " lp
            lp="${lp%\"}"; lp="${lp#\"}"; lp="${lp%\'}"; lp="${lp#\'}"
        fi
        [ -n "$lp" ] && [ -f "$lp" ] || die "未提供有效的本地自建镜像，已安全退出（未对手机做任何修改）。"
        TARGET_LOCAL_IMG="$lp"
    else
        TARGET_LOCAL_IMG="$OPT_LOCAL_IMG"
    fi

    ok "已手动锁定目标机型: $TARGET_DISPLAY"
}

detect_and_guard_device() {
    local cands=()
    local p_dev="" p_vdev="" p_odev="" p_mod="" p_vmod="" p_bprod="" p_mkt="" p_sku="" p_plat="" p_soc="" p_vb="" p_ds=""
    local fb_prod="" fb_slot="" fb_unl="" fb_usr="" fb_pabl=""

    echo ""
    printf "${C_CYAN}【设备识别信息】${C_RESET}\n"
    echo "  连接模式 : $(to_upper "$CONN_MODE") | 序列号: $CONN_SERIAL"

    if [ "$CONN_MODE" = "adb" ]; then
        p_dev="$(adb_sh "$CONN_SERIAL" 0 "getprop ro.product.device")"
        p_vdev="$(adb_sh "$CONN_SERIAL" 0 "getprop ro.product.vendor.device")"
        p_odev="$(adb_sh "$CONN_SERIAL" 0 "getprop ro.product.odm.device")"
        p_bprod="$(adb_sh "$CONN_SERIAL" 0 "getprop ro.build.product")"
        p_mod="$(adb_sh "$CONN_SERIAL" 0 "getprop ro.product.model")"
        p_vmod="$(adb_sh "$CONN_SERIAL" 0 "getprop ro.product.vendor.model")"
        p_mkt="$(adb_sh "$CONN_SERIAL" 0 "getprop ro.product.marketname")"
        p_sku="$(adb_sh "$CONN_SERIAL" 0 "getprop ro.boot.hardware.sku")"
        p_plat="$(adb_sh "$CONN_SERIAL" 0 "getprop ro.board.platform")"
        p_soc="$(adb_sh "$CONN_SERIAL" 0 "getprop ro.soc.model")"
        ANDROID_SLOT_PROP="$(adb_sh "$CONN_SERIAL" 0 "getprop ro.boot.slot_suffix")"
        p_vb="$(adb_sh "$CONN_SERIAL" 0 "getprop ro.boot.verifiedbootstate")"
        p_ds="$(adb_sh "$CONN_SERIAL" 0 "getprop ro.boot.vbmeta.device_state")"

        echo "  设备代号 : device=$p_dev | vendor.device=$p_vdev"
        echo "  机型型号 : model=$p_mod | market=$p_mkt"
        echo "  硬件平台 : platform=$p_plat | soc=$p_soc | slot=$ANDROID_SLOT_PROP"
        echo "  启动状态 : verifiedboot=$p_vb | device_state=$p_ds"

        if [ -n "$p_dev" ] && [ -n "$p_vdev" ] && [ "$(to_lower "$p_dev")" != "$(to_lower "$p_vdev")" ]; then
            warn "检测到 ro.product.device 与 ro.product.vendor.device 不一致，疑似手机安装了机型伪装模块！"
        fi
        cands=("$p_vdev" "$p_odev" "$p_dev" "$p_bprod" "$p_vmod" "$p_mod" "$p_mkt" "$p_sku")
    else
        fb_prod="$(fb_getvar "$CONN_SERIAL" product)"
        fb_slot="$(fb_getvar "$CONN_SERIAL" current-slot)"
        fb_unl="$(fb_getvar "$CONN_SERIAL" unlocked)"
        fb_usr="$(fb_getvar "$CONN_SERIAL" is-userspace)"
        fb_pabl="$(fb_getvar "$CONN_SERIAL" pabl-fb-device)"
        echo "  product  : $fb_prod | pabl-fb-device=$fb_pabl"
        echo "  槽位状态 : current-slot=$fb_slot | unlocked=$fb_unl | userspace=$fb_usr"
        cands=("$fb_pabl" "$fb_prod")
    fi

    local match_json
    match_json="$(python3 "$CORE_PY" match-device "$MANIFEST_FILE" --nightly-sums "$NIGHTLY_SUMS_FILE" "${cands[@]}")"
    local status
    status="$(json_get "$match_json" "status")"

    if [ "$status" = "SUPPORTED" ]; then
        TARGET_SPEC="$(json_get "$match_json" "spec")"
        TARGET_DISPLAY="$(json_get "$match_json" "display")"
        TARGET_VERSION="$(json_get "$match_json" "version")"
        TARGET_CHANNEL="$(json_get "$match_json" "channel")"
        TARGET_IMG_URL="$(json_get "$match_json" "imgUrl")"
        TARGET_IMG_NAME="$(json_get "$match_json" "imgFileName")"
        TARGET_EXTRACT_ENTRY="$(json_get "$match_json" "extractZipEntry")"
        TARGET_RANGE_START="$(json_get "$match_json" "rangeStart")"
        TARGET_RANGE_END="$(json_get "$match_json" "rangeEnd")"
        TARGET_SHA256="$(json_get "$match_json" "sha256")"
        TARGET_FALLBACK_IMG_URL="$(json_get "$match_json" "fallbackImgUrl")"
        TARGET_FALLBACK_IMG_NAME="$(json_get "$match_json" "fallbackImgFileName")"
        TARGET_FALLBACK_SHA256="$(json_get "$match_json" "fallbackSha256")"
        TARGET_FALLBACK_VER="$(json_get "$match_json" "fallbackVersion")"
        TARGET_OTA_ZIP_URL="$(json_get "$match_json" "otaZipUrl")"
        TARGET_OTA_ZIP_SHA256="$(json_get "$match_json" "otaZipSha256")"
        TARGET_OTA_ZIP_VER="$(json_get "$match_json" "otaZipVersion")"
        TARGET_LOCAL_IMG="$OPT_LOCAL_IMG"
        local matched_tok
        matched_tok="$(json_get "$match_json" "matched")"
        ok "自动识别成功！目标机型: $TARGET_DISPLAY  [匹配特征: $matched_tok]"

        if ! check_soc_mismatch_and_guard "$TARGET_SPEC" "$p_soc" "$p_plat"; then
            select_device_manually
            return 0
        fi

        confirm_device_special_notes "$TARGET_SPEC"
        return 0
    fi

    if [ "$status" = "PENDING_RELEASE" ] || [ "$status" = "COMMUNITY_RESERVED" ]; then
        TARGET_SPEC="$(json_get "$match_json" "spec")"
        TARGET_DISPLAY="$(json_get "$match_json" "display")"
        TARGET_VERSION="local-build"
        TARGET_IMG_URL=""
        TARGET_SHA256=""
        local matched_tok p_note
        matched_tok="$(json_get "$match_json" "matched")"
        p_note="$(json_get "$match_json" "note")"

        echo ""
        printf "${C_YELLOW}================================================================================${C_RESET}\n"
        if [ "$status" = "PENDING_RELEASE" ]; then
            printf "${C_CYAN}[提示] 已识别到已建档适配机型（待上游合入 Nightly/正式版）: %s  [匹配特征: %s]${C_RESET}\n" "$TARGET_DISPLAY" "$matched_tok"
            printf "${C_CYAN}       说明: %s${C_RESET}\n" "$p_note"
            printf "${C_GRAY}       上游合入并发布 Nightly 或正式版 update.json 后，本脚本将自动解锁在线下载，无需更新脚本。${C_RESET}\n"
        else
            printf "${C_YELLOW}[提示] 已识别到社区独立审计预留机型: %s  [匹配特征: %s]${C_RESET}\n" "$TARGET_DISPLAY" "$matched_tok"
            printf "${C_YELLOW}       说明: %s${C_RESET}\n" "$p_note"
            printf "${C_GRAY}       严守上游 LICENSE 第 2.4 条，本脚本不提供也不搬运任何预编译固件。${C_RESET}\n"
        fi
        printf "${C_YELLOW}================================================================================${C_RESET}\n"

        if ! check_soc_mismatch_and_guard "$TARGET_SPEC" "$p_soc" "$p_plat"; then
            select_device_manually
            return 0
        fi

        local lp="$OPT_LOCAL_IMG"
        if [ -z "$lp" ]; then
            if has_device_special_notes "$TARGET_SPEC"; then
                print_device_special_notes "$TARGET_SPEC"
            fi
            echo ""
            printf "${C_CYAN}您现在可以：${C_RESET}\n"
            echo "  - 若已自行从源码编译该机型对应的 PABL-FB 镜像，可直接拖入本地 .img 路径继续（仍将强制校验 ARMd/_FVH 与 pabl_fb.device=$TARGET_SPEC）；"
            echo "  - 或命令行重新运行: bash mac.linux一键伪回锁.sh --local-img <本地镜像路径>"
            printf "${C_YELLOW}  - 如装了伪装机型等模块导致识别错误，确认自己为支持机型，可输入 m 手动选择真实机型；${C_RESET}\n"
            echo "  - 直接按回车退出（未对手机做任何修改）。"
            local in_path
            read -r -p "请拖入本地自建 .img 路径（输入 m 手动选机型，留空直接安全退出）: " in_path
            in_path="${in_path%\"}"; in_path="${in_path#\"}"; in_path="${in_path%\'}"; in_path="${in_path#\'}"
            if [ -z "$in_path" ]; then
                die "当前机型尚未在官方 update.json 发布且未提供本地自建镜像，已安全退出（未对手机做任何修改）。"
            fi
            if [ "$(to_lower "$in_path")" = "m" ]; then
                select_device_manually
                return 0
            fi
            [ -f "$in_path" ] || die "指定的本地镜像文件不存在: $in_path（未对手机做任何修改）。"
            lp="$in_path"
        fi

        confirm_device_special_notes "$TARGET_SPEC"
        TARGET_LOCAL_IMG="$lp"
        ok "已启用本地自建镜像通道: $TARGET_DISPLAY <- $TARGET_LOCAL_IMG"
        return 0
    fi

    # 不支持或仅 AVB2 透传（mayfly）-> 立即告警并暂停，附带伪装机型模块提示
    echo ""
    printf "${C_RED}################################################################################${C_RESET}\n"
    if [ "$status" = "NON_NOAVB" ]; then
        printf "${C_RED}[!] 严重警告：识别到设备为 Xiaomi 12S (sm8475/xiaomi-mayfly)！${C_RESET}\n"
        printf "${C_RED}[!] 原作者官方明确该机型不支持 NO_AVB 伪回锁（仅支持 AVB2 透传参考实现）！${C_RESET}\n"
        printf "${C_RED}[!] 强行对此机型执行 NO_AVB 分区改名会导致无法开机/变砖！${C_RESET}\n"
    else
        printf "${C_RED}[!] 严重警告：当前设备不在支持机型列表中！${C_RESET}\n"
        printf "${C_RED}[!] 识别到的特征: %s${C_RESET}\n" "${cands[*]}"
        printf "${C_RED}[!] 非支持机型强行刷入不同机型的 UEFI 固件极易导致设备黑砖！${C_RESET}\n"
    fi
    echo ""
    printf "${C_YELLOW}>>> 如装了伪装机型等模块导致识别错误，确认自己为支持机型，可按回车继续 <<<${C_RESET}\n"
    printf "${C_RED}>>> 如果您的设备不在上方支持列表中，请立即按 Ctrl+C 或关闭本窗口退出！ <<<${C_RESET}\n"
    printf "${C_RED}################################################################################${C_RESET}\n"
    echo ""
    read -r -p "确认自己为支持机型请按回车继续（非支持机型请直接关闭窗口）..." _
    select_device_manually
}

# ==============================================================================
write_rescue_guide() {
    local bak_dir="$1"
    local slot="$2"
    local disp="$3"
    local slot_up
    slot_up="$(to_upper "$slot")"
    cat > "$bak_dir/失败救援指南.txt" <<EOF
================================================================================
PABL-FB 自动化伪回锁 —— 失败排障与救砖指南（请妥善保管本备份文件夹！）
================================================================================
原作者: coolapk@WASD_Destroy (https://github.com/WASDDestroy/post-abl-fastboot)
二改及封装自动化脚本: coolapk@許憶 (https://github.com/xuyi726/pabl-fb-auto-relock)
目标机型: $disp
活动槽位: _$slot
备份目录: $bak_dir

一、手机分区是否被修改？
  1. 在「体检 / 备份 / 下载 / 校验 / 打包」阶段报错 => 手机分区一字节未改，100% 安全。
  2. 写盘回读失败并显示「自动回滚成功」 => 已自动还原原厂镜像，安全。
  3. 刷入完成重启后出现黄色报错 / 寄存器转储 / 反复重启 => 请看下方恢复命令！

二、重启后遇到黄色报错 / 反复重启怎么救回？
  1. 先长按「电源键 + 音量下」10~15 秒强制重启试一次（排除偶发竞态）。
  2. 若持续报错，通常是当前系统版本 ABL/XBL 不支持 NO_AVB（如澎湃 4 / 2026-02+ 新版 abl）：
     - Redmi K90 Ultra (warsaw) 须使用 3.0.302.0 版 ABL+XBL；
     - Xiaomi 15 Pro (haotian) 澎湃 4 须配 2026-01 官方签名 abl (ARB=0)；
     - Xiaomi 15 (dada) OS4.0.5.0 须配 2026-01-30 官方签名 abl (ARB=0，无需 xbl)；
     - Xiaomi 15 Ultra (xuanyuan) OS4.0.5.0+ 须配 OS4.0.4.0 官方签名 abl (保留原版 xbl，先查 ARB)；
     - Redmi Turbo 4 Pro (onyx) 须使用 OS3.0.11.0.WOLCNXM (3.0.306.0) 官方签名 abl (无需 xbl，确认 A 槽)；
     - Redmi K80 Pro (miro) OS4.0.4.0 须配 OS3.0.5.0.WOMCNXM 官方签名 abl (保留原版 xbl，先查 ARB)；
     - 开机 Root 模式可运行 bash "$SCRIPT_DIR/mac.linux一键伪回锁.sh" --flash-abl-xbl 安全刷入兼容官方签名 abl/xbl。
  3. 手机长按「音量下」进入原厂 Fastboot，执行以下两条命令立即无损恢复原厂（*顺序严禁颠倒*）：

     "$FASTBOOT_BIN" flash partition:4 "$bak_dir/gpt_staged/Stock_GPT_both4_${slot_up}.bin"
     "$FASTBOOT_BIN" flash boot_${slot} "$bak_dir/partitions_live/boot_${slot}.img"
     "$FASTBOOT_BIN" reboot

三、已在 PABL-FB 界面想退回原厂（撤回伪回锁）：
     bash "$SCRIPT_DIR/mac.linux一键伪回锁.sh" --restore
  或在 PABL-FB 界面手动执行：
     "$FASTBOOT_BIN" flash partition:4 "$bak_dir/gpt_staged/Stock_GPT_both4_${slot_up}.bin"
     "$FASTBOOT_BIN" flash raw_boot_${slot} "$bak_dir/partitions_live/boot_${slot}.img"
     "$FASTBOOT_BIN" reboot

四、开机后手动进 PABL-FB 菜单按键：
  - 小米机型：同时按住 音量上 + 音量下
  - 联想机型：按住 音量下

五、安全红线：
  - 未恢复原厂 GPT4（含 vbmeta_a）与原厂签名 boot 前，严禁执行 fastboot oem lock 真回锁！
  - 切勿无人看管长期停留在 PABL-FB 界面充电！
EOF
}

# ==============================================================================
# 5. ADB Root 底层读写原语
# ==============================================================================
USE_SU=0

detect_adb_root() {
    local id0 id_su
    id0="$(adb_sh "$CONN_SERIAL" 0 "id -u" 2>/dev/null | tr -d '[:space:]')"
    if [ "$id0" = "0" ]; then
        USE_SU=0
        ok "Root 权限验证通过（模式: adbd root）"
        return 0
    fi
    id_su="$(adb_sh "$CONN_SERIAL" 1 "id -u" 2>/dev/null | tr -d '[:space:]')"
    if [ "$id_su" = "0" ]; then
        USE_SU=1
        ok "Root 权限验证通过（模式: su -c）"
        return 0
    fi
    die "未获取到设备 Root 权限 (shell uid=${id0:-?}, su uid=${id_su:-?})。请在 Root 管理器授予 Shell 权限后重试，或进入 Fastboot 模式运行。"
}

adb_preflight_checks() {
    info "执行刷前安全体检（电量 / OTA 状态 / 临时空间）..."
    local lvl
    lvl="$(adb_sh "$CONN_SERIAL" "$USE_SU" "dumpsys battery 2>/dev/null | sed -n 's/.*level:[[:space:]]*//p' | head -n 1" | tr -d '[:space:]')"
    if [ -n "$lvl" ] && [ "$lvl" -eq "$lvl" ] 2>/dev/null; then
        info "当前电池电量: ${lvl}%"
        if [ "$lvl" -lt 20 ]; then
            die "当前电量仅 ${lvl}%（低于 20% 安全红线）！请先充电至 20% 以上再执行。"
        fi
    fi

    local ota_chk
    ota_chk="$(adb_sh "$CONN_SERIAL" "$USE_SU" 'cur=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null); comp=$(cat /data/misc/update_engine/prefs/update-completed-on-boot-id 2>/dev/null); if [ -n "$cur" ] && [ "$cur" = "$comp" ]; then echo PENDING_REBOOT; fi; if [ -x /data/adb/modules/pabl_ota_bridge/bin/pabld ]; then /data/adb/modules/pabl_ota_bridge/bin/pabld ota-check >/dev/null 2>&1; [ $? -eq 2 ] && echo PABLD_BUSY; fi')"
    if printf '%s' "$ota_chk" | grep -Eq 'PENDING_REBOOT|PABLD_BUSY'; then
        die "检测到系统有正在进行或待重启生效的 OTA 更新！请先重启手机完成更新后再执行。"
    fi

    local avail_kb
    avail_kb="$(adb_sh "$CONN_SERIAL" "$USE_SU" "df -k /data/local/tmp 2>/dev/null | tail -n 1 | awk '{print \$4}'" | tr -d '[:space:]')"
    if [ -n "$avail_kb" ] && [ "$avail_kb" -eq "$avail_kb" ] 2>/dev/null; then
        local avail_mb=$((avail_kb / 1024))
        info "手机 /data/local/tmp 可用空间: ${avail_mb} MiB"
        if [ "$avail_mb" -lt 256 ]; then
            die "手机 /data/local/tmp 可用空间仅 ${avail_mb} MiB（至少需要 256 MiB），请清理后重试。"
        fi
    fi
    ok "刷前安全体检全部通过！"
}

LUN4_DISK=""
LUN4_SS=4096
LUN4_SECTORS=0

discover_lun4_disk() {
    local p out
    LUN4_DISK=""
    for p in boot_a abl_a uefi_a vbmeta_b boot_b abl_b vbmeta_a xbmeta_a; do
        out="$(adb_sh "$CONN_SERIAL" "$USE_SU" "if [ -e /dev/block/by-name/$p ]; then readlink -f /dev/block/by-name/$p; fi" | tr -d '[:space:]')"
        if printf '%s' "$out" | grep -Eq '^/dev/block/(sd[a-z]+|vd[a-z]+)[0-9]+$'; then
            LUN4_DISK="$(printf '%s' "$out" | sed -E 's/[0-9]+$//')"
            break
        elif printf '%s' "$out" | grep -Eq '^/dev/block/(mmcblk|nvme[0-9]+n)[0-9]+p[0-9]+$'; then
            LUN4_DISK="$(printf '%s' "$out" | sed -E 's/p[0-9]+$//')"
            break
        fi
    done
    [ -n "$LUN4_DISK" ] || die "无法自动探测 LUN4 整盘块设备节点。"

    local dname geom ss bytes sz512
    dname="$(basename "$LUN4_DISK")"
    geom="$(adb_sh "$CONN_SERIAL" "$USE_SU" "test -b '$LUN4_DISK' || exit 2; ss=\$(blockdev --getss '$LUN4_DISK' 2>/dev/null || cat /sys/block/$dname/queue/logical_block_size 2>/dev/null); bytes=\$(blockdev --getsize64 '$LUN4_DISK' 2>/dev/null || true); sz512=\$(cat /sys/block/$dname/size 2>/dev/null || true); printf 'ss=%s\nbytes=%s\nsz512=%s\n' \"\$ss\" \"\$bytes\" \"\$sz512\"")"
    ss="$(printf '%s\n' "$geom" | sed -n 's/^ss=//p')"
    bytes="$(printf '%s\n' "$geom" | sed -n 's/^bytes=//p')"
    sz512="$(printf '%s\n' "$geom" | sed -n 's/^sz512=//p')"
    if [ "$ss" != "4096" ] && [ "$ss" != "512" ]; then
        die "不支持的 LUN4 扇区大小: $ss"
    fi
    if [ -z "$bytes" ] && [ -n "$sz512" ]; then
        bytes=$((sz512 * 512))
    fi
    [ -n "$bytes" ] && [ "$bytes" -gt 0 ] || die "无效的 LUN4 磁盘容量: $bytes"
    LUN4_SS="$ss"
    LUN4_SECTORS=$((bytes / ss))
    ok "LUN4 节点: $LUN4_DISK (扇区=${LUN4_SS}B, 总扇区=$LUN4_SECTORS)"
}

resolve_part_block() {
    local pname="$1"
    adb_sh "$CONN_SERIAL" "$USE_SU" "p=\$(readlink -f '/dev/block/by-name/$pname' 2>/dev/null) || exit 2; test -b \"\$p\" || exit 3; sz=\$(blockdev --getsize64 \"\$p\" 2>/dev/null) || exit 4; printf '%s|%s\n' \"\$p\" \"\$sz\"" 2>/dev/null | head -n 1
}

pull_block_range() {
    local bpath="$1" bs="$2" skip="$3" count="$4" dest="$5"
    local rtmp="/data/local/tmp/pabl_rd_$$_${RANDOM}.bin"
    local exp=$((bs * count))
    adb_sh "$CONN_SERIAL" "$USE_SU" "dd if='$bpath' of='$rtmp' bs=$bs skip=$skip count=$count 2>/dev/null && chmod 0644 '$rtmp'" >/dev/null || {
        adb_sh "$CONN_SERIAL" "$USE_SU" "rm -f '$rtmp'" >/dev/null 2>&1 || true
        die "读取块设备失败: $bpath"
    }
    adb_run "$CONN_SERIAL" pull "$rtmp" "$dest" >/dev/null || {
        adb_sh "$CONN_SERIAL" "$USE_SU" "rm -f '$rtmp'" >/dev/null 2>&1 || true
        die "拉取块数据失败: $bpath"
    }
    adb_sh "$CONN_SERIAL" "$USE_SU" "rm -f '$rtmp'" >/dev/null 2>&1 || true
    local got_sz
    got_sz="$(python3 -c 'import os,sys; print(os.path.getsize(sys.argv[1]))' "$dest")"
    [ "$got_sz" -eq "$exp" ] || die "块读取尺寸不匹配: 实际=$got_sz, 期望=$exp"
}

backup_full_partition() {
    local pname="$1" bpath="$2" pbytes="$3" outdir="$4"
    mkdir -p "$outdir"
    local dest="$outdir/${pname}.img"
    local rtmp="/data/local/tmp/pabl_bak_${pname}_$$.bin"
    local remote_sha=""
    remote_sha="$(adb_sh "$CONN_SERIAL" "$USE_SU" "dd if='$bpath' of='$rtmp' bs=4096 2>/dev/null && sync && chmod 0644 '$rtmp' && (chown shell:shell '$rtmp' 2>/dev/null || true) && (restorecon '$rtmp' 2>/dev/null || true) && sha256sum '$rtmp' | tr -s ' \t' ' ' | cut -d' ' -f1" 2>/dev/null | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]' || true)"
    if [ "${#remote_sha}" -ne 64 ]; then
        remote_sha=""
    fi

    local ok_pull=0 att got_sz got_sha
    for att in 1 2; do
        rm -f "$dest"
        if adb_run "$CONN_SERIAL" pull "$rtmp" "$dest" >/dev/null 2>&1; then
            got_sz="$(python3 -c 'import os,sys; print(os.path.getsize(sys.argv[1]))' "$dest" 2>/dev/null || echo -1)"
            if [ "$got_sz" -eq "$pbytes" ] 2>/dev/null; then
                got_sha="$(python3 "$CORE_PY" sha256 "$dest")"
                if [ -z "$remote_sha" ] || [ "$got_sha" = "$remote_sha" ]; then
                    ok_pull=1
                    break
                fi
            fi
        fi
        sleep 1
    done

    if [ "$ok_pull" -ne 1 ]; then
        warn "adb pull ${pname} 未成功，自动切换 adb exec-out 流式备份并校验 SHA-256..."
        rm -f "$dest"
        local ex_cmd="cat $rtmp"
        if [ "$USE_SU" = "1" ] || [ "$USE_SU" = "true" ]; then
            ex_cmd="su -c 'cat $rtmp'"
        fi
        if adb_run "$CONN_SERIAL" exec-out "$ex_cmd" > "$dest"; then
            got_sz="$(python3 -c 'import os,sys; print(os.path.getsize(sys.argv[1]))' "$dest" 2>/dev/null || echo -1)"
            if [ "$got_sz" -eq "$pbytes" ] 2>/dev/null; then
                got_sha="$(python3 "$CORE_PY" sha256 "$dest")"
                if [ -z "$remote_sha" ] || [ "$got_sha" = "$remote_sha" ]; then
                    ok_pull=1
                    ok "已通过 adb exec-out 流式兜底完整备份 ${pname}（SHA-256 一致）！"
                fi
            fi
        fi
    fi

    adb_sh "$CONN_SERIAL" "$USE_SU" "rm -f '$rtmp'" >/dev/null 2>&1 || true
    if [ "$ok_pull" -ne 1 ]; then
        rm -f "$dest"
        return 1
    fi
    return 0
}

extract_live_gpt() {
    local outdir="$1"
    mkdir -p "$outdir"
    local probe="$outdir/.gpt_probe.tmp"
    local main_f="$outdir/gpt_main4.bin"
    local bak_f="$outdir/gpt_backup4.bin"

    pull_block_range "$LUN4_DISK" "$LUN4_SS" 0 2 "$probe"
    local hj
    hj="$(python3 "$CORE_PY" parse-gpt-header "$probe" --sector-size "$LUN4_SS")"
    [ "$(json_get "$hj" "ok")" = "true" ] || die "解析主 GPT 头失败: $(json_get "$hj" "error")"
    local main_secs bak_lba
    main_secs="$(json_get "$hj" "main_sectors")"
    bak_lba="$(json_get "$hj" "backup_lba")"

    pull_block_range "$LUN4_DISK" "$LUN4_SS" 0 "$main_secs" "$main_f"
    pull_block_range "$LUN4_DISK" "$LUN4_SS" "$bak_lba" 1 "$probe"
    local bhj
    bhj="$(python3 "$CORE_PY" parse-gpt-header "$probe" --sector-size "$LUN4_SS" --backup)"
    [ "$(json_get "$bhj" "ok")" = "true" ] || die "解析备 GPT 头失败: $(json_get "$bhj" "error")"
    local bak_arr_lba bak_secs
    bak_arr_lba="$(json_get "$bhj" "part_entry_lba")"
    bak_secs=$((bak_lba - bak_arr_lba + 1))

    pull_block_range "$LUN4_DISK" "$LUN4_SS" "$bak_arr_lba" "$bak_secs" "$bak_f"
    rm -f "$probe"
}

readback_sha256() {
    local bpath="$1" nbytes="$2" bs="$3" skip_secs="$4"
    local cmd
    if [ $((nbytes % bs)) -eq 0 ]; then
        local cnt=$((nbytes / bs))
        if [ "$skip_secs" -gt 0 ]; then
            cmd="dd if='$bpath' bs=$bs skip=$skip_secs count=$cnt 2>/dev/null | sha256sum | tr -s ' \t' ' ' | cut -d' ' -f1"
        else
            cmd="dd if='$bpath' bs=$bs count=$cnt 2>/dev/null | sha256sum | tr -s ' \t' ' ' | cut -d' ' -f1"
        fi
    else
        cmd="head -c $nbytes '$bpath' 2>/dev/null | sha256sum | tr -s ' \t' ' ' | cut -d' ' -f1"
    fi
    adb_sh "$CONN_SERIAL" "$USE_SU" "$cmd" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]'
}

write_block_verified() {
    local local_f="$1" bpath="$2" bs="$3" seek_secs="$4" exp_sha="$5"
    local sz
    sz="$(python3 -c 'import os,sys; print(os.path.getsize(sys.argv[1]))' "$local_f")"
    local rtmp="/data/local/tmp/pabl_wr_$$_${RANDOM}.bin"
    adb_run "$CONN_SERIAL" push "$local_f" "$rtmp" >/dev/null || return 1

    local bname pname
    bname="$(basename "$bpath")"
    pname="$(printf '%s' "$bname" | sed -E 's/p?[0-9]+$//')"
    adb_sh "$CONN_SERIAL" "$USE_SU" "for p in /sys/block/$bname/force_ro /sys/class/block/$bname/force_ro /sys/block/$pname/force_ro /sys/class/block/$pname/force_ro; do [ -e \"\$p\" ] && echo 0 > \"\$p\" 2>/dev/null || true; done; blockdev --setrw '$bpath' 2>/dev/null || true" >/dev/null 2>&1 || true

    if ! adb_sh "$CONN_SERIAL" "$USE_SU" "dd if='$rtmp' of='$bpath' bs=$bs seek=$seek_secs conv=fsync 2>/dev/null && sync && (blockdev --flushbufs '$bpath' 2>/dev/null || true)" >/dev/null; then
        adb_sh "$CONN_SERIAL" "$USE_SU" "rm -f '$rtmp'" >/dev/null 2>&1 || true
        return 1
    fi
    adb_sh "$CONN_SERIAL" "$USE_SU" "rm -f '$rtmp'" >/dev/null 2>&1 || true

    local got_sha
    got_sha="$(readback_sha256 "$bpath" "$sz" "$bs" "$seek_secs")"
    if [ "$got_sha" != "$(to_lower "$exp_sha")" ]; then
        err "回读 SHA-256 不一致 ($bpath, seek=$seek_secs): 实际=$got_sha, 期望=$exp_sha"
        return 1
    fi
    return 0
}

resolve_misc_part() {
    local out
    out="$(adb_sh "$CONN_SERIAL" "$USE_SU" 'for c in /dev/block/by-name/misc /dev/block/bootdevice/by-name/misc /dev/block/platform/soc/1d84000.ufshc/by-name/misc /dev/block/platform/soc/*/by-name/misc; do if [ -e "$c" ]; then p=$(readlink -f "$c" 2>/dev/null || echo "$c"); if [ -b "$p" ]; then sz=$(blockdev --getsize64 "$p" 2>/dev/null || echo 0); echo "$p|$sz"; break; fi; fi; done' 2>/dev/null | grep -E '^/dev/.+\|[0-9]+$' | head -n 1 || true)"
    [ -n "$out" ] || return 1
    local p="${out%%|*}" sz="${out##*|}"
    [ "$sz" -ge 8192 ] 2>/dev/null || return 1
    printf '%s|%s\n' "$p" "$sz"
}

MISC_AUTO_OK=0
MISC_LICENSE_ACC="false"

set_misc_primary_boot_android() {
    local bak_dir="$1" dry_only="${2:-0}"
    MISC_AUTO_OK=0
    MISC_LICENSE_ACC="false"
    local minfo
    if ! minfo="$(resolve_misc_part)"; then
        warn "未探测到可用的 misc 块设备（或容量小于 8 KiB），已跳过自动切换 Primary Boot OS。"
        return 0
    fi
    local mblk="${minfo%%|*}"
    local m_orig="$bak_dir/misc_lba1_orig.bin"
    local m_new="$bak_dir/misc_lba1_android.bin"
    local rtmp="/data/local/tmp/pabl_misc_$$.bin"
    if ! adb_sh "$CONN_SERIAL" "$USE_SU" "dd if='$mblk' of='$rtmp' bs=4096 skip=1 count=1 2>/dev/null && chmod 0644 '$rtmp'" >/dev/null || \
       ! adb_run "$CONN_SERIAL" pull "$rtmp" "$m_orig" >/dev/null; then
        adb_sh "$CONN_SERIAL" "$USE_SU" "rm -f '$rtmp'" >/dev/null 2>&1 || true
        warn "读取 misc+0x1000 失败（已跳过自动切换，不影响已刷入的 boot/GPT）。"
        return 0
    fi
    adb_sh "$CONN_SERIAL" "$USE_SU" "rm -f '$rtmp'" >/dev/null 2>&1 || true
    local pjson pok pchanged paction p_in_sha p_out_sha perr
    pjson="$(python3 "$CORE_PY" patch-misc-primary-boot --input "$m_orig" --out "$m_new")"
    pok="$(json_get "$pjson" "ok")"
    pchanged="$(json_get "$pjson" "changed")"
    paction="$(json_get "$pjson" "action")"
    MISC_LICENSE_ACC="$(json_get "$pjson" "license_accepted")"
    if [ "$pok" != "true" ]; then
        perr="$(json_get "$pjson" "error")"
        warn "已安全跳过自动切换 Primary Boot OS: $perr"
        return 0
    fi
    if [ "$pchanged" != "true" ]; then
        MISC_AUTO_OK=1
        ok "misc+0x1000 默认启动系统 (Primary Boot OS) 已是 Android (Trailing Boot)，无需重复写入！"
        return 0
    fi
    if [ "$dry_only" = "1" ]; then
        MISC_AUTO_OK=1
        ok "[DryRun] misc+0x1000 配置块演练生成并自检通过（$paction，license_accepted=$MISC_LICENSE_ACC，未写入手机）！"
        return 0
    fi
    p_in_sha="$(json_get "$pjson" "input_sha256")"
    p_out_sha="$(json_get "$pjson" "output_sha256")"
    if write_block_verified "$m_new" "$mblk" 4096 1 "$p_out_sha"; then
        MISC_AUTO_OK=1
        ok "已自动将 Primary Boot OS 切换为 Android (Trailing Boot)！(misc+0x1000 4 KiB RMW + 回读 SHA-256 校验通过，原块已备份至 misc_lba1_orig.bin)"
    else
        warn "写入 misc+0x1000 失败，正在尝试自动恢复原厂 misc_lba1_orig.bin（不回滚已校验通过的 boot/GPT）..."
        if write_block_verified "$m_orig" "$mblk" 4096 1 "$p_in_sha"; then
            ok "misc_lba1_orig.bin 已自动恢复并通过回读校验。"
        else
            warn "misc+0x1000 恢复未确认成功（不影响进入 PABL-FB，可在 PABL Settings 手动设置）。"
        fi
    fi
    return 0
}

complete_post_reboot_primary_boot_android() {
    local dev_ser="$1"
    local dev_spec="$2"
    local timeout_sec="${3:-180}"
    echo ""
    info "正在自动监听设备首次进入 PABL-FB（最多等待 ${timeout_sec} 秒，按 Ctrl+C 可随时跳过）..."
    info "请在手机屏幕弹出非商业许可协议后等待 10 秒倒计时并按电源键同意；"
    info "同意后若进入 PABL-FB 菜单，脚本会自动执行 oem set-primary-boot android 并自动开机进入 Android！"

    local start_ts now_ts
    start_ts="$(date +%s)"
    sleep 8
    local stock_fb_ticks=0
    local skipped_other=0

    while true; do
        now_ts="$(date +%s)"
        if [ $((now_ts - start_ts)) -ge "$timeout_sec" ]; then
            break
        fi

        # 1) 优先探测 PABL-FB Fastboot
        local fb_out fb_lines fb_count fb_cand
        fb_out="$("$FASTBOOT_BIN" devices 2>/dev/null | tr -d '\r' || true)"
        fb_lines="$(printf '%s\n' "$fb_out" | awk '$2=="fastboot"{print $1}')"
        fb_count=0
        fb_cand=""
        if [ -n "$fb_lines" ]; then
            if printf '%s\n' "$fb_lines" | grep -Fxq "$dev_ser"; then
                fb_cand="$dev_ser"
            else
                fb_count="$(printf '%s\n' "$fb_lines" | wc -l | tr -d '[:space:]')"
                if [ "$fb_count" -eq 1 ]; then
                    fb_cand="$(printf '%s\n' "$fb_lines" | head -n 1)"
                fi
            fi
        fi

        if [ -n "$fb_cand" ]; then
            local pabl_dev
            pabl_dev="$(fb_getvar "$fb_cand" pabl-fb-device)"
            if [ -n "$pabl_dev" ]; then
                stock_fb_ticks=0
                if [ "$(to_lower "$pabl_dev")" != "$(to_lower "$dev_spec")" ]; then
                    if [ "$skipped_other" -eq 0 ]; then
                        warn "检测到另一台 PABL-FB 设备 ($fb_cand, $pabl_dev)，与当前目标 ($dev_spec) 不匹配，已忽略。"
                        skipped_other=1
                    fi
                else
                    info "检测到设备已进入 PABL-FB Fastboot ($fb_cand, pabl-fb-device=$pabl_dev)，正在补设默认启动系统..."
                    local set_out set_rc=0
                    set_out="$(fb_run "$fb_cand" oem set-primary-boot android 2>&1)" || set_rc=$?
                    if [ "$set_rc" -eq 0 ]; then
                        local ver_out ver_rc=0
                        ver_out="$(fb_run "$fb_cand" oem set-primary-boot 2>&1)" || ver_rc=$?
                        if { [ "$ver_rc" -eq 0 ] && printf '%s' "$ver_out" | grep -Eiq 'primary-boot-os:[[:space:]]*android'; } || printf '%s' "$set_out" | grep -Eiq 'primary-boot-os:[[:space:]]*android'; then
                            ok "已通过 PABL-FB 官方 Fastboot 接口将 Primary Boot OS 设为 Android (Trailing Boot)（UEFI 持久化已校验）！"
                        else
                            ok "已向 PABL-FB 发送 oem set-primary-boot android 并收到成功应答！"
                        fi
                        if fb_run "$fb_cand" continue >/dev/null 2>&1; then
                            ok "已自动发送 fastboot continue，手机正在开机进入伪回锁 Android 系统！"
                        else
                            warn "启动项已设置完成，请在手机屏幕手动选中 START 开机。"
                        fi
                        return 0
                    else
                        warn "当前 PABL-FB 固件执行 oem set-primary-boot android 失败: $set_out"
                        warn "请在手机『PABL 设置 (PABL Settings)』中手动切换一次『Android (Trailing Boot)』，再选 START 开机（之后会永久保持）。"
                        return 1
                    fi
                fi
            else
                stock_fb_ticks=$((stock_fb_ticks + 1))
                if [ "$stock_fb_ticks" -ge 3 ]; then
                    warn "检测到设备停留在原厂 Fastboot ($fb_cand)，尚未进入 PABL-FB；请先排查 ABL/XBL 版本或槽位状态。"
                    return 1
                fi
            fi
        else
            stock_fb_ticks=0
        fi

        # 2) 若步骤 [7/8] 已直接生效，手机会跳过 PABL-FB 菜单直接进入 Android
        if [ $((now_ts - start_ts)) -ge 15 ]; then
            local adb_out bc
            adb_out="$("$ADB_BIN" devices 2>/dev/null | tail -n +2 | tr -d '\r' || true)"
            if printf '%s\n' "$adb_out" | awk -v s="$dev_ser" '$1==s && $2=="device"{found=1} END{exit !found}'; then
                bc="$(adb_run "$dev_ser" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r[:space:]' || true)"
                if [ "$bc" = "1" ]; then
                    ok "手机已直接自动进入 Android 系统，默认启动系统已生效，无需补设！"
                    return 0
                fi
            fi
        fi

        sleep 2
    done

    warn "等待超时（${timeout_sec} 秒内未检测到 PABL-FB Fastboot 或 Android 开机完成），本次刷入已完成且不受影响。"
    info "若手机仍停在 PABL-FB 界面，请在『PABL 设置 (PABL Settings)』手动切一次『Android (Trailing Boot)』再选 START（之后会永久保持）。"
    return 1
}

write_flash_state() {
    local bdir="$1" st="$2" ser="$3" spec="$4" slot="$5" mode="$6"
    [ -d "$bdir" ] || return 0
    python3 -c '
import datetime, json, sys
obj = {"state": sys.argv[2], "serial": sys.argv[3], "device_spec": sys.argv[4], "active_slot": sys.argv[5], "mode": sys.argv[6], "updated_at": datetime.datetime.now().isoformat()}
open(sys.argv[1] + "/flash_state.json", "w", encoding="utf-8").write(json.dumps(obj, indent=2, ensure_ascii=False) + "\n")
' "$bdir" "$st" "$ser" "$spec" "$slot" "$mode" 2>/dev/null || true
}

find_online_fb_serial() {
    local pref="${1:-}"
    local out
    out="$("$FASTBOOT_BIN" devices 2>/dev/null || true)"
    local hit=""
    while IFS= read -r line; do
        case "$line" in
            *fastboot*)
                local s="${line%%[[:space:]]*}"
                if [ -z "$pref" ] || [ "$s" = "$pref" ]; then
                    hit="$s"
                    break
                fi
                ;;
        esac
    done <<EOF
$out
EOF
    printf '%s' "$hit"
}

try_auto_repair_via_fastboot() {
    local bdir="$1" ser="$2" slot="$3" wait_sec="${4:-0}" do_reboot="${5:-0}"
    [ -d "$bdir" ] || return 1
    [ "$slot" = "b" ] || slot="a"
    local slot_up
    slot_up="$(to_upper "$slot")"
    local fb_both="$bdir/gpt_staged/Stock_GPT_both4_${slot_up}.bin"
    if [ ! -f "$fb_both" ] || [ "$(python3 -c 'import os,sys; print(os.path.getsize(sys.argv[1]))' "$fb_both" 2>/dev/null || echo 0)" -ne 45056 ]; then
        if [ -f "$bdir/gpt_live/gpt_main4.bin" ]; then
            local rj
            rj="$(python3 "$CORE_PY" patch-fastboot-gpt --main "$bdir/gpt_live/gpt_main4.bin" --out-dir "$bdir/gpt_repair_tmp" --mode restore --expect-slot "$slot" 2>/dev/null || true)"
            local cand
            cand="$(json_get "$rj" "fastboot_both_target_path")"
            if [ -n "$cand" ] && [ -f "$cand" ]; then
                fb_both="$cand"
            fi
        fi
    fi
    if [ ! -f "$fb_both" ] || [ "$(python3 -c 'import os,sys; print(os.path.getsize(sys.argv[1]))' "$fb_both" 2>/dev/null || echo 0)" -ne 45056 ]; then
        err "自动修复失败：缺少合法的 45056B Stock_GPT_both4_${slot_up}.bin ($bdir)"
        return 1
    fi

    local stock_boot="$bdir/partitions_live/boot_${slot}.img"
    local boot_valid=0
    if [ -f "$stock_boot" ] && [ -s "$stock_boot" ]; then
        boot_valid=1
        if [ -f "$bdir/backup_manifest.json" ]; then
            local exp_sha got_sha
            exp_sha="$(python3 -c '
import json, sys
try:
    bm = json.load(open(sys.argv[1], encoding="utf-8"))
    for p in bm.get("partitions", []):
        pn = p.get("PartName") or p.get("part_name") or ""
        sh = p.get("Sha256") or p.get("sha256") or ""
        if pn == "boot_" + sys.argv[2] and len(sh) == 64:
            print(sh.lower()); break
except Exception:
    pass
' "$bdir/backup_manifest.json" "$slot" 2>/dev/null || true)"
            if [ -n "$exp_sha" ]; then
                got_sha="$(python3 "$CORE_PY" sha256 "$stock_boot")"
                if [ "$got_sha" != "$exp_sha" ]; then
                    err "自动修复拒绝写入损坏的原厂 boot_${slot}.img（SHA-256 与清单不符）。"
                    boot_valid=0
                fi
            fi
        fi
    fi

    local fb_ser="" elapsed=0
    while true; do
        fb_ser="$(find_online_fb_serial "$ser")"
        [ -n "$fb_ser" ] && break
        [ "$elapsed" -ge "$wait_sec" ] && return 1
        sleep 1
        elapsed=$((elapsed + 1))
    done

    warn "已在 Fastboot 检测到设备 $fb_ser，正在自动按安全顺序修复分区表（先 GPT4，后 boot）..."
    if ! fb_run "$fb_ser" flash partition:4 "$fb_both"; then
        err "  [1/2] Fastboot 自动修复 partition:4 失败！"
        return 1
    fi
    fb_run "$fb_ser" set_active "$slot" >/dev/null 2>&1 || true
    ok "  [1/2] Fastboot 自动修复原厂 LUN4 分区表 (partition:4) 成功！"

    local boot_ok=0
    if [ "$boot_valid" -eq 1 ]; then
        local chk_pabl btarget="boot_${slot}"
        chk_pabl="$(fb_getvar "$fb_ser" pabl-fb-device)"
        [ -n "$chk_pabl" ] && btarget="raw_boot_${slot}"
        if fb_run "$fb_ser" flash "$btarget" "$stock_boot"; then
            boot_ok=1
            ok "  [2/2] Fastboot 自动恢复原厂 $btarget 成功！"
        else
            err "  [2/2] Fastboot 自动恢复 $btarget 失败！"
        fi
    else
        warn "  [2/2] 未找到通过校验的原厂 boot_${slot}.img，已仅完成 LUN4 分区表修复。"
    fi

    if [ "$boot_ok" -eq 1 ]; then
        write_flash_state "$bdir" "rolled_back" "$fb_ser" "" "$slot" "fastboot"
        DEVICE_MODIFIED=0
        ok "自动防砖修复完成！原厂 LUN4 分区表与原厂 boot_${slot} 已全部恢复。"
        if [ "$do_reboot" = "1" ]; then
            info "正在自动重启回原厂系统..."
            fb_run "$fb_ser" reboot >/dev/null 2>&1 || true
        fi
    fi
    return 0
}

auto_recover_interrupted_flash() {
    local hit_info="" hit_dir="" hit_slot="a" hit_spec=""
    hit_info="$(python3 -c '
import json, os, sys
root, serial = sys.argv[1], sys.argv[2]
if not os.path.isdir(root):
    sys.exit(0)
dirs = []
for name in os.listdir(root):
    full = os.path.join(root, name)
    if os.path.isdir(full):
        dirs.append((os.path.getmtime(full), full))
dirs.sort(reverse=True)
for _, full in dirs:
    st_p = os.path.join(full, "flash_state.json")
    mf_p = os.path.join(full, "backup_manifest.json")
    if not (os.path.isfile(st_p) and os.path.isfile(mf_p)):
        continue
    try:
        st = json.load(open(st_p, encoding="utf-8"))
        if st.get("state") == "in_progress" and st.get("serial") == serial:
            print((st.get("active_slot") or "a") + "\t" + (st.get("device_spec") or "") + "\t" + full)
            break
    except Exception:
        pass
' "$BACKUPS_ROOT" "$CONN_SERIAL" 2>/dev/null || true)"
    [ -n "$hit_info" ] || return 1
    hit_slot="${hit_info%%	*}"
    local rest="${hit_info#*	}"
    hit_spec="${rest%%	*}"
    hit_dir="${rest#*	}"
    [ -n "$hit_dir" ] || return 1
    [ "$hit_slot" = "b" ] || hit_slot="a"

    echo ""
    printf "${C_RED}================================================================================${C_RESET}\n"
    printf "${C_RED}【防砖保护已触发：检测到该设备上一次刷写异常中断/未完成！】${C_RESET}\n"
    printf "${C_YELLOW}  设备序列号 : %s${C_RESET}\n" "$CONN_SERIAL"
    printf "${C_YELLOW}  上次机型   : %s (槽位 _%s)${C_RESET}\n" "$hit_spec" "$hit_slot"
    printf "  备份目录   : %s\n" "$hit_dir"
    printf "${C_RED}================================================================================${C_RESET}\n"

    if [ "$CONN_MODE" = "fastboot" ]; then
        warn "设备当前处于 Fastboot，3 秒后将自动修复原厂 LUN4 分区表并恢复原厂 boot_${hit_slot}（按 Ctrl+C 可取消）..."
        sleep 1; echo "  自动修复倒计时: 2 ..."; sleep 1; echo "  自动修复倒计时: 1 ..."; sleep 1
        try_auto_repair_via_fastboot "$hit_dir" "$CONN_SERIAL" "$hit_slot" 0 1 || die "自动修复未完全成功，请查看 $hit_dir/失败救援指南.txt"
        return 0
    else
        warn "检测到设备当前已开机；若上次刷写中断导致分区表异常，可在此直接恢复原厂备份。"
        local ans
        read -r -p "输入 Y 按备份还原原厂，直接回车跳过并继续: " ans
        if [ "$(to_upper "$ans")" = "Y" ]; then
            run_restore_stock
            write_flash_state "$hit_dir" "rolled_back" "$CONN_SERIAL" "$hit_spec" "$hit_slot" "adb"
            return 0
        fi
        write_flash_state "$hit_dir" "dismissed" "$CONN_SERIAL" "$hit_spec" "$hit_slot" "adb"
        return 1
    fi
}

# ==============================================================================
# 6. 模式 A：ADB Root 全自动一键伪回锁
# ==============================================================================
run_adb_auto_relock() {
    detect_adb_root
    adb_preflight_checks

    local ts short_dev bak_dir gpt_live gpt_staged part_bak work_dir
    ts="$(date '+%Y%m%d_%H%M%S')"
    short_dev="${TARGET_SPEC##*/}"
    bak_dir="$BACKUPS_ROOT/${short_dev}_${CONN_SERIAL}_${ts}"
    gpt_live="$bak_dir/gpt_live"
    gpt_staged="$bak_dir/gpt_staged"
    part_bak="$bak_dir/partitions_live"
    work_dir="$bak_dir/work"
    mkdir -p "$gpt_live" "$gpt_staged" "$part_bak" "$work_dir"

    CURRENT_BACKUP_DIR="$bak_dir"
    LOG_FILE="$bak_dir/run.log"
    log_line "Start ADB Auto-Relock for $TARGET_SPEC on $CONN_SERIAL"

    info "步骤 [1/8] 正在探测 LUN4 块设备并读取实时主/备 GPT4..."
    discover_lun4_disk
    extract_live_gpt "$gpt_live"

    local gpt_json
    gpt_json="$(python3 "$CORE_PY" process-live-gpt --main "$gpt_live/gpt_main4.bin" --backup "$gpt_live/gpt_backup4.bin" --out-dir "$gpt_staged" --mode noavb-rename)"
    [ "$(json_get "$gpt_json" "ok")" = "true" ] || die "$(json_get "$gpt_json" "error")"

    local live_slot live_layout target_layout gpt_changed gpt_renamed bak_pe_lba
    live_slot="$(json_get "$gpt_json" "active_slot")"
    live_layout="$(json_get "$gpt_json" "live_layout")"
    target_layout="$(json_get "$gpt_json" "target_layout")"
    gpt_changed="$(json_get "$gpt_json" "changed")"
    gpt_renamed="$(json_get "$gpt_json" "renamed_summary")"
    bak_pe_lba="$(json_get "$gpt_json" "backup_part_entry_lba")"

    if [ -n "$ANDROID_SLOT_PROP" ] && [ "${ANDROID_SLOT_PROP#_}" != "$live_slot" ]; then
        die "严重冲突：Android 当前槽位 ($ANDROID_SLOT_PROP) 与 LUN4 GPT 活动槽位 (_$live_slot) 不一致！请先重启同步槽位。"
    fi
    ok "LUN4 GPT 自检通过！当前布局=$live_layout, 活动槽位=_$live_slot"

    write_rescue_guide "$bak_dir" "$live_slot" "$TARGET_DISPLAY"
    info "已生成专属救援文档: $bak_dir/失败救援指南.txt"

    info "步骤 [2/8] 正在完整备份关键分区至本地安全目录..."
    local boot_info boot_blk boot_bytes
    boot_info="$(resolve_part_block "boot_${live_slot}")"
    [ -n "$boot_info" ] || die "无法定位当前活动槽位分区 boot_${live_slot}。"
    boot_blk="${boot_info%%|*}"
    boot_bytes="${boot_info##*|}"

    backup_full_partition "boot_${live_slot}" "$boot_blk" "$boot_bytes" "$part_bak" || die "备份 boot_${live_slot} 失败！"
    local boot_bak_file="$part_bak/boot_${live_slot}.img"
    local boot_bak_sha
    boot_bak_sha="$(python3 "$CORE_PY" sha256 "$boot_bak_file")"
    ok "已备份 boot_${live_slot} ($((boot_bytes / 1048576)) MiB, sha256=${boot_bak_sha:0:16}...)"

    local ep epi ep_blk ep_sz
    for ep in vbmeta_a xbmeta_a vbmeta_b "init_boot_${live_slot}" "abl_${live_slot}" "xbl_${live_slot}"; do
        epi="$(resolve_part_block "$ep" || true)"
        if [ -n "$epi" ]; then
            ep_blk="${epi%%|*}"
            ep_sz="${epi##*|}"
            if backup_full_partition "$ep" "$ep_blk" "$ep_sz" "$part_bak"; then
                info "  已附带备份 $ep"
            fi
        fi
    done

    python3 -c '
import json, sys, datetime
obj = {
    "created_at": datetime.datetime.now().isoformat(),
    "device_spec": sys.argv[1],
    "device_name": sys.argv[2],
    "serial": sys.argv[3],
    "active_slot": sys.argv[4],
    "lun4_disk": sys.argv[5],
    "sector_size": int(sys.argv[6]),
    "live_layout": sys.argv[7],
    "backup_lba": int(sys.argv[8]),
}
open(sys.argv[9], "w", encoding="utf-8").write(json.dumps(obj, indent=2, ensure_ascii=False) + "\n")
' "$TARGET_SPEC" "$TARGET_DISPLAY" "$CONN_SERIAL" "$live_slot" "$LUN4_DISK" "$LUN4_SS" "$live_layout" "$bak_pe_lba" "$bak_dir/backup_manifest.json"

    local insp_json is_pabl front_dev has_pabt
    insp_json="$(python3 "$CORE_PY" inspect-boot "$boot_bak_file")"
    [ "$(json_get "$insp_json" "ok")" = "true" ] || die "解析本机 boot_${live_slot} 失败: $(json_get "$insp_json" "error")"
    is_pabl="$(json_get "$insp_json" "is_pabl_front")"
    front_dev="$(json_get "$insp_json" "front_device_spec")"
    has_pabt="$(json_get "$insp_json" "has_valid_pabt")"
    ok "当前 boot_${live_slot} 状态: $(json_get "$insp_json" "summary")"

    if [ "$is_pabl" = "true" ]; then
        if [ "$(to_lower "$front_dev")" != "$(to_lower "$TARGET_SPEC")" ]; then
            die "当前槽位已安装 PABL-FB 标识 ($front_dev) 与目标设备 ($TARGET_SPEC) 不一致，已阻断！"
        fi
        if [ "$live_layout" = "noavb-rename" ]; then
            echo ""
            warn "检测到您的设备已完成 NO_AVB 伪回锁（已装 PABL-FB 且 GPT 已为 noavb-rename）！"
            echo "  [1] 更新/重刷最新官方 PABL-FB 前段固件（保留现有尾随内核）"
            echo "  [2] 转为执行【一键还原原厂（撤回伪回锁）】"
            echo "  [0] 退出"
            local ch
            read -r -p "请选择 [默认 1]: " ch
            [ "$ch" = "0" ] && return 0
            if [ "$ch" = "2" ]; then
                run_restore_stock
                return 0
            fi
        fi
    fi

    local pabl_local val_json
    if [ -n "$TARGET_LOCAL_IMG" ]; then
        info "步骤 [3/8] 使用本地自建 PABL-FB 镜像并执行严格格式与设备标识校验..."
        [ -f "$TARGET_LOCAL_IMG" ] || die "本地 PABL-FB 镜像文件不存在: $TARGET_LOCAL_IMG"
        pabl_local="$TARGET_LOCAL_IMG"
        val_json="$(python3 "$CORE_PY" validate-pabl "$pabl_local" --expected-device "$TARGET_SPEC")"
        [ "$(json_get "$val_json" "ok")" = "true" ] || die "本地自建固件校验未通过: $(json_get "$val_json" "error")"
        local local_sha
        local_sha="$(json_get "$val_json" "sha256")"
        ok "本地自建 PABL-FB 镜像校验通过！(SHA-256=${local_sha:0:16}... | UEFI ARMd/_FVH [OK] | pabl_fb.device=$(json_get "$val_json" "device_spec") [OK])"
    else
        info "步骤 [3/8] 正在从 GitHub Release 获取最新固件 ($TARGET_VERSION)..."
        local img_name active_sha dl_ok=0
        img_name="${TARGET_IMG_NAME:-$(basename "$TARGET_IMG_URL")}"
        pabl_local="$DOWNLOAD_DIR/$img_name"
        active_sha="$TARGET_SHA256"
        if download_target_pabl_image "$pabl_local"; then
            dl_ok=1
        elif [ -n "$TARGET_FALLBACK_IMG_URL" ]; then
            warn "上游 Nightly 固件下载失败，自动回退至官方稳定版 (${TARGET_FALLBACK_VER:-stable})..."
            local fb_name="${TARGET_FALLBACK_IMG_NAME:-$(basename "$TARGET_FALLBACK_IMG_URL")}"
            local fb_local="$DOWNLOAD_DIR/$fb_name"
            if download_with_fallback "$TARGET_FALLBACK_IMG_URL" "$fb_local" "$TARGET_FALLBACK_SHA256"; then
                pabl_local="$fb_local"
                active_sha="$TARGET_FALLBACK_SHA256"
                dl_ok=1
            fi
        fi
        if [ "$dl_ok" -ne 1 ]; then
            warn "自动下载失败！如本地已手动下载 $img_name（或对应 Release .zip 压缩包），可拖入路径（留空退出）："
            local mpath
            read -r -p "本地固件或压缩包路径: " mpath
            mpath="${mpath%\"}"; mpath="${mpath#\"}"; mpath="${mpath%\'}"; mpath="${mpath#\'}"
            [ -n "$mpath" ] && [ -f "$mpath" ] || die "未获取到 PABL-FB 固件，已安全退出。"
            case "$(to_lower "$mpath")" in
                *.zip)
                    if [ -n "$TARGET_EXTRACT_ENTRY" ]; then
                        local ex_json
                        ex_json="$(python3 "$CORE_PY" extract-from-zip --zip "$mpath" --entry "$TARGET_EXTRACT_ENTRY" --out "$pabl_local" --expected-sha256 "$active_sha")"
                        [ "$(json_get "$ex_json" "ok")" = "true" ] || die "压缩包提取校验失败: $(json_get "$ex_json" "error")"
                    else
                        pabl_local="$mpath"
                    fi
                    ;;
                *)
                    pabl_local="$mpath"
                    ;;
            esac
        fi

        val_json="$(python3 "$CORE_PY" validate-pabl "$pabl_local" --expected-device "$TARGET_SPEC" --expected-sha256 "$active_sha")"
        [ "$(json_get "$val_json" "ok")" = "true" ] || die "固件校验未通过: $(json_get "$val_json" "error")"
        ok "PABL-FB 固件三重校验全部通过！(SHA-256 [OK] | UEFI ARMd/_FVH [OK] | pabl_fb.device=$(json_get "$val_json" "device_spec") [OK])"
    fi

    local zip_url manifest_ver ota_sha="" ota_local="" stable_zip_url stable_ver
    stable_zip_url="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("zipUrl",""))' "$MANIFEST_FILE")"
    stable_ver="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("version","latest"))' "$MANIFEST_FILE")"
    if [ -n "$TARGET_OTA_ZIP_URL" ]; then
        zip_url="$TARGET_OTA_ZIP_URL"
        manifest_ver="${TARGET_OTA_ZIP_VER:-nightly}"
        ota_sha="$TARGET_OTA_ZIP_SHA256"
    else
        zip_url="$stable_zip_url"
        manifest_ver="$stable_ver"
    fi
    if [ -n "$zip_url" ]; then
        local ota_target="$DOWNLOAD_DIR/pabl_ota_bridge_${manifest_ver}.zip"
        if download_with_fallback "$zip_url" "$ota_target" "$ota_sha"; then
            ota_local="$ota_target"
        elif [ -n "$stable_zip_url" ] && [ "$zip_url" != "$stable_zip_url" ]; then
            warn "Nightly pabl_ota_bridge.zip 下载失败，自动回退至稳定版 ($stable_ver)..."
            local fb_ota="$DOWNLOAD_DIR/pabl_ota_bridge_${stable_ver}.zip"
            if download_with_fallback "$stable_zip_url" "$fb_ota" ""; then
                ota_local="$fb_ota"
            else
                warn "pabl_ota_bridge.zip 下载失败（不影响本次刷入，开机后可自行下载安装）。"
            fi
        else
            warn "pabl_ota_bridge.zip 下载失败（不影响本次刷入，开机后可自行下载安装）。"
        fi
    fi

    info "步骤 [4/8] 正在构建并验证目标 boot_${live_slot} 镜像..."
    local packed_boot="$work_dir/boot_${live_slot}_packed.img"
    local pack_json
    if [ "$is_pabl" = "true" ] && [ "$has_pabt" = "true" ]; then
        pack_json="$(python3 "$CORE_PY" update-front --current "$boot_bak_file" --pabl "$pabl_local" --out "$packed_boot")"
    else
        pack_json="$(python3 "$CORE_PY" pack-trailing --pabl "$pabl_local" --stock "$boot_bak_file" --out "$packed_boot" --target-bytes "$boot_bytes")"
        if [ "$(json_get "$pack_json" "ok")" != "true" ] && [ "$(json_get "$pack_json" "error")" = "NON_AVB_BOOT" ]; then
            warn "当前 boot_${live_slot} 不含官方 AVBf 签名尾（可能是第三方 GKI 内核），推荐使用原厂 boot 以保证最佳兼容性。"
            local yn
            read -r -p "是否仍以标准尾随模式封装当前内核继续？(y/n): " yn
            [ "$(to_lower "$yn")" = "y" ] || die "用户取消封装非 AVB 内核，已安全退出。"
            pack_json="$(python3 "$CORE_PY" pack-trailing --pabl "$pabl_local" --stock "$boot_bak_file" --out "$packed_boot" --target-bytes "$boot_bytes" --allow-non-avb)"
        fi
    fi
    [ "$(json_get "$pack_json" "ok")" = "true" ] || die "尾随内核镜像构建失败: $(json_get "$pack_json" "error")"

    local packed_sha recon_sha mode_used pack_warn
    packed_sha="$(json_get "$pack_json" "output_sha256")"
    recon_sha="$(json_get "$pack_json" "reconstructed_sha256")"
    mode_used="$(json_get "$pack_json" "mode_used")"
    pack_warn="$(json_get "$pack_json" "warning")"
    [ -n "$pack_warn" ] && warn "$pack_warn"
    ok "目标 boot_${live_slot} 构建并自检通过！模式: $mode_used"
    if [ -n "$recon_sha" ]; then
        ok "无损回溯重建证明: 重建原厂 SHA-256 == 备份原厂 SHA-256 (${recon_sha:0:16}...) 100% 一致！"
    fi

    echo ""
    printf "${C_CYAN}========================= 【即将写入计划摘要】 =========================${C_RESET}\n"
    echo "  目标设备 : $TARGET_DISPLAY ($CONN_SERIAL)"
    echo "  活动槽位 : _$live_slot"
    echo "  1) boot_${live_slot} ($boot_blk) <- PABL-FB + 无损尾随内核 (${packed_sha:0:16}...)"
    if [ "$gpt_changed" = "true" ]; then
        echo "  2) LUN4 GPT ($LUN4_DISK) : $live_layout -> $target_layout ($gpt_renamed)"
    else
        echo "  2) LUN4 GPT ($LUN4_DISK) : 已是 $live_layout，无需改写"
    fi
    echo "  3) misc+0x1000 : 自动将 Primary Boot OS 切换为 Android (Trailing Boot)（4 KiB RMW + 回读校验，保留协议确认状态）"
    echo "  原厂备份 : $bak_dir"
    printf "${C_CYAN}========================================================================${C_RESET}\n"

    if [ "$OPT_DRY_RUN" -eq 1 ]; then
        set_misc_primary_boot_android "$bak_dir" 1
        ok "[DryRun 模拟演练模式] 所有校验与镜像生成已完成，未向手机写入任何字节！"
        return 0
    fi

    warn "3 秒后自动开始原子写盘（全程请勿拔线！按 Ctrl+C 可立即取消）..."
    sleep 1; echo "  倒计时: 2 ..."; sleep 1; echo "  倒计时: 1 ..."; sleep 1

    info "步骤 [5/8] 正在写入 boot_${live_slot} 并执行全量回读 SHA-256 校验..."
    write_flash_state "$bak_dir" "in_progress" "$CONN_SERIAL" "$TARGET_SPEC" "$live_slot" "adb"
    DEVICE_MODIFIED=1
    if ! write_block_verified "$packed_boot" "$boot_blk" 4096 0 "$packed_sha"; then
        warn "boot_${live_slot} 写入/回读失败！此时 LUN4 GPT 一字节未动，正在自动回滚还原原厂 boot..."
        if write_block_verified "$boot_bak_file" "$boot_blk" 4096 0 "$boot_bak_sha"; then
            DEVICE_MODIFIED=0
            write_flash_state "$bak_dir" "rolled_back" "$CONN_SERIAL" "$TARGET_SPEC" "$live_slot" "adb"
            ok "自动回滚成功！原厂 boot_${live_slot} 已 100% 还原。"
        else
            err "ADB 自动回滚失败，自动尝试 Fastboot 二级修复..."
            try_auto_repair_via_fastboot "$bak_dir" "$CONN_SERIAL" "$live_slot" 15 1 || \
                err "请立即参考 $bak_dir/失败救援指南.txt 救援！"
        fi
        die "boot_${live_slot} 写入异常已中止。"
    fi
    ok "boot_${live_slot} 写盘及全量回读 SHA-256 校验 100% 通过！"

    if [ "$gpt_changed" = "true" ]; then
        info "步骤 [6/8] 正在写入零空洞更名 LUN4 GPT（先备表、后主表，逐表回读校验）..."
        local p_tgt b_tgt p_sha b_sha bak_orig_sha main_orig_sha
        p_tgt="$(json_get "$gpt_json" "primary_target_path")"
        b_tgt="$(json_get "$gpt_json" "backup_target_path")"
        p_sha="$(json_get "$gpt_json" "primary_target_sha256")"
        b_sha="$(json_get "$gpt_json" "backup_target_sha256")"
        bak_orig_sha="$(python3 "$CORE_PY" sha256 "$gpt_live/gpt_backup4.bin")"
        main_orig_sha="$(python3 "$CORE_PY" sha256 "$gpt_live/gpt_main4.bin")"

        if ! write_block_verified "$b_tgt" "$LUN4_DISK" "$LUN4_SS" "$bak_pe_lba" "$b_sha" || \
           ! write_block_verified "$p_tgt" "$LUN4_DISK" "$LUN4_SS" 0 "$p_sha"; then
            warn "LUN4 GPT 写入/回读失败！正在执行紧急自动回滚（独立恢复原厂备表 -> 主表 -> 原厂 boot）..."
            local bak_ok=0 main_ok=0 boot_ok=0
            write_block_verified "$gpt_live/gpt_backup4.bin" "$LUN4_DISK" "$LUN4_SS" "$bak_pe_lba" "$bak_orig_sha" && bak_ok=1 || err "  备 GPT 回滚失败！"
            write_block_verified "$gpt_live/gpt_main4.bin" "$LUN4_DISK" "$LUN4_SS" 0 "$main_orig_sha" && main_ok=1 || err "  主 GPT 回滚失败！"
            write_block_verified "$boot_bak_file" "$boot_blk" 4096 0 "$boot_bak_sha" && boot_ok=1 || err "  原厂 boot_${live_slot} 回滚失败！"
            if [ "$bak_ok" -eq 1 ] && [ "$main_ok" -eq 1 ] && [ "$boot_ok" -eq 1 ]; then
                DEVICE_MODIFIED=0
                write_flash_state "$bak_dir" "rolled_back" "$CONN_SERIAL" "$TARGET_SPEC" "$live_slot" "adb"
                ok "紧急自动回滚 100% 成功！手机已恢复原始状态。"
            else
                warn "ADB 紧急回滚未全部完成 (bak=$bak_ok main=$main_ok boot=$boot_ok)，自动检测 Fastboot 二级分区表修复..."
                try_auto_repair_via_fastboot "$bak_dir" "$CONN_SERIAL" "$live_slot" 15 1 || \
                    err "请保持数据线连接并立即查看 $bak_dir/失败救援指南.txt（进 Fastboot 重跑脚本将自动修复分区表）！"
            fi
            die "LUN4 GPT 写入异常已中止。"
        fi
        ok "LUN4 主/备 GPT 写盘及回读校验全部通过！"
    else
        info "步骤 [6/8] LUN4 GPT 已是零空洞更名布局，跳过写入。"
    fi
    write_flash_state "$bak_dir" "completed" "$CONN_SERIAL" "$TARGET_SPEC" "$live_slot" "adb"

    info "步骤 [7/8] 正在自动将 PABL Settings -> Primary Boot OS 切换为 Android (Trailing Boot)..."
    set_misc_primary_boot_android "$bak_dir" 0

    info "步骤 [8/8] 推送配套 OTA Bridge 模块到手机..."
    if [ -n "$ota_local" ] && [ -f "$ota_local" ]; then
        if adb_run "$CONN_SERIAL" push "$ota_local" "/sdcard/Download/pabl_ota_bridge.zip" >/dev/null 2>&1; then
            ok "已推送至手机: /sdcard/Download/pabl_ota_bridge.zip"
        else
            warn "推送 pabl_ota_bridge.zip 失败（可开机后手动拷贝）。"
        fi
    fi

    echo ""
    printf "${C_GREEN}================================================================================${C_RESET}\n"
    printf "${C_GREEN}伪回锁刷入全部完成，且所有分区均已通过全量回读 SHA-256 校验！${C_RESET}\n"
    printf "${C_GREEN}================================================================================${C_RESET}\n"
    echo "【接下来只需 3 步即可进入伪回锁 Android 系统】"
    if [ "$MISC_AUTO_OK" -eq 1 ]; then
        if [ "$MISC_LICENSE_ACC" = "true" ]; then
            echo "  1. 脚本已自动将『默认启动系统 (Primary Boot OS)』切换为『Android (Trailing Boot)』，且本机已同意过协议。"
            echo "  2. 重启后无需任何手动操作，手机将直接自动引导进入伪回锁 Android 系统！"
        else
            echo "  1. 重启后手机将首次进入 PABL-FB 界面，并弹出原作者的非商业许可协议（等待 10 秒后按电源键同意）。"
            echo "  2. 脚本已自动为你打包【无损尾随原厂内核】，并已预写『默认启动系统 (Primary Boot OS)』=『Android (Trailing Boot)』。"
            echo "     部分机型（如首次进 PABL-FB 时 misc+0x1000 缺失/被重置）同意协议后会停在 PABL-FB 菜单："
            echo "     若下方选择 y 自动重启，脚本会自动等待你同意协议并通过 fastboot oem set-primary-boot android 补设后自动开机！"
        fi
    else
        echo "  1. 重启后手机将首次进入 PABL-FB 界面，并弹出原作者的非商业许可协议（等待 10 秒后按电源键同意）。"
        echo "  2. 本脚本已为你打包好【无损尾随原厂内核】，无需再手动刷 kernel_boot！"
        echo "     （本次未能自动写入 misc+0x1000）请在 PABL-FB 主界面进入『PABL 设置』-> 将『默认启动系统 (Primary Boot OS)』"
        echo "     切换为『Android (Trailing Boot)』，再返回选中『START』即可正常开机！"
    fi
    echo "  3. 进入 Android 后，在 KernelSU / SukiSU / APatch 安装手机里的"
    echo "     /sdcard/Download/pabl_ota_bridge.zip 官方 OTA Bridge 模块，以支持后续 OTA！"
    echo ""
    printf "${C_YELLOW}  [重要] 完整原厂备份与救砖指南: %s${C_RESET}\n" "$bak_dir"
    printf "${C_GREEN}================================================================================${C_RESET}\n"
    echo ""

    DEVICE_MODIFIED=0
    local rb
    read -r -p "是否现在自动重启手机进入 PABL-FB 并自动补设默认启动系统？(输入 y 立即重启，其他跳过): " rb
    if [ "$(to_lower "$rb")" = "y" ]; then
        adb_run "$CONN_SERIAL" reboot >/dev/null 2>&1 || true
        ok "已发送重启指令！"
        complete_post_reboot_primary_boot_android "$CONN_SERIAL" "$TARGET_SPEC" 180 || true
    fi
}

# ==============================================================================
# 7. 模式 B：Fastboot 模式辅助刷入
# ==============================================================================
run_fastboot_auto_relock() {
    local fb_usr fb_pabl fb_slot fb_unl
    fb_usr="$(fb_getvar "$CONN_SERIAL" is-userspace)"
    if [ "$(to_lower "$fb_usr")" = "yes" ]; then
        warn "检测到设备正处于 userspace fastbootd 模式，无法安全刷写底层 GPT4/boot！"
        local yn
        read -r -p "是否自动执行 fastboot reboot bootloader 重启至底层 Fastboot？(y/n): " yn
        if [ "$(to_lower "$yn")" = "y" ]; then
            fb_run "$CONN_SERIAL" reboot bootloader
            info "已重启至 Bootloader，请等待几秒后重新运行本脚本。"
        fi
        return 0
    fi

    fb_pabl="$(fb_getvar "$CONN_SERIAL" pabl-fb-device)"
    fb_slot="$(to_lower "$(fb_getvar "$CONN_SERIAL" current-slot)")"
    fb_slot="${fb_slot#_}"
    [ "$fb_slot" = "a" ] || [ "$fb_slot" = "b" ] || fb_slot="a"

    local pabl_local val_json
    if [ -n "$TARGET_LOCAL_IMG" ]; then
        [ -f "$TARGET_LOCAL_IMG" ] || die "本地 PABL-FB 镜像不存在: $TARGET_LOCAL_IMG"
        pabl_local="$TARGET_LOCAL_IMG"
        val_json="$(python3 "$CORE_PY" validate-pabl "$pabl_local" --expected-device "$TARGET_SPEC")"
        [ "$(json_get "$val_json" "ok")" = "true" ] || die "本地自建固件校验失败: $(json_get "$val_json" "error")"
        ok "本地自建 PABL-FB 镜像校验通过！(UEFI ARMd/_FVH [OK] | pabl_fb.device=$(json_get "$val_json" "device_spec") [OK])"
    else
        local img_name active_sha dl_ok=0
        img_name="${TARGET_IMG_NAME:-$(basename "$TARGET_IMG_URL")}"
        pabl_local="$DOWNLOAD_DIR/$img_name"
        active_sha="$TARGET_SHA256"
        if download_target_pabl_image "$pabl_local"; then
            dl_ok=1
        elif [ -n "$TARGET_FALLBACK_IMG_URL" ]; then
            warn "上游 Nightly 固件下载失败，自动回退至官方稳定版 (${TARGET_FALLBACK_VER:-stable})..."
            local fb_name="${TARGET_FALLBACK_IMG_NAME:-$(basename "$TARGET_FALLBACK_IMG_URL")}"
            local fb_local="$DOWNLOAD_DIR/$fb_name"
            if download_with_fallback "$TARGET_FALLBACK_IMG_URL" "$fb_local" "$TARGET_FALLBACK_SHA256"; then
                pabl_local="$fb_local"
                active_sha="$TARGET_FALLBACK_SHA256"
                dl_ok=1
            fi
        fi
        [ "$dl_ok" -eq 1 ] || die "无法下载 PABL-FB 固件。"
        val_json="$(python3 "$CORE_PY" validate-pabl "$pabl_local" --expected-device "$TARGET_SPEC" --expected-sha256 "$active_sha")"
        [ "$(json_get "$val_json" "ok")" = "true" ] || die "固件校验失败: $(json_get "$val_json" "error")"
        ok "PABL-FB 固件三重校验通过！"
    fi

    if [ -n "$fb_pabl" ]; then
        ok "检测到设备已处于 PABL-FB Fastboot 模式！"
        echo "  [1] 无损更新前段 PABL-FB 固件（保留尾随内核）"
        echo "  [2] 刷入尾随内核 kernel_boot 并设置默认启动 Android"
        echo "  [3] 将默认启动系统设为 Android"
        echo "  [4] 一键还原原厂（撤回伪回锁）"
        local ch
        read -r -p "请选择操作: " ch
        case "$ch" in
            1) fb_run "$CONN_SERIAL" flash pabl_fb "$pabl_local" && ok "更新成功！" ;;
            2)
                local kp
                read -r -p "请拖入本机原厂 boot.img 路径: " kp
                kp="${kp%\"}"; kp="${kp#\"}"; kp="${kp%\'}"; kp="${kp#\'}"
                [ -f "$kp" ] || die "文件不存在: $kp"
                fb_run "$CONN_SERIAL" flash kernel_boot "$kp"
                fb_run "$CONN_SERIAL" oem set-primary-boot android
                ok "尾随内核刷入成功且已设默认启动 Android！"
                ;;
            3) fb_run "$CONN_SERIAL" oem set-primary-boot android && ok "设置成功！" ;;
            4) run_restore_stock ;;
            *) warn "已取消。" ;;
        esac
        return 0
    fi

    fb_unl="$(to_lower "$(fb_getvar "$CONN_SERIAL" unlocked)")"
    if [ "$fb_unl" = "no" ]; then
        die "设备处于原厂 Fastboot 且未解锁 BL，无法直接刷写未签名固件！"
    fi

    echo ""
    info "检测到设备处于【原厂已解锁 Fastboot 模式】（活动槽位: _$fb_slot）"
    echo "  [1] 推荐：先用 fastboot boot 内存无损试启动 PABL-FB（不改写闪存，最安全）"
    echo "  [2] 正式 Fastboot 刷入（需提供本机当前版本的原厂 gpt_main4.bin 与 boot.img）"
    echo "  [3] 一键还原原厂"
    local ch
    read -r -p "请选择操作 [推荐 1]: " ch
    if [ "$ch" = "3" ]; then
        run_restore_stock
        return 0
    fi
    if [ -z "$ch" ] || [ "$ch" = "1" ]; then
        info "正在内存无损引导 PABL-FB..."
        fb_run "$CONN_SERIAL" boot "$pabl_local"
        ok "已发送内存引导指令！"
        return 0
    fi

    local gpt_in boot_in
    read -r -p "请拖入本机原厂 gpt_main4.bin 路径: " gpt_in
    gpt_in="${gpt_in%\"}"; gpt_in="${gpt_in#\"}"; gpt_in="${gpt_in%\'}"; gpt_in="${gpt_in#\'}"
    [ -f "$gpt_in" ] || die "未找到: $gpt_in"
    read -r -p "请拖入本机原厂 boot.img 路径: " boot_in
    boot_in="${boot_in%\"}"; boot_in="${boot_in#\"}"; boot_in="${boot_in%\'}"; boot_in="${boot_in#\'}"
    [ -f "$boot_in" ] || die "未找到: $boot_in"

    local short_dev outdir gpt_staged part_bak
    short_dev="${TARGET_SPEC##*/}"
    outdir="$BACKUPS_ROOT/fastboot_${short_dev}_${CONN_SERIAL}_$(date '+%Y%m%d_%H%M%S')"
    gpt_staged="$outdir/gpt_staged"
    part_bak="$outdir/partitions_live"
    mkdir -p "$gpt_staged" "$part_bak"
    CURRENT_BACKUP_DIR="$outdir"
    LOG_FILE="$outdir/run.log"
    cp "$boot_in" "$part_bak/boot_${fb_slot}.img"

    local pjson
    pjson="$(python3 "$CORE_PY" patch-fastboot-gpt --main "$gpt_in" --out-dir "$gpt_staged" --mode noavb-rename --expect-slot "$fb_slot")"
    [ "$(json_get "$pjson" "ok")" = "true" ] || die "$(json_get "$pjson" "error")"
    local fb_both fb_stock
    fb_both="$(json_get "$pjson" "fastboot_both_target_path")"
    fb_stock="$(json_get "$pjson" "fastboot_both_stock_path")"

    python3 -c '
import json, sys, datetime
obj = {"created_at": datetime.datetime.now().isoformat(), "device_spec": sys.argv[1], "device_name": sys.argv[2], "serial": sys.argv[3], "active_slot": sys.argv[4], "source": "fastboot_mode"}
open(sys.argv[5], "w", encoding="utf-8").write(json.dumps(obj, indent=2, ensure_ascii=False) + "\n")
' "$TARGET_SPEC" "$TARGET_DISPLAY" "$CONN_SERIAL" "$fb_slot" "$outdir/backup_manifest.json"
    write_rescue_guide "$outdir" "$fb_slot" "$TARGET_DISPLAY"

    ok "已生成 45056B 零空洞双端表（含完整 A/B 启动属性）: $fb_both"

    write_flash_state "$outdir" "in_progress" "$CONN_SERIAL" "$TARGET_SPEC" "$fb_slot" "fastboot"
    DEVICE_MODIFIED=1
    info "1/4 刷入 PABL-FB 到 boot_${fb_slot}..."
    if ! fb_run "$CONN_SERIAL" flash "boot_${fb_slot}" "$pabl_local"; then
        warn "刷入 boot_${fb_slot} 失败，正在尝试自动修复原厂分区表与 boot..."
        try_auto_repair_via_fastboot "$outdir" "$CONN_SERIAL" "$fb_slot" 10 0 || true
        die "刷入 boot_${fb_slot} 失败！"
    fi
    info "2/4 刷入零空洞更名 GPT4 到 partition:4..."
    if ! fb_run "$CONN_SERIAL" flash partition:4 "$fb_both"; then
        warn "刷入 partition:4 失败，正在尝试自动修复原厂分区表与 boot..."
        try_auto_repair_via_fastboot "$outdir" "$CONN_SERIAL" "$fb_slot" 10 0 || true
        die "刷入 partition:4 失败！"
    fi
    info "3/4 激活槽位 _${fb_slot} (fastboot set_active ${fb_slot})..."
    fb_run "$CONN_SERIAL" set_active "$fb_slot" >/dev/null 2>&1 || true
    info "4/4 重启进入 PABL-FB..."
    if ! fb_run "$CONN_SERIAL" reboot; then
        warn "Fastboot 重启指令失败，正在尝试自动修复原厂分区表与 boot..."
        try_auto_repair_via_fastboot "$outdir" "$CONN_SERIAL" "$fb_slot" 10 0 || true
        die "Fastboot 重启失败！"
    fi

    ok "请观察手机屏幕：等待 10 秒并同意 PABL-FB 非商业条款进入主界面后再按回车！"
    warn "（如果手机仍重启回原厂 Fastboot，直接按回车，脚本会自动检测并提供重试/一键还原原厂！）"
    while true; do
        read -r -p "手机已进入 PABL-FB 主界面后按回车继续..." _
        local chk_pabl
        chk_pabl="$(fb_getvar "$CONN_SERIAL" pabl-fb-device)"
        if [ -n "$chk_pabl" ]; then
            ok "已确认设备成功进入 PABL-FB Fastboot 模式！(pabl-fb-device=$chk_pabl)"
            break
        fi
        err "检测到当前连接的仍是【原厂 Fastboot】，尚未进入 PABL-FB！（已拦截误刷 kernel_boot）"
        warn "常见原因：1) 尚未进入 PABL-FB 或未同意 10 秒条款；2) 当前系统版本 ABL/XBL 较新不支持 NO_AVB 启动（建议换用 2026年2月前原厂包或 K90 Ultra 3.0.302.0 的 ABL/XBL）。"
        echo "  [1] 重新检测"
        echo "  [2] 再执行一次 fastboot set_active ${fb_slot} + reboot"
        echo "  [3] 立即一键无损还原原厂（刷回原厂 partition:4 + 原厂 boot_${fb_slot} 正常开机）"
        echo "  [0] 退出"
        local fp
        read -r -p "请选择 [1/2/3/0]: " fp
        if [ "$fp" = "1" ]; then
            continue
        elif [ "$fp" = "2" ]; then
            fb_run "$CONN_SERIAL" set_active "$fb_slot" >/dev/null 2>&1 || true
            fb_run "$CONN_SERIAL" reboot
            continue
        elif [ "$fp" = "3" ]; then
            [ -n "$fb_stock" ] && [ -f "$fb_stock" ] || die "缺少原厂恢复表，请参考 $outdir/失败救援指南.txt"
            fb_run "$CONN_SERIAL" flash partition:4 "$fb_stock" || die "刷回原厂 partition:4 失败！"
            fb_run "$CONN_SERIAL" set_active "$fb_slot" >/dev/null 2>&1 || true
            fb_run "$CONN_SERIAL" flash "boot_${fb_slot}" "$boot_in" || die "刷回原厂 boot_${fb_slot} 失败！"
            fb_run "$CONN_SERIAL" reboot
            DEVICE_MODIFIED=0
            write_flash_state "$outdir" "rolled_back" "$CONN_SERIAL" "$TARGET_SPEC" "$fb_slot" "fastboot"
            ok "已无损还原原厂并重启！"
            return 0
        else
            die "设备尚未进入 PABL-FB，已安全中止（原厂恢复文件位于 $outdir）。"
        fi
    done

    fb_run "$CONN_SERIAL" flash kernel_boot "$boot_in"
    fb_run "$CONN_SERIAL" oem set-primary-boot android
    write_flash_state "$outdir" "completed" "$CONN_SERIAL" "$TARGET_SPEC" "$fb_slot" "fastboot"
    ok "尾随内核刷入完成且已设默认启动 Android！"
}

# ==============================================================================
# 8. 一键无损还原原厂（严格顺序：先原厂 GPT4，后原厂 boot）
# ==============================================================================
run_restore_stock() {
    echo ""
    printf "${C_YELLOW}==================== 【一键无损还原原厂 / 撤回伪回锁】 ====================${C_RESET}\n"
    printf "${C_CYAN}安全铁律：严格按『先恢复原厂 LUN4 GPT (vbmeta_a)，再恢复原厂 boot』顺序执行！${C_RESET}\n"

    local dirs=()
    local d
    for d in "$BACKUPS_ROOT"/*; do
        [ -d "$d" ] && [ -f "$d/backup_manifest.json" ] && dirs+=("$d")
    done

    local chosen=""
    if [ "${#dirs[@]}" -gt 0 ]; then
        local i=1
        for d in "${dirs[@]}"; do
            echo "  [$i] $(basename "$d")"
            i=$((i + 1))
        done
        echo "  [M] 手动拖入备份目录路径"
        local sel
        read -r -p "请选择备份序号: " sel
        if [ "$(to_upper "$sel")" = "M" ]; then
            read -r -p "请拖入备份目录路径: " chosen
        elif [ "$sel" -ge 1 ] 2>/dev/null && [ "$sel" -le "${#dirs[@]}" ] 2>/dev/null; then
            chosen="${dirs[$((sel - 1))]}"
        fi
    else
        read -r -p "未自动找到备份目录，请拖入原厂备份目录路径: " chosen
    fi
    chosen="${chosen%\"}"; chosen="${chosen#\"}"; chosen="${chosen%\'}"; chosen="${chosen#\'}"
    [ -d "$chosen" ] && [ -f "$chosen/backup_manifest.json" ] || die "无效的备份目录。"

    local bm_json slot slot_up dev_name
    bm_json="$(cat "$chosen/backup_manifest.json")"
    slot="$(json_get "$bm_json" "active_slot")"
    slot_up="$(to_upper "$slot")"
    dev_name="$(json_get "$bm_json" "device_name")"

    local stock_boot="$chosen/partitions_live/boot_${slot}.img"
    local stock_fb_both="$chosen/gpt_staged/Stock_GPT_both4_${slot_up}.bin"
    [ -f "$stock_boot" ] || die "备份目录缺少原厂 boot_${slot}.img！"

    warn "即将还原设备 $dev_name (槽位 _$slot) 到备份时的原厂状态！"
    local ok_in
    read -r -p "确认还原请输入 YES: " ok_in
    [ "$ok_in" = "YES" ] || { warn "已取消还原。"; return 0; }

    if [ "$CONN_MODE" = "adb" ]; then
        detect_adb_root
        discover_lun4_disk
        local boot_info boot_blk
        boot_info="$(resolve_part_block "boot_${slot}")"
        [ -n "$boot_info" ] || die "无法定位 boot_${slot}"
        boot_blk="${boot_info%%|*}"

        local tmp_r="$chosen/restore_check_tmp"
        extract_live_gpt "$tmp_r"
        local rjson
        rjson="$(python3 "$CORE_PY" process-live-gpt --main "$tmp_r/gpt_main4.bin" --backup "$tmp_r/gpt_backup4.bin" --out-dir "$tmp_r" --mode restore)"
        [ "$(json_get "$rjson" "ok")" = "true" ] || die "$(json_get "$rjson" "error")"

        DEVICE_MODIFIED=1
        if [ "$(json_get "$rjson" "changed")" = "true" ]; then
            info "1/2 恢复原厂 LUN4 GPT（备表 -> 主表）..."
            write_block_verified "$(json_get "$rjson" "backup_target_path")" "$LUN4_DISK" "$LUN4_SS" "$(json_get "$rjson" "backup_part_entry_lba")" "$(json_get "$rjson" "backup_target_sha256")" || die "恢复备 GPT 失败！"
            write_block_verified "$(json_get "$rjson" "primary_target_path")" "$LUN4_DISK" "$LUN4_SS" 0 "$(json_get "$rjson" "primary_target_sha256")" || die "恢复主 GPT 失败！"
            ok "原厂 LUN4 GPT 已恢复并通过校验！"
        else
            info "1/2 当前 LUN4 GPT 已是原厂布局，跳过。"
        fi

        info "2/2 恢复原厂 boot_${slot}.img..."
        local bsha
        bsha="$(python3 "$CORE_PY" sha256 "$stock_boot")"
        write_block_verified "$stock_boot" "$boot_blk" 4096 0 "$bsha" || die "恢复原厂 boot_${slot} 失败！"
        ok "原厂 boot_${slot} 已恢复并校验通过！重启即可回到纯原厂引导。"
    else
        [ -f "$stock_fb_both" ] || die "缺少 Fastboot 原厂双端表: $stock_fb_both"
        local is_pabl
        is_pabl="$(fb_getvar "$CONN_SERIAL" pabl-fb-device)"
        DEVICE_MODIFIED=1
        info "1/2 先刷回原厂 LUN4 GPT (partition:4)..."
        fb_run "$CONN_SERIAL" flash partition:4 "$stock_fb_both" || die "刷回 partition:4 失败！"
        local bt="boot_${slot}"
        [ -n "$is_pabl" ] && bt="raw_boot_${slot}"
        info "2/2 再刷回原厂 $bt..."
        fb_run "$CONN_SERIAL" flash "$bt" "$stock_boot" || die "刷回 $bt 失败！"
        ok "原厂分区表与原厂 boot 已全部刷回！可执行 fastboot reboot 重启。"
    fi
}

# ==============================================================================
# 9. 可选辅助：安全刷入兼容 NO_AVB 的 ABL / XBL
# ==============================================================================
run_flash_abl_xbl() {
    [ "$CONN_MODE" = "adb" ] || die "刷入 ABL/XBL 请在开机 Root (ADB) 模式下执行。"
    detect_adb_root
    discover_lun4_disk
    local bak_dir="$BACKUPS_ROOT/abl_xbl_bak_${CONN_SERIAL}_$(date '+%Y%m%d_%H%M%S')"
    mkdir -p "$bak_dir"
    extract_live_gpt "$bak_dir"
    local gjson slot
    gjson="$(python3 "$CORE_PY" process-live-gpt --main "$bak_dir/gpt_main4.bin" --backup "$bak_dir/gpt_backup4.bin" --out-dir "$bak_dir/tmp" --mode noavb-rename)"
    slot="$(json_get "$gjson" "active_slot")"
    [ "$slot" = "a" ] || [ "$slot" = "b" ] || die "无法确定当前活动槽位。"

    local abl_p xbl_p
    read -r -p "请拖入兼容的 abl.elf/abl.img（留空跳过）: " abl_p
    read -r -p "请拖入兼容的 xbl.elf/xbl_s.melf（留空跳过）: " xbl_p
    abl_p="${abl_p%\"}"; abl_p="${abl_p#\"}"; abl_p="${abl_p%\'}"; abl_p="${abl_p#\'}"
    xbl_p="${xbl_p%\"}"; xbl_p="${xbl_p#\"}"; xbl_p="${xbl_p%\'}"; xbl_p="${xbl_p#\'}"

    local pair role fpath
    for pair in "abl|$abl_p" "xbl|$xbl_p"; do
        role="${pair%%|*}"
        fpath="${pair#*|}"
        [ -z "$fpath" ] && continue
        [ -f "$fpath" ] || die "文件不存在: $fpath"
        python3 -c 'import sys; d=open(sys.argv[1],"rb").read(4); assert d==b"\x7fELF"' "$fpath" 2>/dev/null || die "$fpath 缺少 ELF 魔数，拒绝刷入！"
        local pi blk sz
        pi="$(resolve_part_block "${role}_${slot}")"
        [ -n "$pi" ] || die "无法定位分区 ${role}_${slot}"
        blk="${pi%%|*}"; sz="${pi##*|}"
        local flen
        flen="$(python3 -c 'import os,sys; print(os.path.getsize(sys.argv[1]))' "$fpath")"
        [ "$flen" -le "$sz" ] || die "镜像大小 ($flen) 超过分区容量 ($sz)！"
        backup_full_partition "${role}_${slot}" "$blk" "$sz" "$bak_dir" || die "备份 ${role}_${slot} 失败！"
        ok "已备份原厂 ${role}_${slot}"
        local fsha
        fsha="$(python3 "$CORE_PY" sha256 "$fpath")"
        DEVICE_MODIFIED=1
        write_block_verified "$fpath" "$blk" 4096 0 "$fsha" || die "刷入 ${role}_${slot} 失败！"
        ok "${role}_${slot} 刷入并回读校验 100% 通过！"
    done
}

wait_for_fastboot_device() {
    local pref="${1:-}"
    local timeout_sec="${2:-90}"
    info "正在等待设备进入 Fastboot 模式（超时 ${timeout_sec} 秒）..."
    sleep 2
    local elapsed=0
    while [ "$elapsed" -lt "$timeout_sec" ]; do
        local fb_out fb_online=() line ser
        fb_out="$("$FASTBOOT_BIN" devices 2>/dev/null | tr -d '\r' || true)"
        while IFS= read -r line; do
            [ -z "$line" ] && continue
            ser="$(printf '%s' "$line" | awk '{print $1}')"
            [ -n "$ser" ] && fb_online+=("$ser")
        done <<EOF
$fb_out
EOF
        if [ "${#fb_online[@]}" -gt 0 ]; then
            if [ -n "$pref" ]; then
                for ser in "${fb_online[@]}"; do
                    if [ "$ser" = "$pref" ]; then
                        WAIT_FB_SERIAL="$pref"
                        ok "已检测到 Fastboot 设备: $WAIT_FB_SERIAL"
                        return 0
                    fi
                done
            fi
            if [ "${#fb_online[@]}" -eq 1 ]; then
                WAIT_FB_SERIAL="${fb_online[0]}"
                ok "已检测到 Fastboot 设备: $WAIT_FB_SERIAL"
                return 0
            fi
            if [ -n "$OPT_SERIAL" ]; then
                for ser in "${fb_online[@]}"; do
                    if [ "$ser" = "$OPT_SERIAL" ]; then
                        WAIT_FB_SERIAL="$OPT_SERIAL"
                        ok "已检测到 Fastboot 设备: $WAIT_FB_SERIAL"
                        return 0
                    fi
                done
            fi
        fi
        sleep 2
        elapsed=$((elapsed + 2))
    done
    die "等待设备进入 Fastboot 模式超时（${timeout_sec} 秒）。请确认数据线连接稳定或手动进入 Fastboot 后重试。"
}

wait_for_adb_device() {
    local pref="${1:-}"
    local timeout_sec="${2:-180}"
    info "正在等待设备重启回到系统并重新连接 ADB（超时 ${timeout_sec} 秒，如弹出 USB 调试授权请在手机点击允许）..."
    sleep 5
    local elapsed=0
    WAIT_ADB_SERIAL=""
    while [ "$elapsed" -lt "$timeout_sec" ]; do
        local adb_out adb_online=() line ser st
        adb_out="$("$ADB_BIN" devices 2>/dev/null | tail -n +2 | tr -d '\r' || true)"
        while IFS= read -r line; do
            [ -z "$line" ] && continue
            ser="$(printf '%s' "$line" | awk '{print $1}')"
            st="$(printf '%s' "$line" | awk '{print $2}')"
            [ "$st" = "device" ] && adb_online+=("$ser")
        done <<EOF
$adb_out
EOF
        if [ "${#adb_online[@]}" -gt 0 ]; then
            if [ -n "$pref" ]; then
                for ser in "${adb_online[@]}"; do
                    if [ "$ser" = "$pref" ]; then
                        WAIT_ADB_SERIAL="$pref"
                        break
                    fi
                done
            fi
            if [ -z "$WAIT_ADB_SERIAL" ] && [ "${#adb_online[@]}" -eq 1 ]; then
                WAIT_ADB_SERIAL="${adb_online[0]}"
            elif [ -z "$WAIT_ADB_SERIAL" ] && [ -n "$OPT_SERIAL" ]; then
                for ser in "${adb_online[@]}"; do
                    if [ "$ser" = "$OPT_SERIAL" ]; then
                        WAIT_ADB_SERIAL="$OPT_SERIAL"
                        break
                    fi
                done
            fi
            [ -n "$WAIT_ADB_SERIAL" ] && break
        fi
        sleep 2
        elapsed=$((elapsed + 2))
    done
    [ -n "$WAIT_ADB_SERIAL" ] || die "等待设备重启并恢复 ADB 连接超时（${timeout_sec} 秒）。若手机已开机，请检查 USB 调试后重跑本脚本。"
    ok "设备已重新连接 ADB: $WAIT_ADB_SERIAL，正在等待系统启动完成..."
    local boot_wait=0 bc=""
    while [ "$boot_wait" -lt 60 ]; do
        bc="$(adb_sh "$WAIT_ADB_SERIAL" 0 "getprop sys.boot_completed" || true)"
        if [ "$bc" = "1" ]; then
            ok "系统已就绪，继续下一步操作！"
            return 0
        fi
        sleep 2
        boot_wait=$((boot_wait + 2))
    done
    warn "sys.boot_completed 等待超时，将继续尝试下一步操作。"
}

extract_xiaomi_old_abl_xbl_part() {
    local codename="$1"
    local part="$2"
    local spec_json="$3"
    local outfile="$4"

    local ver rel_path off len exp_sz exp_sha
    ver="$(json_get "$spec_json" "version")"
    rel_path="$(json_get "$spec_json" "relPath")"
    off="$(json_get "$spec_json" "${part}.offset")"
    len="$(json_get "$spec_json" "${part}.length")"
    exp_sz="$(json_get "$spec_json" "${part}.size")"
    exp_sha="$(json_get "$spec_json" "${part}.sha256")"

    mkdir -p "$(dirname "$outfile")"
    if [ -f "$outfile" ]; then
        local cur_sha
        cur_sha="$(python3 "$CORE_PY" sha256 "$outfile" 2>/dev/null || true)"
        if [ "$(to_lower "$cur_sha")" = "$(to_lower "$exp_sha")" ]; then
            if python3 -c 'import sys; assert open(sys.argv[1],"rb").read(4)==b"\x7fELF"' "$outfile" 2>/dev/null; then
                ok "本地缓存 $(basename "$outfile") SHA-256 校验通过，直接复用。"
                return 0
            fi
        fi
        rm -f "$outfile"
    fi

    local range_end
    range_end="$(python3 -c 'import sys; print(int(sys.argv[1]) + int(sys.argv[2]) - 1)' "$off" "$len")"
    local xztmp="${outfile}.range.xz"
    local dectmp="${outfile}.decoding"
    local ki=$((len / 1024))
    info "正在从小米官方 CDN 流式提取 $(basename "$outfile") ($ver，仅拉取约 ${ki} KiB)..."

    local host url xz_json got_sz
    for host in "https://cdnorg.d.miui.com" "https://bkt-sgp-miui-ota-update-alisgp.oss-ap-southeast-1.aliyuncs.com" "https://bn.d.miui.com"; do
        url="$host/$rel_path"
        rm -f "$xztmp" "$dectmp"
        info "尝试小米官方节点: $host ($part)"
        if http_download "$url" "$xztmp" 60 "${off}-${range_end}"; then
            got_sz="$(python3 -c 'import os,sys; print(os.path.getsize(sys.argv[1]))' "$xztmp" 2>/dev/null || echo 0)"
            if [ "$got_sz" = "$len" ]; then
                xz_json="$(python3 "$CORE_PY" xz-decompress --input "$xztmp" --out "$dectmp" --expected-sha256 "$exp_sha" --expected-size "$exp_sz" --require-elf)"
                rm -f "$xztmp"
                if [ "$(json_get "$xz_json" "ok")" = "true" ]; then
                    mv "$dectmp" "$outfile"
                    ok "流式提取并校验通过: $(basename "$outfile") ($exp_sz B, SHA-256=${exp_sha:0:16}...)"
                    return 0
                fi
                warn "XZ 解压或校验失败: $(json_get "$xz_json" "error")，切换下一节点..."
                rm -f "$dectmp"
                continue
            fi
        fi
        warn "小米 CDN 节点失败，切换下一节点..."
        rm -f "$xztmp" "$dectmp"
    done
    return 1
}

prompt_and_flash_old_abl_xbl_fastboot() {
    local codename dev_dir abl_path="" xbl_path="" spec_json="" has_catalog="false"
    codename="$(to_lower "${TARGET_SPEC##*-}")"
    dev_dir="$OLD_ABL_XBL_DIR/$codename"

    if [ -d "$dev_dir" ]; then
        if [ -f "$dev_dir/abl_old_${codename}.img" ]; then
            abl_path="$dev_dir/abl_old_${codename}.img"
        else
            abl_path="$(find "$dev_dir" -maxdepth 1 -type f \( -iname 'abl*.img' -o -iname 'abl*.elf' \) 2>/dev/null | sort | head -n 1 || true)"
        fi
        if [ -f "$dev_dir/xbl_old_${codename}.img" ]; then
            xbl_path="$dev_dir/xbl_old_${codename}.img"
        else
            xbl_path="$(find "$dev_dir" -maxdepth 1 -type f \( -iname 'xbl*.img' -o -iname 'xbl*.elf' -o -iname 'xbl*.melf' \) 2>/dev/null | sort | head -n 1 || true)"
        fi
    fi

    spec_json="$(python3 "$CORE_PY" old-abl-xbl-spec "$codename")"
    has_catalog="$(json_get "$spec_json" "found")"

    if [ -z "$abl_path" ] && [ -z "$xbl_path" ] && [ "$has_catalog" != "true" ]; then
        info "未检测到该机型 ($codename) 对应的旧 abl/xbl 来源，已跳过此步骤。"
        return 0
    fi

    echo ""
    printf "${C_CYAN}----------------------- 【旧版 ABL / XBL 准备与检测】 -----------------------${C_RESET}\n"
    echo "  机型代号 : $codename ($TARGET_SPEC)"
    local cat_ver="" abl_len="" xbl_len="" abl_sha="" xbl_sha=""
    if [ "$has_catalog" = "true" ]; then
        cat_ver="$(json_get "$spec_json" "version")"
        abl_len="$(json_get "$spec_json" "abl.length")"
        xbl_len="$(json_get "$spec_json" "xbl.length")"
        abl_sha="$(json_get "$spec_json" "abl.sha256")"
        xbl_sha="$(json_get "$spec_json" "xbl.sha256")"
    fi
    if [ -n "$abl_path" ]; then
        local abl_sz
        abl_sz="$(python3 -c 'import os,sys; print(os.path.getsize(sys.argv[1]))' "$abl_path")"
        printf "${C_GRAY}  旧 abl   : 本地覆盖 %s (%s B)${C_RESET}\n" "$(basename "$abl_path")" "$abl_sz"
    elif [ "$has_catalog" = "true" ]; then
        printf "${C_GRAY}  旧 abl   : 小米官方 CDN 流式提取 (%s，仅拉取约 %d KiB，SHA-256=%s...)${C_RESET}\n" "$cat_ver" "$((abl_len / 1024))" "${abl_sha:0:12}"
    fi
    if [ -n "$xbl_path" ]; then
        local xbl_sz
        xbl_sz="$(python3 -c 'import os,sys; print(os.path.getsize(sys.argv[1]))' "$xbl_path")"
        printf "${C_GRAY}  旧 xbl   : 本地覆盖 %s (%s B)${C_RESET}\n" "$(basename "$xbl_path")" "$xbl_sz"
    elif [ "$has_catalog" = "true" ]; then
        printf "${C_GRAY}  旧 xbl   : 小米官方 CDN 流式提取 (%s，仅拉取约 %d KiB，SHA-256=%s...)${C_RESET}\n" "$cat_ver" "$((xbl_len / 1024))" "${xbl_sha:0:12}"
    fi
    printf "${C_CYAN}--------------------------------------------------------------------------${C_RESET}\n"

    local do_flash=0 ans ans_low
    while true; do
        read -r -p "是否通过Fastboot刷入对应设备的旧abl和旧xbl(2026年2月补丁后必须刷入)(Y/N): " ans
        ans="$(printf '%s' "$ans" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
        ans_low="$(to_lower "$ans")"
        if [ "$ans_low" = "y" ]; then
            do_flash=1
            break
        elif [ "$ans_low" = "n" ]; then
            do_flash=0
            break
        else
            warn "输入无效，请重新输入（请输入 Y 或 N）！"
        fi
    done

    if [ "$do_flash" -eq 0 ]; then
        info "已选择跳过刷入旧 abl 和旧 xbl，继续下一步。"
        return 0
    fi

    local cache_dir="$DOWNLOAD_DIR/old_abl_xbl/$codename"
    if [ -z "$abl_path" ] && [ "$has_catalog" = "true" ]; then
        abl_path="$cache_dir/abl_old_${codename}.img"
        extract_xiaomi_old_abl_xbl_part "$codename" "abl" "$spec_json" "$abl_path" || die "从小米官方 CDN 流式提取 $codename 旧版 abl ($cat_ver) 失败！请检查网络，或手动放入 old_abl_xbl/$codename/ 后重试（尚未重启或修改手机）。"
    fi
    if [ -z "$xbl_path" ] && [ "$has_catalog" = "true" ]; then
        xbl_path="$cache_dir/xbl_old_${codename}.img"
        extract_xiaomi_old_abl_xbl_part "$codename" "xbl" "$spec_json" "$xbl_path" || die "从小米官方 CDN 流式提取 $codename 旧版 xbl ($cat_ver) 失败！请检查网络，或手动放入 old_abl_xbl/$codename/ 后重试（尚未重启或修改手机）。"
    fi

    if [ -n "$abl_path" ]; then
        python3 -c 'import sys; d=open(sys.argv[1],"rb").read(4); assert d==b"\x7fELF"' "$abl_path" 2>/dev/null || die "$abl_path 缺少 ELF 魔数，拒绝刷入以防变砖！"
    fi
    if [ -n "$xbl_path" ]; then
        python3 -c 'import sys; d=open(sys.argv[1],"rb").read(4); assert d==b"\x7fELF"' "$xbl_path" 2>/dev/null || die "$xbl_path 缺少 ELF 魔数，拒绝刷入以防变砖！"
    fi
    ok "对应设备的旧 abl 与旧 xbl 均已就绪并通过 SHA-256 与 ELF 魔数校验！"

    if [ "$OPT_DRY_RUN" -eq 1 ]; then
        ok "[DryRun 模拟演练模式] 已完成旧 abl/xbl 提取与校验；演练模式不实际重启或执行 fastboot flash，继续下一步。"
        return 0
    fi

    local started_in_adb=0 fb_ser="$CONN_SERIAL"
    if [ "$CONN_MODE" = "adb" ]; then
        started_in_adb=1
        info "设备当前处于系统界面 (ADB 模式)，正在自动重启至 Fastboot 模式..."
        adb_run "$CONN_SERIAL" reboot bootloader || true
        WAIT_FB_SERIAL=""
        wait_for_fastboot_device "$CONN_SERIAL" 90
        fb_ser="$WAIT_FB_SERIAL"
    else
        info "设备当前已处于 Fastboot 模式，直接开始刷入对应设备的旧 abl 和旧 xbl..."
    fi

    local fb_usr fb_unl fb_pabl fb_slot other_slot
    fb_usr="$(to_lower "$(fb_getvar "$fb_ser" is-userspace)")"
    if [ "$fb_usr" = "yes" ]; then
        warn "检测到当前处于 fastbootd，正在自动重启至底层 Bootloader Fastboot..."
        fb_run "$fb_ser" reboot bootloader || die "重启至底层 Bootloader 失败。"
        WAIT_FB_SERIAL=""
        wait_for_fastboot_device "$fb_ser" 60
        fb_ser="$WAIT_FB_SERIAL"
    fi

    fb_unl="$(to_lower "$(fb_getvar "$fb_ser" unlocked)")"
    if [ "$fb_unl" = "no" ]; then
        die "当前设备 Bootloader 未解锁 (unlocked=no)，无法通过 Fastboot 刷入旧 abl/xbl！未写入任何分区。"
    fi

    fb_pabl="$(fb_getvar "$fb_ser" pabl-fb-device)"
    if [ -n "$fb_pabl" ]; then
        warn "检测到设备正处于 PABL-FB Fastboot（默认锁定关键分区 abl/xbl），将尝试刷入；若报错被拒请先授权 unlock_critical 或切回原厂 Fastboot。"
    fi

    fb_slot="$(to_lower "$(fb_getvar "$fb_ser" current-slot)")"
    fb_slot="${fb_slot#_}"
    [ "$fb_slot" = "a" ] || [ "$fb_slot" = "b" ] || fb_slot="a"
    if [ "$fb_slot" = "a" ]; then other_slot="b"; else other_slot="a"; fi
    info "当前 Fastboot 活动槽位: _$fb_slot（将优先刷入活动槽位 _$fb_slot，并同步刷入备用槽位 _$other_slot）"

    DEVICE_MODIFIED=1
    if [ -n "$abl_path" ]; then
        info "正在通过 Fastboot 刷入 abl_${fb_slot} <- $(basename "$abl_path") ..."
        fb_run "$fb_ser" flash "abl_${fb_slot}" "$abl_path" || die "Fastboot 刷入 abl_${fb_slot} 失败！"
        ok "abl_${fb_slot} 刷入成功！"
        if fb_run "$fb_ser" flash "abl_${other_slot}" "$abl_path"; then
            ok "abl_${other_slot} 同步刷入成功！"
        else
            warn "备用槽位 abl_${other_slot} 刷入跳过/警告（活动槽位已成功）。"
        fi
    fi

    if [ -n "$xbl_path" ]; then
        info "正在通过 Fastboot 刷入 xbl_${fb_slot} <- $(basename "$xbl_path") ..."
        fb_run "$fb_ser" flash "xbl_${fb_slot}" "$xbl_path" || die "Fastboot 刷入 xbl_${fb_slot} 失败！"
        ok "xbl_${fb_slot} 刷入成功！"
        if fb_run "$fb_ser" flash "xbl_${other_slot}" "$xbl_path"; then
            ok "xbl_${other_slot} 同步刷入成功！"
        else
            warn "备用槽位 xbl_${other_slot} 刷入跳过/警告（活动槽位已成功）。"
        fi
    fi

    ok "对应设备的旧 abl 和旧 xbl 通过 Fastboot 刷入完成！"

    if [ "$started_in_adb" -eq 1 ]; then
        info "正在重启设备回到系统以继续后续 ADB 自动化伪回锁流程..."
        fb_run "$fb_ser" reboot || die "Fastboot 重启回系统失败。"
        wait_for_adb_device "$CONN_SERIAL" 180
        CONN_MODE="adb"
        CONN_SERIAL="$WAIT_ADB_SERIAL"
        ANDROID_SLOT_PROP="$(adb_sh "$CONN_SERIAL" 0 "getprop ro.boot.slot_suffix" || true)"
    else
        info "正在重启至 Fastboot 以加载刚刷入的旧 abl/xbl，随后继续下一步..."
        fb_run "$fb_ser" reboot bootloader || die "Fastboot 重载 Bootloader 失败。"
        WAIT_FB_SERIAL=""
        wait_for_fastboot_device "$fb_ser" 60
        CONN_MODE="fastboot"
        CONN_SERIAL="$WAIT_FB_SERIAL"
    fi
}

# ==============================================================================
# 10. 主流程入口
# ==============================================================================
main() {
    set_window_title
    if [ -n "$OPT_LOCAL_IMG" ]; then
        OPT_LOCAL_IMG="${OPT_LOCAL_IMG%\"}"; OPT_LOCAL_IMG="${OPT_LOCAL_IMG#\"}"
        OPT_LOCAL_IMG="${OPT_LOCAL_IMG%\'}"; OPT_LOCAL_IMG="${OPT_LOCAL_IMG#\'}"
        [ -f "$OPT_LOCAL_IMG" ] || die "参数 --local-img 指定的本地镜像不存在: $OPT_LOCAL_IMG"
    fi
    check_base_deps
    fetch_manifests_parallel
    show_banner_and_devices
    ensure_platform_tools
    wait_for_device

    if [ "$OPT_RESTORE" -eq 1 ]; then
        run_restore_stock
        read -r -p "按回车键退出..." _ || true
        exit 0
    fi
    if [ "$OPT_FLASH_ABL" -eq 1 ]; then
        run_flash_abl_xbl
        read -r -p "按回车键退出..." _ || true
        exit 0
    fi
    if [ "$OPT_MENU" -eq 1 ]; then
        echo "【功能菜单】"
        echo "  [1] 自动识别机型并一键执行伪回锁（默认推荐）"
        echo "  [2] 一键无损还原原厂（撤回伪回锁）"
        echo "  [3] 单独刷入兼容 NO_AVB 的 ABL / XBL（如 K90 Ultra 3.0.302.0 / 澎湃 4 旧版 ABL）"
        local sel
        read -r -p "请选择 [1-3]: " sel
        if [ "$sel" = "2" ]; then run_restore_stock; read -r -p "按回车键退出..." _ || true; exit 0; fi
        if [ "$sel" = "3" ]; then run_flash_abl_xbl; read -r -p "按回车键退出..." _ || true; exit 0; fi
    fi

    if auto_recover_interrupted_flash; then
        echo ""
        read -r -p "防砖自动修复流程已结束，按回车键关闭..." _ || true
        exit 0
    fi

    detect_and_guard_device
    prompt_and_flash_old_abl_xbl_fastboot
    if [ "$CONN_MODE" = "adb" ]; then
        run_adb_auto_relock
    else
        run_fastboot_auto_relock
    fi
    echo ""
    read -r -p "操作已结束，按回车键关闭..." _ || true
}

main "$@"
