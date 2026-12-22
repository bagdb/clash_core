#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CORE_BIN="$PROJECT_DIR/clash"
SUB_FILE="$PROJECT_DIR/subscription.url"
CONFIG_FILE="$PROJECT_DIR/config.yaml"
GITHUB_API="https://api.github.com/repos/MetaCubeX/mihomo/releases/latest"
GEOIP_URL="https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geoip.metadb"
GEOSITE_URL="https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geosite.dat"
CURL_CONNECT_TIMEOUT="${CLASH_CONNECT_TIMEOUT:-15}"
CURL_MAX_TIME="${CLASH_MAX_TIME:-120}"
DEFAULT_GITHUB_MIRROR="https://gh.llkk.cc/"

usage() {
  cat <<EOF
用法:
  ./install.sh '<订阅链接>' [--no-start] [--local-core <压缩包路径>]

示例:
  ./install.sh 'https://example.com/subscription'
  ./install.sh 'https://example.com/subscription' --no-start
  ./install.sh 'https://example.com/subscription' --local-core ./mihomo-linux-amd64-v1.19.0.gz

本地安装说明:
  1. 将 mihomo-linux-<架构>*.gz 上传到本脚本所在目录，即可自动识别并解压。
  2. 若目录里有多个候选压缩包，请用 --local-core 指定其中一个。
  3. 本地模式只跳过 Mihomo 内核下载；Geo 数据及订阅仍按原流程联网获取。

所有文件都会放在:
  $PROJECT_DIR
EOF
}

need_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Missing required command: $1" >&2
    exit 1
  fi
}

curl_direct() {
  if [[ -n "${CLASH_DOWNLOAD_PROXY:-}" ]]; then
    curl --connect-timeout "$CURL_CONNECT_TIMEOUT" --max-time "$CURL_MAX_TIME" --retry 2 --retry-delay 2 --proxy "$CLASH_DOWNLOAD_PROXY" "$@"
  else
    env \
      -u http_proxy -u https_proxy -u all_proxy \
      -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY \
      curl --connect-timeout "$CURL_CONNECT_TIMEOUT" --max-time "$CURL_MAX_TIME" --retry 2 --retry-delay 2 --proxy "" --noproxy "*" "$@"
  fi
}

download_with_mirror() {
  local url="$1"
  local output="$2"
  local label="$3"
  local mirror_url

  echo "下载${label}: $url"
  if curl_direct -fL "$url" -o "$output"; then
    return 0
  fi

  mirror_url="${CLASH_GITHUB_MIRROR:-$DEFAULT_GITHUB_MIRROR}$url"
  echo "${label}官方下载失败，尝试镜像: $mirror_url" >&2
  curl_direct -fL "$mirror_url" -o "$output"
}

detect_asset_keyword() {
  local os arch
  os="$(uname -s)"
  arch="$(uname -m)"

  case "$os:$arch" in
    Linux:x86_64|Linux:amd64)
      echo "linux-amd64"
      ;;
    Linux:aarch64|Linux:arm64)
      echo "linux-arm64"
      ;;
    Linux:armv7l|Linux:armv7)
      echo "linux-armv7"
      ;;
    *)
      echo "Unsupported platform: $os $arch" >&2
      exit 1
      ;;
  esac
}

