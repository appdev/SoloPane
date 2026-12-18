#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_VERSION="$(tr -d '[:space:]' < "$ROOT_DIR/VERSION" 2>/dev/null || echo "0.14.0")"
APP_BUILD="1400"
export PATH="$HOME/.rustup/toolchains/stable-aarch64-apple-darwin/bin:$HOME/.cargo/bin:$PATH"
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-/tmp/openuu-clang-cache}"

if [ -f "$ROOT_DIR/.env.local" ]; then
  set -a
  # shellcheck disable=SC1091
  . "$ROOT_DIR/.env.local"
  set +a
fi

echo "==> 1/3 Building openuu-core (Rust release staticlib)..."
MACOS_ARCH="${MACOS_ARCH:-all}"
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"

mkdir -p "$ROOT_DIR/target/release"
unset OPENUU_TSNET_TRIPLE
SWIFT_SCRATCH="$ROOT_DIR/apps/macos/.build"
case "$MACOS_ARCH" in
  tsnet)
    # Local experiment only. Keep the standard dual-arch release path unchanged.
    TRIPLE="$(rustc -vV | sed -n 's/^host: //p')"
    cargo build --manifest-path "$ROOT_DIR/Cargo.toml" -p openuu-core --release \
      --features embedded-tsnet --target "$TRIPLE" --offline
    export OPENUU_TSNET_TRIPLE="$TRIPLE"
    SWIFT_SCRATCH="$ROOT_DIR/target/tsnet-swift"
    BUILD_ARCHS=("$(uname -m)")
    ;;
  all)
    cargo build --manifest-path "$ROOT_DIR/Cargo.toml" -p openuu-core --release --target aarch64-apple-darwin --offline
    cargo build --manifest-path "$ROOT_DIR/Cargo.toml" -p openuu-core --release --target x86_64-apple-darwin --offline
    lipo -create \
      "$ROOT_DIR/target/aarch64-apple-darwin/release/libopenuu_core.a" \
      "$ROOT_DIR/target/x86_64-apple-darwin/release/libopenuu_core.a" \
      -output "$ROOT_DIR/target/release/libopenuu_core.a"
    BUILD_ARCHS=("arm64" "x86_64")
    ;;
  arm64)
    cargo build --manifest-path "$ROOT_DIR/Cargo.toml" -p openuu-core --release --target aarch64-apple-darwin --offline
    cp "$ROOT_DIR/target/aarch64-apple-darwin/release/libopenuu_core.a" "$ROOT_DIR/target/release/libopenuu_core.a"
    BUILD_ARCHS=("arm64")
    ;;
  x86_64)
    cargo build --manifest-path "$ROOT_DIR/Cargo.toml" -p openuu-core --release --target x86_64-apple-darwin --offline
    cp "$ROOT_DIR/target/x86_64-apple-darwin/release/libopenuu_core.a" "$ROOT_DIR/target/release/libopenuu_core.a"
    BUILD_ARCHS=("x86_64")
    ;;
  *)
    echo "ERROR: Unsupported MACOS_ARCH='$MACOS_ARCH' (use all, arm64, x86_64, or tsnet)" >&2
    exit 1
    ;;
esac

