#!/usr/bin/env bash
set -euo pipefail

# 测试阶段替换 OpenUU 用：装新包、保留设置和系统授权，尽量不用手点。
#
#   ./scripts/setup-macos.sh [install] [App]    把新构建装到 /Applications（默认命令）
#   ./scripts/setup-macos.sh export [设置档]    把本机当前设置导出成设置档
#   ./scripts/setup-macos.sh apply  [设置档]    写回设置档（新机器用），然后引导系统授权
#   ./scripts/setup-macos.sh perms              强制重走一遍系统授权引导
#   ./scripts/setup-macos.sh signer             只创建本地签名证书（install 会自动调）
#
# 授权为什么能保留：ad-hoc 签名每次构建都变，系统就把它当成新 App，授权全部作废。
# install 会用一张固定的自签证书重签，签名要求不变，屏幕录制、辅助功能这些只需授权一次。
# 证书放在单独的钥匙串 ~/Library/Keychains/openuu-signing.keychain-db，密码随机生成，
# 存在 ~/.config/openuu/signer.env，全程不弹密码框。
#
# 设置档默认放在 ~/.config/openuu/macos-profile.sh，里面有中继 token，别提交到仓库。
# 同一台机器上替换 App 时设置本来就在，不用 apply；设置档是给新机器或清过数据时用的。
# 环境变量：
#   OPENUU_APP        安装位置，默认 /Applications/OpenUU.app
#   OPENUU_RESET_TCC  perms 命令用：1 = 先清掉旧授权；默认只在 ad-hoc 签名时清

BUNDLE_ID="ren.onekb.openuu"
APP_PATH="${OPENUU_APP:-/Applications/OpenUU.app}"
CONFIG_DIR="${HOME}/.config/openuu"
PROFILE_DEFAULT="${CONFIG_DIR}/macos-profile.sh"
SIGNER_ENV="${CONFIG_DIR}/signer.env"
SIGNER_NAME="OpenUU Local Signer"
SIGNER_KEYCHAIN="${HOME}/Library/Keychains/openuu-signing.keychain-db"
# 上次授权完成时 App 的签名要求，下次一样就跳过授权引导
GRANTED_MARK="${CONFIG_DIR}/granted-requirement"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IDENTITY_FILE="${HOME}/Library/Application Support/openuu/identity.json"

# 设置页里那些值得跨机器、跨安装保留的项。PIN、设备列表、窗口位置之类的不带。
# autoUnlockEnabled 不在里面：开它要先在 App 里录入登录密码，单独写这个开关没用。
PREF_KEYS=(
  openuu.shared.appLanguage
  openuu.shared.clipboardSync
  openuu.shared.notificationSync
  openuu.host.autoStartOnLaunch
  openuu.host.targetFPS
  openuu.host.captureScheme
  openuu.host.dynamicResolutionBoost
  openuu.host.remoteAudioSync
  openuu.host.muteHostAudio
  openuu.host.allowPrivacyBlackScreen
  openuu.host.lockScreenOnDisconnect
  openuu.host.silentClickMode
  openuu.host.hoverCursorSync
  openuu.host.preventDisplaySleep
  openuu.host.relockAfterAutoUnlock
  openuu.host.privacyScreenOnAutoUnlock
  openuu.host.suppressAntiFraudWarning
  openuu.client.defaultQualityMode
  openuu.client.showDebugHUD
  openuu.updater.policy
  openuu.updater.channel
  ts.mode
  ts.only
)

TCC_SERVICES=(ScreenCapture Accessibility PostEvent AudioCapture)

log() { printf '==> %s\n' "$*"; }

# 单引号包起来，值里的单引号转成 '\''，设置档读起来比 %q 清楚
sq() {
  local esc="'\\''"
  printf "'%s'" "${1//\'/${esc}}"
}
die() { printf '错误：%s\n' "$*" >&2; exit 1; }

wait_enter() {
  # 没有终端（比如被别的脚本调用）就不等了
  if [[ -t 0 ]]; then
    read -r -p "    $1，完成后回车继续…" _
  fi
}

app_running() { pgrep -xq OpenUU; }