fetch_latest_asset_url() {
  local keyword="$1"
  local release_json

  if ! release_json="$(curl_direct -fsSL "$GITHUB_API")"; then
    echo "无法获取 Mihomo 最新版本信息。" >&2
    echo "如果服务器无法直连 GitHub，请使用:" >&2
    echo "  CLASH_DOWNLOAD_PROXY=http://代理地址:端口 ./install.sh '<订阅链接>'" >&2
    exit 1
  fi

  printf '%s\n' "$release_json" |
    awk -v keyword="$keyword" '
      /"browser_download_url":/ {
        gsub(/[",]/, "", $2)
        if (!found && $2 ~ keyword && $2 ~ /\.gz$/ && $2 !~ /compatible/) {
          print $2
          found = 1
        }
      }
    '
}

# --local-core 路径可以是绝对路径、当前工作目录下的相对路径，
# 或相对于脚本目录的路径。
resolve_local_archive() {
  local path="$1"
  if [[ -f "$path" ]]; then
    printf '%s\n' "$path"
  elif [[ -f "$PROJECT_DIR/$path" ]]; then
    printf '%s\n' "$PROJECT_DIR/$path"
  else
    echo "找不到本地 Mihomo 压缩包: $path" >&2
    return 1
  fi
}

# 未指定 --local-core 时，检查脚本目录里有无已下载好的压缩包。
find_local_archive() {
  local keyword="$1" item
  local -a candidates=()
  local -a globbed=()

  shopt -s nullglob
  globbed=("$PROJECT_DIR"/mihomo-"$keyword"*.gz)
  shopt -u nullglob

  for item in "${globbed[@]}"; do
    [[ "$item" == *compatible* ]] && continue
    candidates+=("$item")
  done
  [[ ! -f "$PROJECT_DIR/mihomo.gz" ]] || candidates+=("$PROJECT_DIR/mihomo.gz")

  if (( ${#candidates[@]} > 1 )); then
    echo "发现多个 Mihomo 压缩包，请使用 --local-core 指定文件：" >&2
    printf '  %s\n' "${candidates[@]}" >&2
    return 1
  fi
  if (( ${#candidates[@]} == 1 )); then
    printf '%s\n' "${candidates[0]}"
  fi
}

# 先在同一目录的临时文件里解压并验证，成功后再替换 clash，
# 避免损坏原来的可执行文件；手动上传的 .gz 不会被删除。
extract_and_install_core() {
  local archive="$1" new_core version_info

  if ! gzip -t -- "$archive"; then
    echo "压缩包校验失败: $archive" >&2
    return 1
  fi

  new_core="$(mktemp "$PROJECT_DIR/.clash.new.XXXXXX")"
  if ! gzip -dc -- "$archive" > "$new_core"; then
    rm -f -- "$new_core"
    echo "Mihomo 解压失败: $archive" >&2
    return 1
  fi
  chmod +x -- "$new_core"
  if ! version_info="$("$new_core" -v 2>&1)"; then
    rm -f -- "$new_core"
    echo "解压后的程序无法运行，请检查是否下载了 Linux 对应架构的 Mihomo 内核。" >&2
    return 1
  fi

  mv -f -- "$new_core" "$CORE_BIN"
  echo "Mihomo 内核已安装: $CORE_BIN"
  printf '%s\n' "${version_info%%$'\n'*}"
}

install_core() {
  local local_core_path="$1" keyword asset_url archive downloaded=0

  keyword="$(detect_asset_keyword)"
  echo "当前平台: $keyword"

  if [[ -n "$local_core_path" ]]; then
    archive="$(resolve_local_archive "$local_core_path")"
    echo "使用指定的本地 Mihomo 压缩包: $archive"
  else
    archive="$(find_local_archive "$keyword")"
    if [[ -n "$archive" ]]; then
      echo "检测到本地 Mihomo 压缩包: $archive"
    else
      if [[ -n "${CLASH_CORE_URL:-}" ]]; then
        asset_url="$CLASH_CORE_URL"
        echo "使用指定内核下载地址。"
      else
        echo "获取 Mihomo 最新版本信息..."
        asset_url="$(fetch_latest_asset_url "$keyword")"
      fi

      if [[ -z "$asset_url" ]]; then
        echo "Could not find a release asset for $keyword." >&2
        return 1
      fi

      archive="$(mktemp "$PROJECT_DIR/.mihomo.download.XXXXXX")"
      downloaded=1
      if ! download_with_mirror "$asset_url" "$archive" "Mihomo 内核"; then
        rm -f -- "$archive"
        echo "Mihomo 内核下载失败。可以上传本地 .gz 后使用 --local-core 安装。" >&2
        return 1
      fi
    fi
  fi

  if ! extract_and_install_core "$archive"; then
    if (( downloaded )); then rm -f -- "$archive"; fi
    return 1
  fi
  if (( downloaded )); then rm -f -- "$archive"; fi
}

install_geodata() {
    echo "检查 Geo 数据..."

    if [[ -s "$PROJECT_DIR/geoip.metadb" ]]; then
        echo "检测到本地 geoip.metadb，跳过下载"
    else
        download_with_mirror "$GEOIP_URL" \
            "$PROJECT_DIR/geoip.metadb" "GeoIP 数据"
    fi

    if [[ -s "$PROJECT_DIR/geosite.dat" ]]; then
        echo "检测到本地 geosite.dat，跳过下载"
    else
        download_with_mirror "$GEOSITE_URL" \
            "$PROJECT_DIR/geosite.dat" "GeoSite 数据"
    fi
}

main() {
  local subscription_url=""
  local local_core_path=""
  local no_start=0

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --help|-h)
        usage
        exit 0
        ;;
      --no-start)
        no_start=1
        shift
        ;;
      --local-core)
        if [[ $# -lt 2 || -z "$2" || "$2" == --* ]]; then
          echo "--local-core 需要一个 .gz 文件路径" >&2
          exit 1
        fi
        local_core_path="$2"
        shift 2
        ;;
      --*)
        echo "未知选项: $1" >&2
        usage
        exit 1
        ;;
      *)
        if [[ -n "$subscription_url" ]]; then
          echo "多余参数: $1" >&2
          usage
          exit 1
        fi
        subscription_url="$1"
        shift
        ;;
    esac
  done

  if [[ -z "$subscription_url" ]]; then
    echo "必须提供订阅链接。" >&2
    usage
    exit 1
  fi

  need_cmd curl
  need_cmd awk
  need_cmd gzip
  need_cmd mktemp

  printf '%s\n' "$subscription_url" > "$SUB_FILE"
  chmod 600 "$SUB_FILE"

  install_core "$local_core_path"
  install_geodata
  "$PROJECT_DIR/update-config.sh" "$subscription_url"

  if [[ "$no_start" -eq 0 ]]; then
    "$PROJECT_DIR/start.sh"
  else
    echo "安装完成。稍后可启动:"
    echo "  $PROJECT_DIR/start.sh"
  fi
}

main "$@"
