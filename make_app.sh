#!/bin/bash
# 构建 .app 包：swift build + 手打 bundle + ad-hoc 签名。
set -euo pipefail
cd "$(dirname "$0")"

CONFIG=${1:-release}
APPLIST="Resources/Info.plist"
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APPLIST")

# 版本号本来靠人手同步三处（Info.plist / git tag / cask）：这里先把前两个卡住。
# HEAD 正好打了 vX.Y.Z 标签时，plist 必须等于 X.Y.Z，否则打出的包名不副实。
TAG=$(git describe --tags --exact-match HEAD 2>/dev/null || true)
if [[ "$TAG" =~ ^v(.+)$ ]]; then
    if [ "${BASH_REMATCH[1]}" != "$VERSION" ]; then
        echo "error: git tag $TAG 与 Info.plist CFBundleShortVersionString ($VERSION) 不一致" >&2
        exit 1
    fi
    echo "==> 版本 $VERSION 与 tag $TAG 一致"
else
    echo "==> HEAD 没有 vX.Y.Z 标签，跳过 tag 一致性检查（plist ${VERSION}）"
fi

echo "==> swift build -c $CONFIG"
swift build -c "$CONFIG"

BIN=".build/$CONFIG/WindowBack"

echo "==> 自检（进程内断言，不需要辅助功能授权）"
"$BIN" --selftest
APP="dist/WindowBack.app"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/WindowBack"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp Resources/MenuBarIcon.png Resources/MenuBarIcon@2x.png "$APP/Contents/Resources/"
# 本地化：.lproj 必须原样进 bundle，否则 NSLocalizedString 回退成 key
cp -R Resources/en.lproj Resources/zh-Hans.lproj "$APP/Contents/Resources/"
printf 'APPL????' > "$APP/Contents/PkgInfo"

# ad-hoc 签名：TCC（辅助功能）授权与 cdhash 绑定，重签名后需要在系统设置里重新勾选。
codesign --force --sign - --identifier dev.dct74.windowback "$APP"

echo "==> $APP"
codesign -dv "$APP" 2>&1 | sed -n '1,6p'

# 发版要贴进 cask 的两个值：版本 + zip 的 sha256。
# 打 zip 不在本脚本里，所以只报告 dist/ 下已有的同名包（它才是 cask 校验的对象）。
BUILT_VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")
echo "==> CFBundleShortVersionString: $BUILT_VERSION"
ZIP="dist/WindowBack-$BUILT_VERSION.zip"
# 只有 zip 比刚打出来的 .app 新，它的 sha256 才代表这次构建；否则是上一次的旧包，别贴进 cask。
if [ -f "$ZIP" ] && [ ! "$APP" -nt "$ZIP" ]; then
    echo "==> sha256: $(shasum -a 256 "$ZIP" | awk '{print $1}')  ($ZIP)"
elif [ -f "$ZIP" ]; then
    echo "==> ⚠ $ZIP 比本次构建旧（是上一次的包），重新打包后再取 sha256：" >&2
    echo "    ditto -c -k --keepParent \"$APP\" \"$ZIP\" && shasum -a 256 \"$ZIP\"" >&2
else
    echo "==> 还没有 ${ZIP}（本脚本不打包 zip）；打包后取: shasum -a 256 $ZIP"
fi
