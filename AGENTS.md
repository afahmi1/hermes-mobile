# Swift iteration

Use a booted iOS simulator and the signing configuration described in the project README. For a view-body edit, run `Tools/hotreload/launch "$UDID"` once, wait for “Watching”, edit under `App/Sources`, then run `Tools/hotreload/wait path/to/File.swift`. Exit 0 means the edited revision loaded. Check the visible result with `xcrun simctl io "$UDID" screenshot screen.png`. Exit 1 prints the compiler or loader failure. Exit 2 indicates a timeout or usage error.

- Hot reload layout, styling, method bodies and logic that runs on the next call. Relaunch for startup-only behavior. A successful reload changes the SwiftUI root identity. The app-level observable model survives, but navigation, sheets and view-local state may reset.
- Rebuild for stored properties, enum cases, signature or generic changes, macros, assets, package manifests and project settings. Use a normal build for final PR verification.
- For one model suite, run `HM_SWIFT_SUITE=Projects bash Tests/run-swift.sh`. For final verification run `bash Tests/run-swift.sh "$UDID"` to include the simulator suites. See [testing](docs/testing.md) for the normal simulator workflow.

See the [simulator workflow](docs/simulator-iteration.md) for previews, runtime logs, timings and dependency maintenance.
