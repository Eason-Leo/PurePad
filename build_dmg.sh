#!/bin/bash
set -euo pipefail

# ==============================================================================
# PurePad Release Builder & DMG Packager (macOS 26 / 27)
# Builds Release PurePad.app + embedded PurePadFinderSync.appex, performs strict
# inside-out signing, and packages a compressed read-only PurePad.dmg.
#
# Usage:
#   ./build_dmg.sh                # Native Apple Silicon Release + DMG (recommended for macOS 26/27)
#   ./build_dmg.sh --app-only     # Build & sign PurePad.app only (skip DMG)
#   ./build_dmg.sh --universal    # Optional arm64 + x86_64 Universal build
#   SIGN_IDENTITY="PurePad Dev" ./build_dmg.sh
# ==============================================================================

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="PurePad"
EXECUTABLE_NAME="PurePad"
EXT_NAME="PurePadFinderSync"
EXT_BUNDLE_ID="com.purepad.app.FinderSync"

DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/${APP_NAME}.app"
DMG_PATH="$DIST_DIR/${APP_NAME}.dmg"

CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
PLUGINS_DIR="$CONTENTS_DIR/PlugIns"

APPEX_BUNDLE="$PLUGINS_DIR/${EXT_NAME}.appex"
APPEX_CONTENTS="$APPEX_BUNDLE/Contents"
APPEX_MACOS="$APPEX_CONTENTS/MacOS"
APPEX_RESOURCES="$APPEX_CONTENTS/Resources"

SIGN_IDENTITY_SOURCE=""
if [ -n "${SIGN_IDENTITY:-}" ]; then
    SIGN_IDENTITY_SOURCE="environment variable"
elif security find-identity -v -p codesigning 2>/dev/null | grep -q '"PurePad Dev"'; then
    SIGN_IDENTITY="PurePad Dev"
    SIGN_IDENTITY_SOURCE="auto-detected local certificate"
else
    SIGN_IDENTITY="-"
    SIGN_IDENTITY_SOURCE="ad-hoc fallback (PurePad Dev not found)"
fi
BUILD_MODE="native"
PACKAGE_DMG=1
SDK_PATH="$(xcrun --show-sdk-path)"

for arg in "$@"; do
    case "$arg" in
        --native)
            BUILD_MODE="native"
            ;;
        --universal)
            BUILD_MODE="universal"
            ;;
        --app-only|--no-dmg)
            PACKAGE_DMG=0
            ;;
        --help|-h)
            echo "Usage: ./build_dmg.sh [--native | --universal] [--app-only]"
            exit 0
            ;;
        *)
            echo "Unknown option: $arg" >&2
            exit 1
            ;;
    esac
done

cd "$ROOT_DIR"

echo "==> [1/7] Checking toolchain & signing identity..."
swift --version
echo "    Signing Identity: ${SIGN_IDENTITY} (${SIGN_IDENTITY_SOURCE})"

# Ensure OOXML blank templates exist
if [ ! -f "$ROOT_DIR/Resources/Templates/blank.docx" ] \
    || [ ! -f "$ROOT_DIR/Resources/Templates/blank.xlsx" ] \
    || [ ! -f "$ROOT_DIR/Resources/Templates/blank.pptx" ]; then
    echo "==> Generating valid OOXML blank templates..."
    python3 "$ROOT_DIR/scripts/generate_templates.py"
fi

# Clean temporary staging directory on exit
TMP_STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_STAGE_DIR"' EXIT

BINARY_PATH=""
ACTUAL_UNIVERSAL=0

if [ "$BUILD_MODE" = "universal" ]; then
    echo "==> [2/7] Building Universal Release ${APP_NAME} (arm64 + x86_64)..."
    swift build -c release --arch arm64 --arch x86_64
    BIN_DIR="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)"
    BINARY_PATH="$BIN_DIR/$EXECUTABLE_NAME"
    ACTUAL_UNIVERSAL=1
else
    echo "==> [2/7] Building Native Release ${APP_NAME} ($(uname -m))..."
    swift build -c release
    BIN_DIR="$(swift build -c release --show-bin-path)"
    BINARY_PATH="$BIN_DIR/$EXECUTABLE_NAME"
fi

if [ ! -f "$BINARY_PATH" ]; then
    echo "❌ Build error: compiled binary not found at $BINARY_PATH" >&2
    exit 1
fi

