#!/usr/bin/env bash
set -euo pipefail

# Generate or import the persistent "OpenUU Release Signer" self-signed code-signing
# certificate on the local macOS release build machine.
# NEVER commit the generated keychain or .p12 private key to Git.

SIGNER_NAME="OpenUU Release Signer"
KEYCHAIN_PATH="${HOME}/Library/Keychains/openuu-release.keychain-db"
CONFIG_DIR="${HOME}/.config/openuu"
ENV_FILE="${CONFIG_DIR}/release-signer.env"

usage() {
  cat <<EOF
Usage:
  ./scripts/release-signer.sh create <export-p12-path>
  ./scripts/release-signer.sh import <p12-path>
  ./scripts/release-signer.sh status
EOF
}

ensure_search_list() {
  local current
  current="$(security list-keychains -d user | sed 's/^[[:space:]]*"//;s/"[[:space:]]*$//')"
  if ! printf '%s\n' "$current" | grep -Fqx "$KEYCHAIN_PATH"; then
    # shellcheck disable=SC2046
    security list-keychains -d user -s "$KEYCHAIN_PATH" $(printf '%s\n' "$current")
  fi
}

cmd_status() {
  if [[ ! -f "$KEYCHAIN_PATH" ]]; then
    echo "Release signer keychain not found: $KEYCHAIN_PATH"
    exit 1
  fi
  if [[ -f "$ENV_FILE" ]]; then
    # shellcheck disable=SC1090
    source "$ENV_FILE"
    security unlock-keychain -p "${RELEASE_SIGNER_KEYCHAIN_PASSWORD:-}" "$KEYCHAIN_PATH" 2>/dev/null || true
  fi
  security find-identity -p codesigning "$KEYCHAIN_PATH"
}

cmd_create() {
  if [[ -e "$KEYCHAIN_PATH" ]]; then
    echo "ERROR: Keychain already exists at $KEYCHAIN_PATH" >&2
    echo "Run './scripts/release-signer.sh status' to inspect it." >&2
    exit 1
  fi

  local backup_p12="${1:-}"
  if [[ -z "$backup_p12" ]]; then
    echo "ERROR: Please specify an explicit offline backup path for the .p12 private key." >&2
    echo "       Do NOT place it in ~/Desktop or ~/Documents (which may sync to iCloud)." >&2
    usage
    exit 1
  fi
  local abs_dir abs_p12
  abs_dir="$(cd "$(dirname "$backup_p12")" 2>/dev/null && pwd)" || {
    echo "ERROR: Parent directory does not exist: $(dirname "$backup_p12")" >&2
    exit 1
  }
  abs_p12="${abs_dir}/$(basename "$backup_p12")"
  case "$abs_p12" in
    "${HOME}/Desktop"/*|"${HOME}/Documents"/*|"${HOME}/Library/Mobile Documents"/*)
      echo "ERROR: Refusing to export private key into iCloud-synced folder ($abs_p12)." >&2
      echo "       Use an external drive or local non-synced directory (e.g. /Volumes/... or ~/.config/openuu/)." >&2
      exit 1
      ;;
  esac
  backup_p12="$abs_p12"
  local work kc_pw p12_pw
  work="$(mktemp -d)"
  trap 'rm -rf "$work"' EXIT

  kc_pw="$(openssl rand -hex 20)"
  p12_pw="$(openssl rand -hex 16)"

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

  /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
    -config "${work}/cert.cnf" -keyout "${work}/key.pem" -out "${work}/cert.pem" 2>/dev/null
  /usr/bin/openssl pkcs12 -export -name "${SIGNER_NAME}" -passout "pass:${p12_pw}" \
    -inkey "${work}/key.pem" -in "${work}/cert.pem" -out "${work}/signer.p12"

  security create-keychain -p "${kc_pw}" "${KEYCHAIN_PATH}"
  security set-keychain-settings "${KEYCHAIN_PATH}"
  security unlock-keychain -p "${kc_pw}" "${KEYCHAIN_PATH}"
  security import "${work}/signer.p12" -k "${KEYCHAIN_PATH}" -P "${p12_pw}" -T /usr/bin/codesign >/dev/null
  security set-key-partition-list -S apple-tool:,apple: -s -k "${kc_pw}" "${KEYCHAIN_PATH}" >/dev/null
  ensure_search_list

  mkdir -p "${CONFIG_DIR}"
  ( umask 077; printf 'RELEASE_SIGNER_KEYCHAIN_PASSWORD=%s\n' "${kc_pw}" >"${ENV_FILE}" )
  ( umask 077; cp "${work}/signer.p12" "${backup_p12}" )

  local sha1
  sha1="$(/usr/bin/openssl x509 -in "${work}/cert.pem" -noout -fingerprint -sha1 | cut -d= -f2 | tr -d ':' | tr '[:lower:]' '[:upper:]')"

  echo "==> Created '${SIGNER_NAME}' (SHA-1: ${sha1})"
  echo "==> Keychain: ${KEYCHAIN_PATH}"
  echo "==> Offline backup p12 saved to: ${backup_p12}"
  echo "==> Backup p12 password (store offline in password manager, then delete p12 from Desktop):"
  echo "    ${p12_pw}"
}

cmd_import() {
  local p12_path="${1:-}"
  if [[ -z "$p12_path" || ! -f "$p12_path" ]]; then
    echo "ERROR: Missing .p12 file path." >&2
    usage
    exit 1
  fi
  if [[ -e "$KEYCHAIN_PATH" ]]; then
    echo "ERROR: Keychain already exists at $KEYCHAIN_PATH" >&2
    exit 1
  fi

  local p12_pw kc_pw
  read -r -s -p "Enter backup .p12 password: " p12_pw
  echo ""
  kc_pw="$(openssl rand -hex 20)"

  security create-keychain -p "${kc_pw}" "${KEYCHAIN_PATH}"
  security set-keychain-settings "${KEYCHAIN_PATH}"
  security unlock-keychain -p "${kc_pw}" "${KEYCHAIN_PATH}"
  security import "${p12_path}" -k "${KEYCHAIN_PATH}" -P "${p12_pw}" -T /usr/bin/codesign >/dev/null
  security set-key-partition-list -S apple-tool:,apple: -s -k "${kc_pw}" "${KEYCHAIN_PATH}" >/dev/null
  ensure_search_list

  mkdir -p "${CONFIG_DIR}"
  ( umask 077; printf 'RELEASE_SIGNER_KEYCHAIN_PASSWORD=%s\n' "${kc_pw}" >"${ENV_FILE}" )
  echo "==> Imported '${SIGNER_NAME}' into ${KEYCHAIN_PATH}"
  cmd_status
}

case "${1:-}" in
  create) cmd_create "${2:-}" ;;
  import) cmd_import "${2:-}" ;;
  status) cmd_status ;;
  *) usage; exit 1 ;;
esac