quit_app() {
  app_running || return 0
  log "退出 OpenUU（它退出时会回写设置，得先关掉）"
  osascript -e "tell application id \"${BUNDLE_ID}\" to quit" >/dev/null 2>&1 || true
  for _ in $(seq 1 20); do
    app_running || return 0
    sleep 0.5
  done
  pkill -x OpenUU || true
  sleep 1
}

do_export() {
  local profile="$1"
  mkdir -p "$(dirname "${profile}")"
  local tmp
  tmp="$(mktemp)"
  {
    echo "# OpenUU macOS 设置档，由 setup-macos.sh export 于 $(date '+%Y-%m-%d %H:%M') 生成"
    echo "# 含中继 token，注意别外传。改完直接 ./scripts/setup-macos.sh apply 即可。"
    local key type flag value
    for key in "${PREF_KEYS[@]}"; do
      type="$(defaults read-type "${BUNDLE_ID}" "${key}" 2>/dev/null | awk '{print $3}')" || true
      case "${type}" in
        boolean) flag=-bool ;;
        integer) flag=-int ;;
        float)   flag=-float ;;
        string)  flag=-string ;;
        *) continue ;;
      esac
      value="$(defaults read "${BUNDLE_ID}" "${key}")"
      if [[ "${flag}" == -bool ]]; then
        [[ "${value}" == 1 ]] && value=true || value=false
      fi
      printf 'pref %s %s %s\n' "${key}" "${flag}" "$(sq "${value}")"
    done
    if [[ -f "${IDENTITY_FILE}" ]]; then
      printf 'wan_config %s\n' "$(sq "$(plutil -extract wan_config json -o - "${IDENTITY_FILE}")")"
    fi
  } >"${tmp}"
  chmod 600 "${tmp}"
  mv "${tmp}" "${profile}"
  log "已导出到 ${profile}（$(grep -c '^pref ' "${profile}") 项设置）"
}

pref() { defaults write "${BUNDLE_ID}" "$1" "$2" "$3"; }

PENDING_WAN=""
wan_config() { PENDING_WAN="$1"; }

ensure_identity() {
  [[ -f "${IDENTITY_FILE}" ]] && return 0
  log "还没有 identity.json，先启动一次 OpenUU 让它生成"
  open -a "${APP_PATH}"
  for _ in $(seq 1 40); do
    [[ -f "${IDENTITY_FILE}" ]] && break
    sleep 0.5
  done
  quit_app
  [[ -f "${IDENTITY_FILE}" ]] || die "等了 20 秒还没生成 ${IDENTITY_FILE}"
}

do_apply() {
  local profile="$1"
  [[ -f "${profile}" ]] || die "找不到设置档 ${profile}，先在配好的机器上跑一次：$0 export"
  [[ -d "${APP_PATH}" ]] || die "找不到 ${APP_PATH}，用 OPENUU_APP 指定 App 路径"

  quit_app
  log "写入 App 设置"
  # shellcheck disable=SC1090
  source "${profile}"

  if [[ -n "${PENDING_WAN}" ]]; then
    ensure_identity
    log "写入网络设置（协调服务器 / 中继 / 直连网卡）"
    cp "${IDENTITY_FILE}" "${IDENTITY_FILE}.bak"
    plutil -replace wan_config -json "${PENDING_WAN}" "${IDENTITY_FILE}"
    chmod 600 "${IDENTITY_FILE}"
  fi

  do_perms 1
}

is_adhoc_signed() {
  codesign -dv "${APP_PATH}" 2>&1 | grep -q 'Signature=adhoc'
}

open_pane() { open "x-apple.systempreferences:$1"; }