echo "==> [3/7] Building Finder Sync Extension (${EXT_NAME}.appex)..."
EXT_SOURCES=(
    "$ROOT_DIR/Sources/SharedFinderMenu/FinderMenuConfig.swift"
    "$ROOT_DIR/Sources/FinderSyncExtension/FinderSync.swift"
)

compile_ext_arch() {
    local arch="$1"
    local out_bin="$2"
    swiftc \
        -O \
        -swift-version 6 \
        -parse-as-library \
        -application-extension \
        -module-name "$EXT_NAME" \
        -target "${arch}-apple-macos26.0" \
        -sdk "$SDK_PATH" \
        -framework AppKit \
        -framework Foundation \
        -framework FinderSync \
        -Xlinker -e -Xlinker _NSExtensionMain \
        "${EXT_SOURCES[@]}" \
        -o "$out_bin"
}

EXT_BINARY_PATH="$TMP_STAGE_DIR/$EXT_NAME"
if [ "$ACTUAL_UNIVERSAL" -eq 1 ]; then
    compile_ext_arch arm64 "$TMP_STAGE_DIR/${EXT_NAME}_arm64"
    compile_ext_arch x86_64 "$TMP_STAGE_DIR/${EXT_NAME}_x86_64"
    lipo -create -output "$EXT_BINARY_PATH" \
        "$TMP_STAGE_DIR/${EXT_NAME}_arm64" \
        "$TMP_STAGE_DIR/${EXT_NAME}_x86_64"
else
    compile_ext_arch "$(uname -m)" "$EXT_BINARY_PATH"
fi

echo "==> [4/7] Preparing PurePad AppIcon.icns..."
if [ ! -f "$ROOT_DIR/Resources/AppIcon.icns" ]; then
    ICON_TMP="$TMP_STAGE_DIR/icon"
    mkdir -p "$ICON_TMP"
    swift "$ROOT_DIR/scripts/make_icon.swift" "$ICON_TMP"
    iconutil -c icns "$ICON_TMP/AppIcon.iconset" -o "$ROOT_DIR/Resources/AppIcon.icns"
fi

echo "==> [5/7] Assembling ${APP_NAME}.app & embedded PlugIns/${EXT_NAME}.appex..."
rm -rf "$APP_BUNDLE"
if [ "$PACKAGE_DMG" -eq 1 ]; then
    rm -f "$DMG_PATH"
fi
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR" "$APPEX_MACOS" "$APPEX_RESOURCES/Templates"

# Main App
cp "$BINARY_PATH" "$MACOS_DIR/$EXECUTABLE_NAME"
chmod +x "$MACOS_DIR/$EXECUTABLE_NAME"
strip -u -r "$MACOS_DIR/$EXECUTABLE_NAME" 2>/dev/null || true

cp "$ROOT_DIR/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"
cp "$ROOT_DIR/Resources/AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"
printf "APPL????" > "$CONTENTS_DIR/PkgInfo"

# Embedded Finder Sync Extension (.appex)
cp "$EXT_BINARY_PATH" "$APPEX_MACOS/$EXT_NAME"
chmod +x "$APPEX_MACOS/$EXT_NAME"
strip -u -r "$APPEX_MACOS/$EXT_NAME" 2>/dev/null || true

cp "$ROOT_DIR/Resources/FinderSync/Info.plist" "$APPEX_CONTENTS/Info.plist"
cp "$ROOT_DIR/Resources/Templates/blank.docx" "$APPEX_RESOURCES/Templates/blank.docx"
cp "$ROOT_DIR/Resources/Templates/blank.xlsx" "$APPEX_RESOURCES/Templates/blank.xlsx"
cp "$ROOT_DIR/Resources/Templates/blank.pptx" "$APPEX_RESOURCES/Templates/blank.pptx"

# Clean Finder metadata & extended attributes before signing
xattr -cr "$APP_BUNDLE"

echo "==> [6/7] Inside-out code signing with '${SIGN_IDENTITY}' (.appex with Sandbox entitlements FIRST, then ${APP_NAME}.app)..."
APPEX_ENTITLEMENTS="$ROOT_DIR/Resources/FinderSync/FinderSync.entitlements"

if [[ "$SIGN_IDENTITY" == Developer\ ID\ Application:* ]]; then
    codesign --force --options runtime --sign "$SIGN_IDENTITY" --entitlements "$APPEX_ENTITLEMENTS" "$APPEX_BUNDLE"
    # IMPORTANT: Never pass --deep when signing outer .app, or it strips the nested .appex sandbox entitlements
    codesign --force --options runtime --sign "$SIGN_IDENTITY" "$APP_BUNDLE"