package_macos_app() {
  local ARCH="$1"
  local APP_DIR="$2"

  echo "==> 2/3 Building OpenUUApp (macOS Swift release, arch=${ARCH})..."
  # SwiftPM does not track the contents of an external -l archive.
  local BIN_DIR
  BIN_DIR="$(swift build --disable-sandbox --cache-path /tmp/openuu-spm-cache --scratch-path "$SWIFT_SCRATCH" --package-path "$ROOT_DIR/apps/macos" -c release --arch "$ARCH" --show-bin-path)"
  local BIN_PATH="${BIN_DIR}/OpenUUApp"
  local HELPER_PATH="${BIN_DIR}/OpenUUUnlockHelper"
  local archive="$ROOT_DIR/target/release/libopenuu_core.a"
  if [ "$MACOS_ARCH" = tsnet ]; then archive="$ROOT_DIR/target/$TRIPLE/release/libopenuu_core.a"; fi
  if [ -f "$BIN_PATH" ] && [ "$archive" -nt "$BIN_PATH" ]; then
    rm "$BIN_PATH"
  fi
  swift build \
    --disable-sandbox \
    --cache-path /tmp/openuu-spm-cache \
    --scratch-path "$SWIFT_SCRATCH" --package-path "$ROOT_DIR/apps/macos" \
    -c release \
    --arch "$ARCH"

  echo "==> 3/3 Packaging standalone $APP_DIR (arch=${ARCH})..."
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" \
  "$APP_DIR/Contents/Resources/zh-Hans.lproj" \
  "$APP_DIR/Contents/Resources/zh-Hant.lproj" \
  "$APP_DIR/Contents/Resources/en.lproj" \
  "$APP_DIR/Contents/Resources/ja.lproj" \
  "$APP_DIR/Contents/Resources/ko.lproj" \
  "$APP_DIR/Contents/Resources/de.lproj" \
  "$APP_DIR/Contents/Resources/es.lproj" \
  "$APP_DIR/Contents/Resources/fr.lproj" \
  "$APP_DIR/Contents/Resources/pt-BR.lproj" \
  "$APP_DIR/Contents/Resources/ru.lproj"
cp "$BIN_PATH" "$APP_DIR/Contents/MacOS/OpenUU"
if [ -f "$HELPER_PATH" ]; then
  cp "$HELPER_PATH" "$APP_DIR/Contents/MacOS/OpenUUUnlockHelper"
fi
if [ "$MACOS_ARCH" != tsnet ] && [ "${OPENUU_ENABLE_TS_PLUGIN:-0}" = 1 ]; then
  cp "$ROOT_DIR/build/plugins/tailscale-$ARCH-notices.txt" "$APP_DIR/Contents/Resources/Tailscale-Notices.txt"
  cp "$ROOT_DIR/build/plugins/tailscale-$ARCH.json" "$APP_DIR/Contents/Resources/tailscale.json"
fi
if [ -f "$ROOT_DIR/apps/macos/Resources/AppIcon.icns" ]; then
  cp "$ROOT_DIR/apps/macos/Resources/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
fi
if [ -f "$ROOT_DIR/apps/macos/Resources/AppIcon.png" ]; then
  cp "$ROOT_DIR/apps/macos/Resources/AppIcon.png" "$APP_DIR/Contents/Resources/AppIcon.png"
fi
if [ -f "$ROOT_DIR/apps/macos/Resources/BrandMark.png" ]; then
  cp "$ROOT_DIR/apps/macos/Resources/BrandMark.png" "$APP_DIR/Contents/Resources/BrandMark.png"
fi

cat > "$APP_DIR/Contents/Resources/zh-Hans.lproj/InfoPlist.strings" << 'EOF'
"CFBundleDisplayName" = "串门";
"CFBundleName" = "串门";
"NSLocalNetworkUsageDescription" = "串门 需要在局域网内自动发现并连接你的另一台 Mac。";
"NSScreenCaptureUsageDescription" = "串门 需要屏幕录制权限以实时捕获你选择的单个应用窗口。";
"NSAudioCaptureUsageDescription" = "串门 需要系统音频采集权限，以便在远控时将应用声音传到控制端并自动静音被控电脑外放。";
"NSDesktopFolderUsageDescription" = "串门 需要访问桌面文件夹以完成远程复制粘贴文件。";
"NSDocumentsFolderUsageDescription" = "串门 需要访问文稿文件夹以完成远程复制粘贴文件。";
"NSDownloadsFolderUsageDescription" = "串门 需要访问下载文件夹以完成远程复制粘贴文件。";
"NSRemovableVolumesUsageDescription" = "串门 需要访问可移动宗卷以完成远程复制粘贴文件。";
EOF

cat > "$APP_DIR/Contents/Resources/zh-Hant.lproj/InfoPlist.strings" << 'EOF'
"CFBundleDisplayName" = "串門";
"CFBundleName" = "串門";
"NSLocalNetworkUsageDescription" = "串門 需要在區域網路內自動發現並連接你的另一台 Mac。";
"NSScreenCaptureUsageDescription" = "串門 需要螢幕錄製權限以即時擷取你選擇的單個應用程式視窗。";
"NSAudioCaptureUsageDescription" = "串門 需要系統音訊擷取權限，以便在遠端控制時將應用程式聲音傳至控制端並自動靜音被控電腦喇叭。";
"NSDesktopFolderUsageDescription" = "串門 需要存取桌面檔案夾以完成遠端複製貼上檔案。";
"NSDocumentsFolderUsageDescription" = "串門 需要存取文件檔案夾以完成遠端複製貼上檔案。";
"NSDownloadsFolderUsageDescription" = "串門 需要存取下載檔案夾以完成遠端複製貼上檔案。";
"NSRemovableVolumesUsageDescription" = "串門 需要存取卸除式磁碟區以完成遠端複製貼上檔案。";
EOF

cat > "$APP_DIR/Contents/Resources/en.lproj/InfoPlist.strings" << 'EOF'
"CFBundleDisplayName" = "SoloPane";
"CFBundleName" = "SoloPane";
"NSLocalNetworkUsageDescription" = "SoloPane needs local network access to discover and connect to your other Mac.";
"NSScreenCaptureUsageDescription" = "SoloPane needs Screen Recording permission to stream the application windows you select.";
"NSAudioCaptureUsageDescription" = "SoloPane needs System Audio Recording permission to stream remote app audio and mute the host speaker while connected.";
"NSDesktopFolderUsageDescription" = "SoloPane needs access to your Desktop folder to complete remote clipboard file transfers.";
"NSDocumentsFolderUsageDescription" = "SoloPane needs access to your Documents folder to complete remote clipboard file transfers.";
"NSDownloadsFolderUsageDescription" = "SoloPane needs access to your Downloads folder to complete remote clipboard file transfers.";
"NSRemovableVolumesUsageDescription" = "SoloPane needs access to removable volumes to complete remote clipboard file transfers.";
EOF

cat > "$APP_DIR/Contents/Resources/ja.lproj/InfoPlist.strings" << 'EOF'
"CFBundleDisplayName" = "SoloPane";
"CFBundleName" = "SoloPane";
"NSLocalNetworkUsageDescription" = "SoloPane が同一ネットワーク上の他の Mac を自動検出し接続するために、ローカルネットワークへのアクセスが必要です。";
"NSScreenCaptureUsageDescription" = "SoloPane が選択した単一アプリウィンドウをリアルタイムにキャプチャするため、画面収録権限が必要です。";
"NSAudioCaptureUsageDescription" = "リモート操作中にアプリの音声を操作側へ送信し、ホスト側のスピーカーを自動ミュートするため、システムオーディオ録音権限が必要です。";
"NSDesktopFolderUsageDescription" = "リモートのクリップボードからファイルを貼り付けるため、デスクトップフォルダへのアクセスが必要です。";
"NSDocumentsFolderUsageDescription" = "リモートのクリップボードからファイルを貼り付けるため、書類フォルダへのアクセスが必要です。";
"NSDownloadsFolderUsageDescription" = "リモートのクリップボードからファイルを貼り付けるため、ダウンロードフォルダへのアクセスが必要です。";
"NSRemovableVolumesUsageDescription" = "リモートのクリップボードからファイルを貼り付けるため、リムーバブルボリュームへのアクセスが必要です。";
EOF

cat > "$APP_DIR/Contents/Resources/ko.lproj/InfoPlist.strings" << 'EOF'
"CFBundleDisplayName" = "SoloPane";
"CFBundleName" = "SoloPane";
"NSLocalNetworkUsageDescription" = "SoloPane가 로컬 네트워크에서 다른 Mac을 자동으로 찾고 연결하려면 로컬 네트워크 접근 권한이 필요합니다.";
"NSScreenCaptureUsageDescription" = "SoloPane가 선택한 개별 앱 창을 실시간으로 전송하려면 화면 기록 권한이 필요합니다.";
"NSAudioCaptureUsageDescription" = "원격 제어 중 앱 오디오를 컨트롤러로 전송하고 호스트 스피커를 자동 음소거하려면 시스템 오디오 녹음 권한이 필요합니다.";
"NSDesktopFolderUsageDescription" = "원격 클립보드 파일 붙여넣기를 완료하려면 데스크탑 폴더 접근 권한이 필요합니다.";
"NSDocumentsFolderUsageDescription" = "원격 클립보드 파일 붙여넣기를 완료하려면 문서 폴더 접근 권한이 필요합니다.";
"NSDownloadsFolderUsageDescription" = "원격 클립보드 파일 붙여넣기를 완료하려면 다운로드 폴더 접근 권한이 필요합니다.";
"NSRemovableVolumesUsageDescription" = "원격 클립보드 파일 붙여넣기를 완료하려면 이동식 볼륨 접근 권한이 필요합니다.";
EOF

cat > "$APP_DIR/Contents/Resources/de.lproj/InfoPlist.strings" << 'EOF'
"CFBundleDisplayName" = "SoloPane";
"CFBundleName" = "SoloPane";
"NSLocalNetworkUsageDescription" = "SoloPane benötigt Zugriff auf das lokale Netzwerk, um deinen anderen Mac zu finden und zu verbinden.";
"NSScreenCaptureUsageDescription" = "SoloPane benötigt die Berechtigung „Bildschirmaufnahme“, um ausgewählte App-Fenster live zu übertragen.";
"NSAudioCaptureUsageDescription" = "SoloPane benötigt die Berechtigung „Systemaudioaufnahme“, um App-Audio zu übertragen und den Host-Lautsprecher während der Verbindung stummzuschalten.";
"NSDesktopFolderUsageDescription" = "SoloPane benötigt Zugriff auf den Schreibtisch-Ordner, um Dateien über die Remote-Zwischenablage einzufügen.";
"NSDocumentsFolderUsageDescription" = "SoloPane benötigt Zugriff auf den Dokumente-Ordner, um Dateien über die Remote-Zwischenablage einzufügen.";
"NSDownloadsFolderUsageDescription" = "SoloPane benötigt Zugriff auf den Downloads-Ordner, um Dateien über die Remote-Zwischenablage einzufügen.";
"NSRemovableVolumesUsageDescription" = "SoloPane benötigt Zugriff auf Wechselmedien, um Dateien über die Remote-Zwischenablage einzufügen.";
EOF

cat > "$APP_DIR/Contents/Resources/es.lproj/InfoPlist.strings" << 'EOF'
"CFBundleDisplayName" = "SoloPane";
"CFBundleName" = "SoloPane";
"NSLocalNetworkUsageDescription" = "SoloPane necesita acceso a la red local para detectar y conectarse a tu otro Mac.";
"NSScreenCaptureUsageDescription" = "SoloPane necesita permiso de Grabación de pantalla para transmitir las ventanas de aplicaciones que selecciones.";
"NSAudioCaptureUsageDescription" = "SoloPane necesita permiso de Grabación de audio del sistema para transmitir el sonido remoto y silenciar el altavoz del anfitrión mientras está conectado.";
"NSDesktopFolderUsageDescription" = "SoloPane necesita acceso a tu carpeta Escritorio para completar la transferencia de archivos del portapapeles remoto.";
"NSDocumentsFolderUsageDescription" = "SoloPane necesita acceso a tu carpeta Documentos para completar la transferencia de archivos del portapapeles remoto.";
"NSDownloadsFolderUsageDescription" = "SoloPane necesita acceso a tu carpeta Descargas para completar la transferencia de archivos del portapapeles remoto.";
"NSRemovableVolumesUsageDescription" = "SoloPane necesita acceso a volúmenes extraíbles para completar la transferencia de archivos del portapapeles remoto.";
EOF

cat > "$APP_DIR/Contents/Resources/fr.lproj/InfoPlist.strings" << 'EOF'
"CFBundleDisplayName" = "SoloPane";
"CFBundleName" = "SoloPane";
"NSLocalNetworkUsageDescription" = "SoloPane a besoin d'accéder au réseau local pour découvrir et se connecter à votre autre Mac.";
"NSScreenCaptureUsageDescription" = "SoloPane a besoin de l'autorisation d'enregistrement de l'écran pour diffuser les fenêtres d'applications que vous sélectionnez.";
"NSAudioCaptureUsageDescription" = "SoloPane a besoin de l'autorisation d'enregistrement audio système pour diffuser le son des applications à distance et couper le haut-parleur de l'hôte pendant la connexion.";
"NSDesktopFolderUsageDescription" = "SoloPane a besoin d'accéder au dossier Bureau pour terminer le transfert de fichiers du presse-papiers distant.";
"NSDocumentsFolderUsageDescription" = "SoloPane a besoin d'accéder au dossier Documents pour terminer le transfert de fichiers du presse-papiers distant.";
"NSDownloadsFolderUsageDescription" = "SoloPane a besoin d'accéder au dossier Téléchargements pour terminer le transfert de fichiers du presse-papiers distant.";
"NSRemovableVolumesUsageDescription" = "SoloPane a besoin d'accéder aux volumes amovibles pour terminer le transfert de fichiers du presse-papiers distant.";
EOF

cat > "$APP_DIR/Contents/Resources/pt-BR.lproj/InfoPlist.strings" << 'EOF'
"CFBundleDisplayName" = "SoloPane";
"CFBundleName" = "SoloPane";
"NSLocalNetworkUsageDescription" = "O SoloPane precisa de acesso à rede local para descobrir e conectar-se ao seu outro Mac.";
"NSScreenCaptureUsageDescription" = "O SoloPane precisa da permissão de Gravação de Tela para transmitir as janelas de aplicativos selecionadas.";
"NSAudioCaptureUsageDescription" = "O SoloPane precisa da permissão de Gravação de Áudio do Sistema para transmitir o áudio remoto do app e silenciar o alto-falante do host durante a conexão.";
"NSDesktopFolderUsageDescription" = "O SoloPane precisa de acesso à pasta Mesa para concluir a transferência de arquivos da área de transferência remota.";
"NSDocumentsFolderUsageDescription" = "O SoloPane precisa de acesso à pasta Documentos para concluir a transferência de arquivos da área de transferência remota.";
"NSDownloadsFolderUsageDescription" = "O SoloPane precisa de acesso à pasta Transferências para concluir a transferência de arquivos da área de transferência remota.";
"NSRemovableVolumesUsageDescription" = "O SoloPane precisa de acesso a volumes removíveis para concluir a transferência de arquivos da área de transferência remota.";
EOF

cat > "$APP_DIR/Contents/Resources/ru.lproj/InfoPlist.strings" << 'EOF'
"CFBundleDisplayName" = "SoloPane";
"CFBundleName" = "SoloPane";
"NSLocalNetworkUsageDescription" = "SoloPane требуется доступ к локальной сети для обнаружения и подключения к другим вашим Mac.";
"NSScreenCaptureUsageDescription" = "SoloPane требуется разрешение на запись экрана для трансляции выбранных окон приложений.";
"NSAudioCaptureUsageDescription" = "SoloPane требуется доступ к системному аудио, чтобы передавать звук приложений и отключать динамики хоста во время сеанса.";
"NSDesktopFolderUsageDescription" = "SoloPane требуется доступ к папке «Рабочий стол» для завершения передачи файлов через удалённый буфер обмена.";
"NSDocumentsFolderUsageDescription" = "SoloPane требуется доступ к папке «Документы» для завершения передачи файлов через удалённый буфер обмена.";
"NSDownloadsFolderUsageDescription" = "SoloPane требуется доступ к папке «Загрузки» для завершения передачи файлов через удалённый буфер обмена.";
"NSRemovableVolumesUsageDescription" = "SoloPane требуется доступ к съёмным томам для завершения передачи файлов через удалённый буфер обмена.";
EOF

cat > "$APP_DIR/Contents/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleLocalizations</key>
    <array>
        <string>en</string>
        <string>zh-Hans</string>
        <string>zh-Hant</string>
        <string>ja</string>
        <string>ko</string>
        <string>de</string>
        <string>es</string>
        <string>fr</string>
        <string>pt-BR</string>
        <string>ru</string>
    </array>
    <key>CFBundleExecutable</key>
    <string>OpenUU</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>LSHasLocalizedDisplayName</key>
    <true/>
    <key>CFBundleIdentifier</key>
    <string>ren.onekb.openuu</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>SoloPane</string>
    <key>CFBundleDisplayName</key>
    <string>SoloPane</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${APP_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${APP_BUILD}</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSLocalNetworkUsageDescription</key>
    <string>SoloPane needs local network access to discover and connect to your other Mac.</string>
    <key>NSBonjourServices</key>
    <array>
        <string>_openuu._udp</string>
    </array>
    <key>NSScreenCaptureUsageDescription</key>
    <string>SoloPane needs Screen Recording permission to stream the application windows you select.</string>
    <key>NSAudioCaptureUsageDescription</key>
    <string>SoloPane needs System Audio Recording permission to stream remote app audio and mute the host speaker while connected.</string>
    <key>NSDesktopFolderUsageDescription</key>
    <string>SoloPane needs access to your Desktop folder to complete remote clipboard file transfers.</string>
    <key>NSDocumentsFolderUsageDescription</key>
    <string>SoloPane needs access to your Documents folder to complete remote clipboard file transfers.</string>
    <key>NSDownloadsFolderUsageDescription</key>
    <string>SoloPane needs access to your Downloads folder to complete remote clipboard file transfers.</string>
    <key>NSRemovableVolumesUsageDescription</key>
    <string>SoloPane needs access to removable volumes to complete remote clipboard file transfers.</string>
</dict>
</plist>
EOF

SIGN_ID="${OPENUU_CODESIGN_IDENTITY:-}"
SIGN_KEYCHAIN=""
if [ -z "$SIGN_ID" ]; then
  # Unlock optional release/local signer keychains if present on the build machine
  RELEASE_KC="${HOME}/Library/Keychains/openuu-release.keychain-db"
  LOCAL_KC="${HOME}/Library/Keychains/openuu-signing.keychain-db"
  if [ -f "${HOME}/.config/openuu/release-signer.env" ] && [ -f "$RELEASE_KC" ]; then
    # shellcheck disable=SC1090
    source "${HOME}/.config/openuu/release-signer.env"
    security unlock-keychain -p "${RELEASE_SIGNER_KEYCHAIN_PASSWORD:-}" "$RELEASE_KC" 2>/dev/null || true
  fi
  if [ -f "${HOME}/.config/openuu/signer.env" ] && [ -f "$LOCAL_KC" ]; then
    # shellcheck disable=SC1090
    source "${HOME}/.config/openuu/signer.env"
    security unlock-keychain -p "${SIGNER_KEYCHAIN_PASSWORD:-}" "$LOCAL_KC" 2>/dev/null || true
  fi
  # Trusted Apple identities (-v) first; self-signed certs require omitting -v because they are not in System Roots.
  VALID_IDS="$(security find-identity -v -p codesigning 2>/dev/null || true)"
  ALL_IDS="$(security find-identity -p codesigning 2>/dev/null || true)"
  SIGN_ID="$(printf '%s\n' "$VALID_IDS" | sed -n 's/.*"\(Developer ID Application:[^"]*\)".*/\1/p' | head -n 1)"
  if [ -z "$SIGN_ID" ] && [ -f "$RELEASE_KC" ]; then
    SIGN_ID="$(security find-identity -p codesigning "$RELEASE_KC" 2>/dev/null | awk '/"OpenUU Release Signer"/ { print $2; exit }')"
    [ -n "$SIGN_ID" ] && SIGN_KEYCHAIN="$RELEASE_KC"
  fi
  if [ -z "$SIGN_ID" ]; then
    SIGN_ID="$(printf '%s\n' "$ALL_IDS" | awk '/"OpenUU Release Signer"/ { print $2; exit }')"
  fi
  if [ -z "$SIGN_ID" ]; then
    SIGN_ID="$(printf '%s\n' "$VALID_IDS" | sed -n 's/.*"\(Apple Development:[^"]*\)".*/\1/p' | head -n 1)"
  fi
  if [ -z "$SIGN_ID" ] && [ -f "$LOCAL_KC" ]; then
    SIGN_ID="$(security find-identity -p codesigning "$LOCAL_KC" 2>/dev/null | awk '/"OpenUU Local Signer"/ { print $2; exit }')"
    [ -n "$SIGN_ID" ] && SIGN_KEYCHAIN="$LOCAL_KC"
  fi
  if [ -z "$SIGN_ID" ]; then
    SIGN_ID="$(printf '%s\n' "$ALL_IDS" | awk '/"OpenUU Local Signer"/ { print $2; exit }')"
  fi
fi

  if [ -n "$SIGN_ID" ]; then
    echo "==> Signing with persistent certificate: $SIGN_ID"
    local KC_ARGS=()
    if [ -n "$SIGN_KEYCHAIN" ]; then
      KC_ARGS=(--keychain "$SIGN_KEYCHAIN")
    fi
    if [ -f "$APP_DIR/Contents/MacOS/OpenUUUnlockHelper" ]; then
      codesign --force --options runtime --identifier ren.onekb.openuu.unlockd ${KC_ARGS[@]+"${KC_ARGS[@]}"} --sign "$SIGN_ID" "$APP_DIR/Contents/MacOS/OpenUUUnlockHelper"
    fi
    # Sign the outer app bundle WITHOUT --deep so the helper's identifier & runtime signature are preserved.
    codesign --force --options runtime ${KC_ARGS[@]+"${KC_ARGS[@]}"} --sign "$SIGN_ID" "$APP_DIR"
  else
    echo "==> WARNING: No persistent code-signing certificate found; falling back to ad-hoc signing (TCC permissions will reset on rebuild)."
    if [ -f "$APP_DIR/Contents/MacOS/OpenUUUnlockHelper" ]; then
      codesign --force --identifier ren.onekb.openuu.unlockd --sign - "$APP_DIR/Contents/MacOS/OpenUUUnlockHelper"
    fi
    codesign --force --sign - "$APP_DIR"
  fi

  echo "==> Done! Standalone app created at:"
  echo "    $APP_DIR ($(lipo -archs "$APP_DIR/Contents/MacOS/OpenUU"))"
}

for ARCH in "${BUILD_ARCHS[@]}"; do
  if [ "$MACOS_ARCH" = "tsnet" ]; then
    package_macos_app "$ARCH" "$ROOT_DIR/build/OpenUU-tsnet.app"
  elif [ "$ARCH" = "arm64" ]; then
    package_macos_app "arm64" "$ROOT_DIR/build/OpenUU.app"
  else
    package_macos_app "x86_64" "$ROOT_DIR/build/OpenUU-x86_64.app"
  fi
done
