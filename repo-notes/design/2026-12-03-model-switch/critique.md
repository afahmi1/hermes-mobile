# Model switch (release 89 UI on main: -HMDemoDraft 1 -HMDemoSwitch 1, then Send), 2026-12-03

Job: know which model answers next, and approve a switch that costs money before it happens.

## Scores
Hierarchy 4 · Spacing and rhythm 4 · Typography 4 · Color and contrast 4 · Fit with system 5 · States 4 · Accessibility 4 · Copy 5

## The read
Right as built. The pending pick is one quiet metadata line with a clock above the composer ("DeepSeek V4 Flash after this reply"), the title keeps the committed model, and the confirmation is a native alert that states the cost in words ("About $0.63 to re-read 180,000 tokens once") with "Keep current" and "Use this model". At accessibility sizes the alert stacks its buttons and the line wraps.

## Not reviewed
The per-chat context breakdown is not on main yet (the release thread is still building it). Run this loop on it once it lands.

## Capture notes
-HMOpenChat did not open the chat on a second, freshly made simulator; open it by tapping the row (open_switch.sh). The push-notification permission prompt (new with the push relay) appears on first send: tap Allow once per simulator.
