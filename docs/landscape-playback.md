# Landscape portrait pairing and slideshow transitions

## Build 87 control

The control used the 1.0.12 (87) player at `02ec1bc` with synthetic media after Home → Start your frame on a 13-inch landscape iPad Pro simulator. Both an upright portrait and a rotated Live still with motion off arrived intact. Automatic with Fill lost the top and bottom of each. The player only checked the next item, treated Live stills as standalone, filled the display for unmatched portraits and forced cover cropping even inside horizontal pairs.

UIKit reports display-oriented dimensions. Rotating those dimensions again would misclassify some photos. The Apple still request already uses aspect fit. Neither a cropped delivery nor a particular EXIF value was necessary to reproduce the crop. The original photo and its PhotoKit responses were unavailable.

Delaying delivery held the outgoing image. On arrival a swipe overrode Crossfade with a directional slide. With Fit selected a dark margin crossed the center in both directions. The control recording had 39 near-black center samples in 488 frames and no blends. This reproduced a moving black band. A whole-screen blank on the original device remains unconfirmed. Timed advances already selected Crossfade, but overlapping fades could lose their opaque backing too early.

## Black right pane in build 91

With a synthetic failed partner on the landscape iPad simulator, build 91 published one portrait. The settled frame still allocated only the left half to that photo and forced a neutral backdrop. The right half sampled black. The same geometry applied to an odd last portrait, a search that ran out of time, or a candidate whose decoded orientation made it ineligible. A delayed result alone normally leaves the outgoing slide visible. The screenshot cannot establish which condition occurred on December 10. No stuck transition or bad source pixels were needed to reproduce it.

## Current behavior

- Automatic, Portrait Pair and horizontal pairing on a landscape display give two portraits equal panes with the configured gap. Each scales uniformly to full height with centered side cropping when necessary. One portrait uses the full canvas, centered and fitted intact, with the configured backdrop. Explicit single, vertical and collage framing choices remain independent. No preference migration is required.
- Walk the stable cycle in order. Fill the first open portrait slot from later eligible stills, including Live Photos. Only published IDs count as seen. Intervening landscapes and videos keep their turns. History records the actual partner, so Back and Forward can replay a pair across refreshes and cycle changes.
- Prefer decoded display dimensions. Check possible partners against the current rendition before publication. If needed, probe catalog landscapes with small local aspect-fit images. This avoids downloading a library to find a rotated edit. Cloud-only edits with misleading dimensions may remain undiscovered until their own turn. Already cropped source pixels cannot be recovered.
- Stop starting further companion requests after four seconds in a pass. The final shuffle companion has a 12-second deadline. Other requests keep their normal timeout. An incomplete search can continue on the existing repair cadence. Failed items remain eligible. A repair can add the missing partner in place. Waiting for repair or optional caption data leaves navigation and the timer available. An exact historical pair waits behind the visible slide on transient failure. See [shuffle rollover](shuffle-validation.md) for end-of-cycle behavior.
- A horizontal drag moves the whole viewport, including both portrait tiles. The adjacent visit uses the same queue, history and decoder as playback. Until that visit is ready the current frame stays in place. A canceled drag resumes the existing timer without consuming a visit. A committed drag promotes the prepared visit, or waits for it. Reversing a pending step cancels it.
- Manual paging uses a directional slide even when Crossfade is selected. Reduce Motion uses a fade. Automatic playback and button navigation retain the configured transition.
- Reject stale callbacks and conflicting degraded thumbnails. Start an automatic fade when the incoming view mounts. Keep each backing surface until animation completion, including across overlapping timer steps. Live motion has the decoded still underneath. With motion disabled only the still renders.

## Regression checks

The landscape swipe UI test starts the regular slideshow with a synthetic provider. A rotated 9:16 Live still and a 3:4 portrait straddle two landscapes in the queue. Four colored bands identify each source edge. The test checks the independently calculated bounds, the moving boundary during delayed forward and reverse slides, cancellation, the restored pair, both landscapes and the centered final 9:16 portrait. A failed-partner test checks the centered fallback and both recovered photos. A delayed-partner autoplay test samples the outgoing photo, blend and both incoming colors. The normal-speed test drags both ways on both sides of the pair. The automatic Crossfade test separately checks for blended pixels. Screen recordings can omit display refreshes.

Run the cached reversal, failure, timer overlap, preview, navigation and overlay tests alongside it. Model coverage includes longer gaps, video, rotation, restart, edits, missing dimensions, cancellation and complete cycles. Physical iCloud timing and native Live motion still require device verification.