# 参数 1 = 先清掉旧授权
do_perms() {
  [[ -d "${APP_PATH}" ]] || die "找不到 ${APP_PATH}，用 OPENUU_APP 指定 App 路径"

  local reset="${1:-0}"
  if [[ "${reset}" == 1 ]]; then
    # 签名一变，旧授权在列表里看着还勾着，实际已经失效，清掉重新授权
    log "清理旧的隐私授权"
    quit_app
    local svc
    for svc in "${TCC_SERVICES[@]}"; do
      tccutil reset "${svc}" "${BUNDLE_ID}" >/dev/null 2>&1 || true
    done
  fi

  log "启动 OpenUU，让它出现在各授权列表里"
  open -a "${APP_PATH}"
  sleep 2

  log "1/4 屏幕与系统录音 → 打开 OpenUU"
  open_pane "com.apple.preference.security?Privacy_ScreenCapture"
  wait_enter "勾选 OpenUU（提示重启就点「稍后」）"

  log "2/4 辅助功能 → 打开 OpenUU"
  open_pane "com.apple.preference.security?Privacy_Accessibility"
  wait_enter "勾选 OpenUU"

  log "3/4 系统音频录制（只录系统声音时用，没有这一项可以跳过）"
  open_pane "com.apple.preference.security?Privacy_AudioCapture"
  wait_enter "勾选 OpenUU"

  log "4/4 登录项与扩展 → 允许 OpenUU（开机启动、锁屏自动解锁的 helper 都在这里）"
  open_pane "com.apple.LoginItems-Settings.extension"
  wait_enter "在「允许在后台」里打开 OpenUU"

  log "重启 OpenUU 让授权生效"
  quit_app
  open -a "${APP_PATH}"
  mkdir -p "${CONFIG_DIR}"
  designated_requirement >"${GRANTED_MARK}"
  log "完成，只要签名证书不变，以后替换 App 不用再授权"
}

designated_requirement() {
  codesign -dr - "${APP_PATH}" 2>&1 | sed -n 's/^designated => //p'
}

keychain_in_search_list() {
  security list-keychains -d user | grep -q "openuu-signing.keychain"
}

# 解锁签名钥匙串，并把证书的 SHA-1 放进 SIGNER_HASH
load_signer() {
  [[ -f "${SIGNER_ENV}" && -f "${SIGNER_KEYCHAIN}" ]] || return 1
  # shellcheck disable=SC1090
  source "${SIGNER_ENV}"
  security unlock-keychain -p "${SIGNER_KEYCHAIN_PASSWORD}" "${SIGNER_KEYCHAIN}"
  if ! keychain_in_search_list; then
    # codesign 只在搜索列表里找证书
    local current
    current="$(security list-keychains -d user | tr -d '"' | xargs)"
    # shellcheck disable=SC2086
    security list-keychains -d user -s ${current} "${SIGNER_KEYCHAIN}"
  fi
  SIGNER_HASH="$(security find-identity -p codesigning "${SIGNER_KEYCHAIN}" \
    | awk -v n="\"${SIGNER_NAME}\"" 'index($0, n) {print $2; exit}')"
  [[ -n "${SIGNER_HASH}" ]]
}

do_signer() {
  if load_signer; then
    log "签名证书已存在：${SIGNER_NAME}（${SIGNER_HASH}）"
    return 0
  fi
  [[ -e "${SIGNER_KEYCHAIN}" ]] && die "${SIGNER_KEYCHAIN} 已存在但读不出证书，确认没用后删掉再跑"

  log "创建本地签名证书 ${SIGNER_NAME}（只需一次）"
  local work password
  work="$(mktemp -d)"
  password="$(openssl rand -hex 16)"
  cat >"${work}/cert.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = ${SIGNER_NAME}
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
EOF
  # 用系统自带的 LibreSSL，它导出的 p12 security 能直接导入
  /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
    -config "${work}/cert.cnf" -keyout "${work}/key.pem" -out "${work}/cert.pem" 2>/dev/null
  /usr/bin/openssl pkcs12 -export -name "${SIGNER_NAME}" -passout "pass:${password}" \
    -inkey "${work}/key.pem" -in "${work}/cert.pem" -out "${work}/signer.p12"

  security create-keychain -p "${password}" "${SIGNER_KEYCHAIN}"
  # 不设超时、睡眠不上锁，免得构建到一半弹解锁框
  security set-keychain-settings "${SIGNER_KEYCHAIN}"
  security unlock-keychain -p "${password}" "${SIGNER_KEYCHAIN}"
  security import "${work}/signer.p12" -k "${SIGNER_KEYCHAIN}" -P "${password}" \
    -T /usr/bin/codesign >/dev/null
  # 允许 codesign 直接用私钥，不再弹「允许访问钥匙串」
  security set-key-partition-list -S apple-tool:,apple: -s -k "${password}" \
    "${SIGNER_KEYCHAIN}" >/dev/null
  rm -rf "${work:?}"

  mkdir -p "${CONFIG_DIR}"
  ( umask 077; printf 'SIGNER_KEYCHAIN_PASSWORD=%s\n' "${password}" >"${SIGNER_ENV}" )
  load_signer || die "证书导入后没找到 ${SIGNER_NAME}"
  log "签名证书就绪：${SIGNER_HASH}"
}

