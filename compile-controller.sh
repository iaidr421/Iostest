#!/bin/bash
# ============================================================
# 小红书控制器 App  一键编译脚本（在 Mac 上运行）
# 不依赖 Homebrew / xcodegen，只需要装了 Xcode
# 用法： bash compile-controller.sh
# ============================================================
set -e

APP_NAME="XhsController"
BUNDLE_ID="com.jiang.xhscontroller"
REPO_URL="https://github.com/iaidr421/Iostest.git"
WORK_DIR="$HOME/xhs-build"

echo "=========================================="
echo " 小红书控制器 App 编译"
echo "=========================================="

# ---------- 1. 检查 Xcode ----------
echo ""
echo "[1/5] 检查 Xcode ..."
if ! xcode-select -p >/dev/null 2>&1; then
    echo "错误：未找到 Xcode。请先从 App Store 安装 Xcode 并打开一次，再重新运行本脚本。"
    exit 1
fi
xcodebuild -version
SDK_PATH=$(xcrun --sdk iphoneos --show-sdk-path)
echo "SDK: $SDK_PATH"

# ---------- 2. 准备源码 ----------
echo ""
echo "[2/5] 准备源码 ..."
if [ -d "$WORK_DIR/.git" ]; then
    cd "$WORK_DIR"
    # 不加 || true：拉取或重置失败必须立刻中断，否则会用旧源码编出旧包
    git fetch origin main
    git reset --hard origin/main
else
    rm -rf "$WORK_DIR"
    git clone "$REPO_URL" "$WORK_DIR"
    cd "$WORK_DIR"
fi
echo "源码目录: $WORK_DIR"
echo "当前提交: $(git log --oneline -1)"
ls src/XhsController/Sources/*.swift

# ---------- 3. 编译 ----------
echo ""
echo "[3/5] 编译中（约 1-3 分钟）..."
APP_DIR="$WORK_DIR/build/$APP_NAME.app"
rm -rf "$WORK_DIR/build"
mkdir -p "$APP_DIR"

swiftc -parse-as-library \
    -sdk "$SDK_PATH" \
    -target arm64-apple-ios15.0 \
    -O \
    -o "$APP_DIR/$APP_NAME" \
    "$WORK_DIR"/src/XhsController/Sources/*.swift

echo "编译完成: $(du -h "$APP_DIR/$APP_NAME" | cut -f1)"

# ---------- 4. 生成 Info.plist ----------
echo ""
echo "[4/5] 生成 Info.plist ..."
cat > "$APP_DIR/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleExecutable</key>
    <string>XhsController</string>
    <key>CFBundleIdentifier</key>
    <string>com.jiang.xhscontroller</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>XhsController</string>
    <key>CFBundleDisplayName</key>
    <string>小红书控制器</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>MinimumOSVersion</key>
    <string>15.0</string>
    <key>UIDeviceFamily</key>
    <array>
        <integer>1</integer>
    </array>
    <key>UILaunchScreen</key>
    <dict/>
    <key>UIBackgroundModes</key>
    <array>
        <string>audio</string>
    </array>
    <key>UISupportedInterfaceOrientations</key>
    <array>
        <string>UIInterfaceOrientationPortrait</string>
    </array>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsArbitraryLoads</key>
        <true/>
    </dict>
    <key>LSRequiresIPhoneOS</key>
    <true/>
</dict>
</plist>
PLIST

# ---------- 5. 打包 IPA ----------
echo ""
echo "[5/5] 打包 IPA ..."
cd "$WORK_DIR"
rm -rf Payload "$APP_NAME-unsigned.ipa"
mkdir -p Payload
cp -R "$APP_DIR" Payload/
chmod +x "Payload/$APP_NAME.app/$APP_NAME"
zip -qry "$APP_NAME-unsigned.ipa" Payload

echo ""
echo "=========================================="
echo " 编译成功"
echo "=========================================="
echo " IPA 路径: $WORK_DIR/$APP_NAME-unsigned.ipa"
echo " 文件大小: $(du -h "$WORK_DIR/$APP_NAME-unsigned.ipa" | cut -f1)"
echo ""
echo " 下一步：把上面的 ipa 下载到本机，"
echo " 微信传到手机 -> 用 TrollStore 打开安装"
echo "=========================================="