else
    codesign --force --sign "$SIGN_IDENTITY" --entitlements "$APPEX_ENTITLEMENTS" --timestamp=none "$APPEX_BUNDLE"
    # IMPORTANT: Never pass --deep when signing outer .app, or it strips the nested .appex sandbox entitlements
    codesign --force --sign "$SIGN_IDENTITY" --timestamp=none "$APP_BUNDLE"
fi

codesign --verify --strict "$APPEX_BUNDLE"
codesign --verify --deep --strict "$APP_BUNDLE"

APP_SIZE="$(du -sh "$APP_BUNDLE" | awk '{print $1}')"
APP_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$CONTENTS_DIR/Info.plist" 2>/dev/null || echo 'unknown')"
MAIN_ARCH="$(lipo -info "$MACOS_DIR/$EXECUTABLE_NAME" 2>/dev/null || file "$MACOS_DIR/$EXECUTABLE_NAME")"
EXT_ARCH="$(lipo -info "$APPEX_MACOS/$EXT_NAME" 2>/dev/null || file "$APPEX_MACOS/$EXT_NAME")"

if [ "$PACKAGE_DMG" -eq 1 ]; then
    echo "==> [7/7] Packaging compressed read-only ${APP_NAME}.dmg..."
    DMG_STAGING="$TMP_STAGE_DIR/dmg_root"
    mkdir -p "$DMG_STAGING"

    ditto "$APP_BUNDLE" "$DMG_STAGING/${APP_NAME}.app"
    ln -s /Applications "$DMG_STAGING/Applications"

    cat > "$DMG_STAGING/安装与首次打开说明.txt" <<'EOF'
PurePad 安装与首次打开说明（适用于 macOS 26 / 27）
================================================

1. 安装应用
   将 PurePad.app 拖入右侧「Applications（应用程序）」文件夹，
   安装后可将 PurePad 图标拖至程序坞（Dock）固定，随时一键秒开启动台。

2. 首次打开若系统拦截（未公证提示）
   打开「系统设置 → 隐私与安全性」，向下滚动找到 PurePad 的拦截提示，
   点击「仍要打开」并输入密码确认即可正常使用。

3. 如在其他 Mac 上提示“已损坏，无法打开”
   这是 macOS 下载隔离属性导致，请打开「终端」执行以下命令后重新打开即可：
   xattr -cr /Applications/PurePad.app

4. 常用设置与可选系统权限（无需关闭 SIP 或辅助功能权限）
   - 开机自启与启动台呼出方式：
     可在搜索栏右侧「… → 设置… → 启动台 / 通用」中开启静默开机自启、自定义全局呼出快捷键或隐形触发角。
   - 访达右键菜单（新建文档 / 复制路径）：
     在「设置 → 右键菜单」可随时开关总控，并点击一键跳转至「系统设置 → 通用 → 登录项与扩展 → 访达扩展」，
     勾选开启「PurePad 右键菜单」。
   - 截图、标注、文字识别（OCR）与前台贴图：
     在「设置 → 截图」可随时开关总控并自定义快捷键（默认 Option + A）。首次触发时按提示
     前往「系统设置 → 隐私与安全性 → 录屏与系统录音」勾选开启 PurePad。
EOF

    hdiutil create \
        -volname "$APP_NAME" \
        -srcfolder "$DMG_STAGING" \
        -ov \
        -format UDZO \
        -imagekey zlib-level=9 \
        "$DMG_PATH"

    # Verify DMG integrity
    hdiutil verify "$DMG_PATH" >/dev/null
    DMG_SIZE="$(du -sh "$DMG_PATH" | awk '{print $1}')"

    echo ""
    echo "✅ PurePad v${APP_VERSION} Release & DMG build succeeded!"
    echo "   App Bundle : $APP_BUNDLE ($APP_SIZE)"
    echo "   DMG Image  : $DMG_PATH ($DMG_SIZE)"
else
    echo ""
    echo "✅ PurePad v${APP_VERSION} Release app build succeeded! (DMG skipped)"
    echo "   App Bundle : $APP_BUNDLE ($APP_SIZE)"
fi

echo "   Main Arch  : $MAIN_ARCH"
echo "   Appex Arch : $EXT_ARCH"
echo "   Bundle IDs : com.purepad.app / $EXT_BUNDLE_ID"
echo "   Signature  : $SIGN_IDENTITY ($SIGN_IDENTITY_SOURCE)"
echo "   Min macOS  : 26.0+ (macOS 26 / 27 Native)"
