#!/bin/zsh
# Builds SocialForge and installs it to ~/Applications/SocialForge.app.
# Build products live in ~/Library/Developer/SocialForge, outside the repo
# (and outside Dropbox or iCloud, which would try to sync them).
#
# Usage: ./build.sh            release build, install
#        ./build.sh --debug    debug build, install
#        ./build.sh --open     install, then quit the running copy and open the new one
set -euo pipefail
here=${0:A:h}
name="SocialForge"
scratch="$HOME/Library/Developer/$name/build"
config=release
[[ " $* " == *" --debug "* ]] && config=debug

# Sign with your Apple Development certificate when you have one (Xcode >
# Settings > Accounts). Otherwise sign ad hoc, which is fine for your own Mac.
identity="${SIGN_IDENTITY:-}"
if [[ -z "$identity" ]]; then
  identity=$(security find-identity -v -p codesigning 2>/dev/null | grep -m1 -o '"Apple Development: [^"]*"' | tr -d '"' || true)
fi
[[ -n "$identity" ]] || identity=-

swift build -c $config --package-path "$here" --scratch-path "$scratch"
bin="$scratch/$config/$name"
[[ -x "$bin" ]] || { echo "build failed"; exit 1; }
# swift build can report success while an edited file failed to compile. Catch that.
stale=$(find "$here/Sources" -name '*.swift' -newer "$bin" | head -1)
if [[ -n "$stale" ]]; then
  echo "build failed: binary is older than $stale"
  swift build -c $config --package-path "$here" --scratch-path "$scratch" 2>&1 | grep -E "error" | head -20
  exit 1
fi

app="$HOME/Applications/$name.app"
mkdir -p "$HOME/Applications"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin" "$app/Contents/MacOS/$name"
sed -e "s/__BUILD__/$(date +%Y%m%d%H%M)/" "$here/Info.plist.in" > "$app/Contents/Info.plist"
# The icon: Icon/AppIcon.icon -> Resources/Assets.car + AppIcon.icns, rebuilt when it changed.
if [[ -d "$here/Icon/AppIcon.icon" ]]; then
  car="$here/Resources/Assets.car"
  if [[ ! -f "$car" || -n "$(find "$here/Icon/AppIcon.icon" -newer "$car" | head -1)" ]]; then
    "$here/tools/make_icon.sh"
  fi
  cp -X "$car" "$here/Resources/AppIcon.icns" "$app/Contents/Resources/"
fi
# Bundled fonts (Instrument Serif, SIL Open Font License), registered at launch.
mkdir -p "$app/Contents/Resources/Fonts"
cp "$here/Fonts/"*.ttf "$here/Fonts/OFL.txt" "$app/Contents/Resources/Fonts/"
# Starter ComfyUI workflows (API format) for AI Studio › Workflow › Add Starter Workflows.
mkdir -p "$app/Contents/Resources/Workflows"
cp "$here/../../comfyui/workflows/api/"*.json "$app/Contents/Resources/Workflows/"
# No ComfyUI recipes ship: AI Studio › Recipes loads them from a URL or folder (Settings › ComfyUI).
rm -rf "$app/Contents/Resources/Recipes"
# The background publisher's launch agent (registered by the app with SMAppService).
mkdir -p "$app/Contents/Library/LaunchAgents"
cp "$here/LaunchAgents/"*.plist "$app/Contents/Library/LaunchAgents/"
xattr -cr "$app"

# Developer ID builds (releases) get the hardened runtime and a secure
# timestamp, which notarization requires.
sign=(codesign --force --sign "$identity")
if [[ "$identity" == Developer\ ID\ Application* ]]; then sign+=(--options runtime --timestamp); fi
"${sign[@]}" "$app" 2>&1 | grep -v "replacing existing signature" || true
echo "installed $app (signed: ${identity})"

if [[ " $* " == *" --open "* ]]; then
  osascript -e "quit app \"$name\"" 2>/dev/null || true
  sleep 0.5
  open "$app"
fi
