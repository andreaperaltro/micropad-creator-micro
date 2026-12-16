#!/bin/bash
# Shows a test macOS notification (from Script Editor), to check that MicroPad sees banners.
osascript -e 'display notification "Test from MicroPad" with title "MicroPad test"'
echo "Done: a notification should appear in the top-right corner. You can close this window."
