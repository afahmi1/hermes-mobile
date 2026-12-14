#if canImport(ActivityKit) && os(iOS)
import ActivityKit

/// The Live Activity for a running turn. The data is plain Codable (AgentSurfaces.swift); this file adds the
/// ActivityKit conformance for the app and the widget extension.
extension AgentActivityAttributes: ActivityAttributes {}
#endif
