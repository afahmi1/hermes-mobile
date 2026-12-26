#if canImport(ActivityKit) && os(iOS)
import ActivityKit

/// The Live Activities for a running turn and for the wake phrase. The data is plain Codable (AgentSurfaces.swift); this file
/// adds the ActivityKit conformance for the app and the widget extension.
extension AgentActivityAttributes: ActivityAttributes {}
extension StandbyActivityAttributes: ActivityAttributes {}
#endif
