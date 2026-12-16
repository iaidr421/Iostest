#!/bin/bash
# =====================================================================
# WebDriverAgent 未签名 IPA 编译脚本
#
# 用途：为 iPhone 自动化生成 WebDriverAgent 安装包
# 环境：任意 macOS 13.5 或更高版本，已安装 Xcode
# 用法：在终端执行  bash compile-wda.sh
# 产出：~/wda-build/WebDriverAgent/WebDriverAgentRunner-unsigned.ipa
# =====================================================================

set -e

echo ""
echo "=========================================="
echo " WebDriverAgent 编译脚本"
echo "=========================================="
echo ""

echo "[1/6] 检查 Xcode"
if ! xcode-select -p >/dev/null 2>&1; then
    echo "错误：未检测到 Xcode。"
    echo "请先打开 App Store，搜索 Xcode，点击安装（约 10GB，需要等待较长时间）。"
    exit 1
fi
xcodebuild -version

echo ""
echo "[2/6] 接受 Xcode 许可协议"
sudo xcodebuild -license accept 2>/dev/null || true
xcodebuild -runFirstLaunch 2>/dev/null || true
echo "完成"

echo ""
echo "[3/6] 检查 Homebrew"
if ! command -v brew >/dev/null 2>&1; then
    echo "未检测到 Homebrew，正在安装（需要输入开机密码）..."
    /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
    if [ -d /opt/homebrew/bin ]; then
        eval "$(/opt/homebrew/bin/brew shellenv)"
    else
        eval "$(/usr/local/bin/brew shellenv)"
    fi
fi
brew --version | head -1

echo ""
echo "[4/6] 安装编译依赖 Carthage"
brew install carthage || true
echo "完成"

echo ""
echo "[5/6] 获取 WebDriverAgent 源码"
mkdir -p ~/wda-build
cd ~/wda-build
if [ -d WebDriverAgent ]; then
    echo "目录已存在，跳过下载"
else
    git clone --depth 1 https://github.com/appium/WebDriverAgent.git
fi
cd WebDriverAgent
bash ./Scripts/bootstrap.sh -d

echo ""
echo "[6/6] 编译并打包（无签名）"
xcodebuild build-for-testing \
    -project WebDriverAgent.xcodeproj \
    -scheme WebDriverAgentRunner \
    -sdk iphoneos \
    -configuration Debug \
    -derivedDataPath ./build \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY=""

rm -rf Payload
mkdir -p Payload
cp -R build/Build/Products/Debug-iphoneos/WebDriverAgentRunner-Runner.app Payload/
zip -qry WebDriverAgentRunner-unsigned.ipa Payload

echo ""
echo "=========================================="
echo " 编译完成"
echo "=========================================="
echo ""
echo "文件位置："
echo "$(pwd)/WebDriverAgentRunner-unsigned.ipa"
echo ""
echo "请把这个 .ipa 文件发送回去即可。"
echo ""