sign_installed_app() {
  local helper="${APP_PATH}/Contents/MacOS/OpenUUUnlockHelper"
  # 和 build-macos.sh 的签名方式保持一致，去掉 --deep 避免冲掉助手签名
  if [[ -f "${helper}" ]]; then
    codesign --force --options runtime --identifier ren.onekb.openuu.unlockd --sign "${SIGNER_HASH}" "${helper}"
  fi
  codesign --force --options runtime --sign "${SIGNER_HASH}" "${APP_PATH}"
  if [[ -f "${helper}" ]]; then
    codesign --verify --strict "${helper}"
  fi
  codesign --verify --strict "${APP_PATH}"
}

default_build() {
  if [[ "$(uname -m)" == arm64 ]]; then
    echo "${ROOT_DIR}/build/OpenUU.app"
  else
    echo "${ROOT_DIR}/build/OpenUU-x86_64.app"
  fi
}

do_install() {
  local src="${1:-$(default_build)}"
  [[ -d "${src}" ]] || die "找不到 ${src}，先跑 ./scripts/build-macos.sh"
  src="$(cd "${src}" && pwd)"
  [[ "${src}" != "${APP_PATH}" ]] || die "源和安装位置是同一个 App"

  do_signer
  quit_app

  log "安装 ${src} → ${APP_PATH}"
  rm -rf "${APP_PATH:?}"
  ditto "${src}" "${APP_PATH}"
  log "用 ${SIGNER_NAME} 重新签名"
  sign_installed_app

  # 设置被清过（或者新机器）且有设置档时，顺手恢复
  if ! defaults read "${BUNDLE_ID}" >/dev/null 2>&1 && [[ -f "${PROFILE_DEFAULT}" ]]; then
    log "没有找到 App 设置，从 ${PROFILE_DEFAULT} 恢复"
    # shellcheck disable=SC1090
    source "${PROFILE_DEFAULT}"
    if [[ -n "${PENDING_WAN}" ]]; then
      ensure_identity
      plutil -replace wan_config -json "${PENDING_WAN}" "${IDENTITY_FILE}"
      chmod 600 "${IDENTITY_FILE}"
    fi
  fi

  local requirement granted=""
  requirement="$(designated_requirement)"
  [[ -f "${GRANTED_MARK}" ]] && granted="$(cat "${GRANTED_MARK}")"
  if [[ -n "${requirement}" && "${requirement}" == "${granted}" ]]; then
    log "签名没变，沿用已有授权"
    open -a "${APP_PATH}"
    log "完成"
  else
    log "签名和上次授权时不同（第一次用固定证书时会这样），需要重新授权一次"
    do_perms 1
  fi
}

cmd="${1:-install}"
case "${cmd}" in
  install) do_install "${2:-}" ;;
  export)  do_export "${2:-${PROFILE_DEFAULT}}" ;;
  apply)   do_apply "${2:-${PROFILE_DEFAULT}}" ;;
  signer)  do_signer ;;
  perms)
    reset="${OPENUU_RESET_TCC:-auto}"
    if [[ "${reset}" == auto ]]; then
      is_adhoc_signed && reset=1 || reset=0
    fi
    do_perms "${reset}"
    ;;
  -h|--help|help) sed -n '4,23p' "$0" | sed 's/^# \{0,1\}//' ;;
  *) die "不认识的命令 ${cmd}，可用：install / export / apply / perms / signer" ;;
esac
