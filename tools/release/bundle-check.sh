# Sourced by install-device.sh and testflight.sh, which define `fail`. Not executable on its own.
# The three products of a build and the identity each must carry. scripts/check-appstore-readiness.sh --archive checks
# the same three in the candidate archive.
watch_app_path="Watch/TrackexWatch.app"
widget_path="$watch_app_path/PlugIns/TrackexWatchWidget.appex"

# plist_value <file> <key>
plist_value() { plutil -extract "$2" raw -o - "$1" 2>/dev/null || true; }

# check_bundle <bundle dir> <bundle id> <build> <commit>: the bundle carries this identity.
check_bundle() {
  local info="$1/Info.plist" got
  [ -f "$info" ] || fail "missing $info"
  got="$(plist_value "$info" CFBundleIdentifier)"
  [ "$got" = "$2" ] || fail "$1: bundle ID is '$got', expected '$2'"
  got="$(plist_value "$info" CFBundleVersion)"
  [ "$got" = "$3" ] || fail "$1: build number is '$got', expected '$3'"
  got="$(plist_value "$info" TrackexCommit)"
  [ "$got" = "$4" ] || fail "$1: TrackexCommit is '$got', expected '$4'"
}

# check_products <Trackex.app> <iPhone bundle id> <Watch bundle id> <widget bundle id> <build> <commit>: the iPhone app,
# the Watch app inside it and the widget inside that all carry this build.
check_products() {
  check_bundle "$1" "$2" "$5" "$6"
  check_bundle "$1/$watch_app_path" "$3" "$5" "$6"
  check_bundle "$1/$widget_path" "$4" "$5" "$6"
}
