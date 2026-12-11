#!/usr/bin/env bash
# Run every phone test on the attached iPhone, and keep the pictures it takes.
#
#     tool/iphone_ui_tests.sh                 # the owner's iPhone 6s
#     tool/iphone_ui_tests.sh <udid>          # any other attached iPhone
#
# Each test is one `flutter drive` run against a debug build of this app: the
# app starts with its own providers, its own store and its own mesh, and the
# test inside it moves through the real screens. The screenshots land in
# `screenshots/` on this PC, named after the test that took them.
#
# `iproxy` is not used: a phone attached by USB is reached directly over the
# usbmux socket, which `flutter` already speaks. `iproxy` is only for forwarding
# a device port to a host that cannot talk to the phone itself — for example a
# Linux machine driving an iPhone over the network — and this is neither.
#
# A debug build needs a development provisioning profile for this app's bundle
# id. If the profile refuses it, the build fails and this script stops with the
# build's own last lines; nothing below is run on a guess.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

UDID="${1:-d9be148c5044f445208a591d41ea2c427da44fbc}"
DRIVER="test_driver/integration_test.dart"
OUT="screenshots"

# Which build this run is, written into the binary the tests drive. A
# Codemagic build passes both (see codemagic.yaml); a local run falls back to
# the checkout it is running from, and the screens print that.
SHA="${NEXUS_BUILD_SHA:-}"
if [ -z "$SHA" ]; then
  SHA="$(git rev-parse --short HEAD 2>/dev/null || echo unknown)"
fi
DATE="${NEXUS_BUILD_DATE:-$(date -u +%Y-%m-%d)}"
echo "Build label: $SHA $DATE"

TESTS=(
  phone_talk_card_test
  phone_dream_card_test
  phone_first_run_test
  phone_home_cards_test
  phone_reminders_test
  phone_add_reminder_test
  phone_no_model_test
  phone_tabs_and_cards_test
  phone_settings_build_label_test
  phone_this_device_test
  phone_tool_switches_test
  phone_error_log_test
  phone_incognito_test
  phone_archive_test
  phone_dark_pages_test
)

# Every picture a full run must leave behind. A test that passes without its
# screenshot is not a run anybody can look at, so a missing file fails here.
SHOTS=(
  01-home-cards
  02-home-cards-bottom
  03-reminders-sheet-open
  04-reminders-sheet-closed
  05-reminder-draft-and-keyboard
  06-chat-no-model
  07-chat-no-model-settings
  08-home
  09-tab-devices
  09-tab-chat
  09-tab-settings
  10-card-files
  11-card-reminders
  12-card-actions
  13-card-voice
  14-card-screenshot
  15-card-chat
  16-card-talk
  17-talk-not-here
  18-talk-type-instead
  19-card-learn
  20-learn-sheet
  21-learn-next
  22-first-run
  23-first-run-reminder
  24-first-run-actions
  25-first-run-pair
  26-first-run-skipped
  27-this-iphone
  28-this-iphone-dark
  29-settings-build
  30-settings-build-dark
  31-tools-switches
  32-tools-off-home
  33-tools-switches-dark
  34-error-log
  35-error-log-dark
  36-incognito
  37-incognito-dark
  38-archive
  39-archive-dark
  40-dark-home
  41-dark-cards
  42-dark-reminders
  43-dark-talk
  44-dark-learn
  45-dark-actions
  46-dark-voice
  47-dark-devices
  48-dark-files
  49-dark-chat
  50-dark-first-run
)

echo "== iPhone $UDID =="
# One read of the list, then a match in the shell: `grep -q` closes the pipe as
# soon as it finds the line, and `flutter devices` then ends on a broken pipe.
devices="$(flutter devices 2>/dev/null)"
case "$devices" in
  *"$UDID"*) ;;
  *)
    echo "No device answers to $UDID."
    echo "Attach the phone by USB (unlock it, and tap Trust), or boot the simulator."
    echo "flutter devices says:"
    echo "$devices"
    exit 1
    ;;
esac

rm -rf "$OUT"
mkdir -p "$OUT"

flutter pub get || exit 1

for test in "${TESTS[@]}"; do
  echo
  echo "== $test =="
  log="/tmp/${test}.log"
  flutter drive \
    --driver="$DRIVER" \
    --target="integration_test/${test}.dart" \
    --dart-define=NEXUS_BUILD_SHA="$SHA" \
    --dart-define=NEXUS_BUILD_DATE="$DATE" \
    -d "$UDID" 2>&1 | tee "$log"
  status="${PIPESTATUS[0]}"
  if [ "$status" -ne 0 ]; then
    echo
    echo "STOPPED: $test did not pass on the phone (flutter drive exit $status)."
    echo "The last lines of $log:"
    tail -30 "$log"
    # The framework's own exception blocks, in full: the summary at the end of
    # a run says how many there were, never what they were, and the answer is
    # usually three lines above the failure it caused.
    echo
    echo "Every exception block the app reported:"
    grep -n -A 25 "EXCEPTION CAUGHT" "$log" || echo "  (none in the log)"
    exit "$status"
  fi
done

echo
echo "== screenshots =="
missing=0
for name in "${SHOTS[@]}"; do
  if [ -f "$OUT/$name.png" ]; then
    echo "  $OUT/$name.png"
  else
    echo "  MISSING $OUT/$name.png"
    missing=$((missing + 1))
  fi
done

if [ "$missing" -ne 0 ]; then
  echo
  echo "$missing screenshot(s) were not written. The test run is not proof."
  exit 1
fi

echo
echo "All ${#TESTS[@]} tests passed on the phone, and all ${#SHOTS[@]} screenshots are in $OUT/."
