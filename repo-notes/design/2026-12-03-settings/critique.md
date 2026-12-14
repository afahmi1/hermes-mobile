# Settings and Appearance (-HMTab 4, -HMSettingsScroll accent / thinking), 2026-12-03

Job: change how the app looks and behaves, and see which Mac this phone talks to.

## Scores (before)
Hierarchy 4 · Spacing and rhythm 4 · Typography 4 · Color and contrast 4 · Fit with system 4 · States 3 · Accessibility 3 · Copy 4

## The read
Settings is right. Grouped rows, mono section labels, the theme cards and mode tiles preview what they set, the accent swatches are labeled, and Appearance stacks cleanly at accessibility sizes. The links at the top (What's new, Privacy Policy, Help) were placed first on purpose for App Review (build 64), so the order stays. Two real defects: the gateway card's state lived only in a dot's color (no words, nothing for VoiceOver, raw orange), and at large text its line broke as "Hermes / 0.11.2" with the dot floating. The Black / Ash segmented picker had no visible label, so in Light it is unclear what it sets.

## Keep
Everything structural: section order, theme cards, mode tiles, accent grid, sprites grid, Hermes rows, Sign Out and version footer.

## Change (fixes, no taste question)
- Gateway card: words when not answering ("Not responding", "Checking"), VoiceOver state, caution token, dot inline with the text and scaled, Mac tile steps aside at accessibility sizes.
- "Dark canvas" label over the Black / Ash picker.

## Variants
None. The critique found fixes, not a stance to choose between. Adding variants here would be decoration.

## Note for the release thread
Its new "Model switching" row goes in the Hermes section; nothing here touches that section or the top of SettingsView's properties. The gateway card moved into a small private view at the end of the file (GatewayCardLabel).
