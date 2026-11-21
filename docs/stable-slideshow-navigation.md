# Stable slideshow navigation

Based on the verified TestFlight 1.0.11 (84) source, `5d5f36f`. The reported iPad's installed build has not been confirmed.

## Defects identified

- An ordinary library refresh reset the entire navigation route, even when it retained the visible frame. Returning forward after Back could therefore jump to the next unseen shuffle item.
- Back beyond the first recorded frame appended a destination at the end of history instead of extending the beginning. Forward did not undo that movement.
- Shuffle history was recorded only after asynchronous overlay metadata finished, leaving a visible slide temporarily absent from the route.
- Failed historical downloads fell through to different queue items and reset history. Rapid reversal of an unpublished new destination could also skip the still-visible frame.
- The 64-entry cap discarded earlier cycle history and made older backward movement guess from a queue snapshot.

## Changes

Preserve the session route through library refreshes, pruning only removed destinations. Record frames at publication, retain the whole session route, and prepend backward boundary visits. Coalesce repeated forward input while a new destination loads; reversing cancels that outstanding step. Historical downloads retry their exact destination while retaining the current visible frame. A separate current media catalog ensures additions remain eligible after replaying older queue snapshots. Generation checks reject stale asynchronous results.

The durable shuffle cycle, selected albums, settings format, portrait grouping, album recovery, timer duration, and user-configured repeat/shuffle-each-loop choices are retained. No release version has been incremented.

## Validation status

- Twelve new native regressions cover refresh/addition/removal, sequential and rapid reversal, backward boundaries, multiple cycles beyond 64 frames, delayed metadata, historical download retry, foreground playback gating, timer/settings changes, non-repeating boundaries, and portrait pairs.
- Baseline and corrected iOS simulator test bundles compile. Native XCTest execution is pending an authorized dedicated Canvas simulator: the previous Canvas device is absent, and the available devices belong to ClimateIQ.
- A host-side Swift regression executes the actual history structs from baseline and patch: baseline retains only 63 backward destinations out of 79; the patch retains all 79. This is evidence for the history-cap defect, not end-to-end playback proof.
- All 30 existing tooling tests pass. Full native aggregate and physical iPad verification are not yet completed for this patch.

The patch is local only. App Store review remains on hold; no TestFlight upload, public source push, or physical-device operation is authorized by this change.
