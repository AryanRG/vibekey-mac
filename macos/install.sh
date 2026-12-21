#!/bin/zsh
set -euo pipefail

# Reversible local installer for Vibe Key (Hammerspoon).
# - Preserves private/guard-backup/ untouched.
# - Leaves ~/.hammerspoon/init.lua untouched (must already load vibekey).
# - Compiles strictly read-only vk-status and packages on-device VibeKeySpeech.app.
# - Reloads ONLY vibeKeyGuard via hs IPC (never calls hs.reload()).

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
HS_DIR="$HOME/.hammerspoon"
VK_DIR="$HS_DIR/vibekey"
BIN_DIR="$VK_DIR/bin"
BACKUP_DIR="$REPO_DIR/private/guard-backup"

if [[ ! -f "$HS_DIR/init.lua" ]]; then
  echo "ERROR: $HS_DIR/init.lua not found; refusing to create a new login/config setup." >&2
  exit 1
fi

if [[ ! -f "$BACKUP_DIR/vibekey.lua.pre-upgrade" && -f "$HS_DIR/vibekey.lua" ]]; then
  mkdir -p "$BACKUP_DIR"
  cp -p "$HS_DIR/vibekey.lua" "$BACKUP_DIR/vibekey.lua.pre-upgrade"
  echo "Saved one-time backup: $BACKUP_DIR/vibekey.lua.pre-upgrade"
fi

mkdir -p "$VK_DIR" "$BIN_DIR"

echo "Compiling read-only vk-status helper..."
swiftc -O "$SCRIPT_DIR/vk-status.swift" -o "$BIN_DIR/vk-status.tmp"
mv -f "$BIN_DIR/vk-status.tmp" "$BIN_DIR/vk-status"
chmod 755 "$BIN_DIR/vk-status"

echo "Building signed VibeKeySpeech.app bundle..."
APP_DIR="$BIN_DIR/VibeKeySpeech.app"
TMP_APP="$BIN_DIR/VibeKeySpeech.app.tmp"
OLD_APP="$BIN_DIR/VibeKeySpeech.app.old"

cleanup_tmp() {
  rm -rf "$TMP_APP"
}
trap cleanup_tmp EXIT

rm -rf "$TMP_APP" "$OLD_APP"
mkdir -p "$TMP_APP/Contents/MacOS"

swiftc -O "$SCRIPT_DIR/vk-speech.swift" -o "$TMP_APP/Contents/MacOS/vk-speech"
chmod 755 "$TMP_APP/Contents/MacOS/vk-speech"

cat > "$TMP_APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key>
  <string>local.vibekey.speech</string>
  <key>CFBundleExecutable</key>
  <string>vk-speech</string>
  <key>CFBundleName</key>
  <string>VibeKey Speech</string>
  <key>CFBundleDisplayName</key>
  <string>VibeKey Speech</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSMicrophoneUsageDescription</key>
  <string>Vibe Key uses only the AU05 USB microphone to transcribe spoken thread names and Cite comments on this Mac.</string>
  <key>NSSpeechRecognitionUsageDescription</key>
  <string>Vibe Key uses on-device Apple Speech recognition to transcribe spoken thread names and Cite comments locally without uploading audio.</string>
</dict>
</plist>
EOF

plutil -lint "$TMP_APP/Contents/Info.plist"
codesign --force --sign - --identifier local.vibekey.speech "$TMP_APP"

if [[ -e "$APP_DIR" ]]; then
  mv "$APP_DIR" "$OLD_APP"
fi

if ! mv "$TMP_APP" "$APP_DIR"; then
  if [[ -e "$OLD_APP" && ! -e "$APP_DIR" ]]; then
    mv "$OLD_APP" "$APP_DIR"
  fi
  rm -rf "$TMP_APP"
  echo "ERROR: Failed to swap $TMP_APP into $APP_DIR; restored previous bundle." >&2
  exit 1
fi

rm -rf "$OLD_APP"
rm -f "$BIN_DIR/vk-speech" "$BIN_DIR/vk-speech.tmp"
trap - EXIT

echo "Installing Lua modules into $HS_DIR..."
cp -p "$SCRIPT_DIR/vibekey.lua" "$HS_DIR/vibekey.lua"
for f in "$SCRIPT_DIR"/vibekey/*.lua; do
  cp -p "$f" "$VK_DIR/$(basename "$f")"
done

echo "Reloading only vibeKeyGuard (no hs.reload(), skipped if recording)..."
hs -c '
if vibeKeyGuard and vibeKeyGuard.selfCheck then
  local ok, sc = pcall(vibeKeyGuard.selfCheck)
  if ok and type(sc) == "table" and (sc.voicePhase == "recording" or sc.voicePhase == "checking" or sc.voiceTargetOpen == true) then
    print("ABORT_RELOAD: VibeKey voice is active (" .. tostring(sc.voicePhase) .. "); files copied, skipping live reload.")
    return
  end
end
if vibeKeyGuard and vibeKeyGuard.stop then vibeKeyGuard.stop() end
for k in pairs(package.loaded) do
  if k == "vibekey" or k:sub(1, 8) == "vibekey." then
    package.loaded[k] = nil
  end
end
vibeKeyGuard = require("vibekey")
vibeKeyGuard.start()
print("Installed & started VibeKey:", hs.json.encode(vibeKeyGuard.selfCheck and vibeKeyGuard.selfCheck() or { ok = true }))
'
echo "Done."
