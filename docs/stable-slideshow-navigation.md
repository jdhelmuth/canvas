# Stable slideshow navigation

Based on the verified TestFlight 1.0.11 (84) source, `5d5f36f`. The reported iPad's installed build has not been confirmed.

## Defects identified

- An ordinary library refresh reset the entire navigation route, even when it retained the visible frame. Returning forward after Back could therefore jump to the next unseen shuffle item.
- Back beyond the first recorded frame appended a destination at the end of history instead of extending the beginning. Forward did not undo that movement.
- Shuffle history was recorded only after asynchronous overlay metadata finished, leaving a visible slide temporarily absent from the route.
- Failed historical downloads fell through to different queue items and reset history. Rapid reversal of an unpublished new destination could also skip the still-visible frame.
- The 64-entry cap discarded earlier cycle history and made older backward movement guess from a queue snapshot.

## Changes

Preserve the session route through library refreshes, pruning only removed destinations. Record frames at publication, retain the whole session route, share queue storage across identical history snapshots, and prepend backward boundary visits. Coalesce repeated forward input while a new destination loads; reversing cancels that outstanding step. Historical downloads retry their exact destination while retaining the current visible frame. A separate current media catalog ensures additions remain eligible after replaying older queue snapshots. Generation checks reject stale asynchronous results.

The durable shuffle cycle, selected albums, settings format, portrait grouping, album recovery, timer duration, and user-configured repeat/shuffle-each-loop choices are retained. No release version has been incremented.

## Validation

- The original build-84 playback implementation fails four of the first five native regression cases (ten assertions): refresh/forward replay, backward session boundary, rapid reversal of an unpublished destination, and failed historical downloads.
- All fifteen new native regressions and 51 existing playback/shuffle/portrait/state checks pass after preserving the existing paused-rotation recovery behavior.
- The fresh-start regression begins with an empty cycle store, captures all 24 shuffled IDs at initialization, changes provider enumeration order repeatedly, and verifies that both timer and gestures follow that same unvisited sequence. Existing saved cycles continue from their durable progress; completed loops retain the user's repeat/shuffle-each-loop preference.
- A real UI regression selects two included albums, taps Start, revisits the same first and second photos three times, backgrounds/foregrounds the app, and verifies the same forward photo again. It exposed cropped decorative album thumbnails intercepting Start taps; disabling hit testing on those previews fixes the issue without a layout change.
- A 1,301-photo storage regression verifies that a full cycle retains one shared queue array while preserving every route position and distinct next-cycle order.
- A combined synthetic album regression goes Back from a portrait pair, adds one or three photos with reordered enumeration, then verifies the exact same Forward pair, retained frame and coverage, unchanged unvisited order, and every addition before cycle completion.
- Host-side Swift execution also proves the former 64-entry cutoff: baseline retains only 63 backward destinations out of 79; the patch retains all 79.
- The full native aggregate and unsigned Release build are recorded in the local task evidence directory. No physical iPad or iCloud validation is implied by simulator tests.

John explicitly approved one replacement Canvas-only iPad simulator. Tests use only `8AE7F6F0-092D-4DB4-9E10-E3C49DD1E5AD` (iPad Pro 13-inch M5, iOS 27.2), with the repository's continuous SpringBoard/display health monitor. ClimateIQ simulators and all physical devices are untouched.

The patch is local only. App Store review remains on hold; no TestFlight upload, public source push, or physical-device operation is authorized by this change.
