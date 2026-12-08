# Landscape portrait framing and swipe playback

The control used the 1.0.12 (87) player at `02ec1bc`. The simulator fixture replaces the media provider after Home → Start your frame. It supplies a rotated Live still with motion off, a landscape, and an upright portrait. Both portraits have yellow and green edge bands, a cyan center and deliberately landscape catalog dimensions. The landscape has a magenta center. No Photos album is required.

## What the controls distinguish

- With Automatic and Fill, both complete portrait inputs lost both edge bands. UIKit already reports display-oriented dimensions. Rotating those dimensions again or trusting the catalog over the current rendition would misclassify valid edits. The player applied Fill to the entire landscape viewport when no pair was available. Live stills always have a solo viewport.
- The Apple still request uses aspect fit and a square size bound. The reproduction supplied intact pixels directly, so neither a cropped PhotoKit response nor a specific EXIF value is necessary. An already cropped final image cannot be reconstructed from a screenshot or thumbnail. The original asset and actual PhotoKit deliveries remain unknown.
- A delayed destination left the prior image visible. On delivery the swipe selected a directional slide even with Crossfade selected. A fitted portrait's dark margins can therefore travel across the subject. The timer already selected Crossfade. Testing overlapping fades also showed why replacing the backing image before a fade finishes can dim a frame.

## Playback rules

Fit a solo portrait in a landscape pairing layout. Resolve this using the displayed rendition, including the Live still before reducing its layout to one tile. Preserve explicit One Photo framing, full-bleed horizontal pairs, ordinary landscape framing and capture-date placement.

A conflicting transient preview waits behind the visible frame. Final deliveries decide the current aspect. Close the preview callback window when that request returns, even if companion work continues in the same navigation generation.

Use a stable view identity for each visit. Start the animation when the new surface mounts. During overlapping fades, completion removes only older surfaces behind that visit. An HQ upgrade keeps the same identity. Animated Live Photos have their decoded still underneath while the independent motion request is pending or fails.

## Regression coverage

Run the landscape swipe and cached reversal tests in `CanvasUITests` on the dedicated iPad, along with the existing timer, overlap, preview and recovery tests. The landscape test checks both bands, holds each destination, and samples below the labels in displayed screenshot coordinates. Blue must stay bright through both directions and intermediate red/green values must demonstrate a blend. Legitimate dark portrait margins are outside that sample. The playback tests also cover contradictory thumbnails, late callbacks during pairing, cache hits, rapid reversal and route identity.

These are synthetic delivery and rendering checks. They do not exercise physical-device iCloud timing or native Live motion delivery.

## Recorded comparison

On the 13-inch iPad Pro simulator running iPadOS 27.2, the build 87 Fill control cropped both portraits. A separate build 87 Fit control exposed the moving black margin in both swipe directions. In its recording, 39 of 488 frames had a near-black center sample and none showed a blend. This reproduced a moving black band, without establishing a whole-screen blank on the reported device.

With the fix and Fill selected, both edge markers were visible and the center stayed bright through all 489 recorded frames, including 140 blends. The sample was centered horizontally at 62% of display height, below the fixture text. Near-black means every channel below 25 out of 255. A blend has red and green between 38 and 217 and blue above 235. Minimum blue was 252. These counts describe captured video frames, which can omit display refreshes.

The local runs used a temporary simulator bundle identifier so the existing Canvas installation and its settings were left alone. The release project identifiers and build number are unchanged.
