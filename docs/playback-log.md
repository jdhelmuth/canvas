# Playback log

In the slideshow, open **Photo details and playback log → Playback log** and enable **Record playback**. Dismiss the sheet and leave the slideshow running normally. Reopen the log to compare the number of readable items before filters, the eligible count by source, and the source album’s count. Use **Share playback log** to export only the diagnostic report if you want help checking it.

- The coverage count measures what was logged after a frame settled in the player, not what was queued or cached. Paired and grid tiles count individually. A fast swipe that interrupts a transition may never settle.
- History replays are recorded separately and are not counted as shuffle repeats. A higher-quality version of the same visible tiles does not count again. Layout changes can show an extra tile in the same frame.
- Compare a full cycle, not just the remainder of the cycle active when recording started. The log distinguishes the player queue's pending count from media observed since logging started. A changing selection can change the denominator. A lower eligible count points to source access, import, filters, or duplicate membership rather than a playback repeat by itself.
- The opt-in log is local, excluded from device backup, and keeps roughly the latest 6,000 settled frames. Export contains timestamps and randomly keyed media labels, not original asset IDs, file names, location metadata, photos, or the key. Turning off recording retains the log; clearing the log does not affect the album or shuffle state.
