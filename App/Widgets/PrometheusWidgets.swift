import AppIntents
import SwiftUI
import WidgetKit

@main
struct PrometheusWidgets: WidgetBundle {
    var body: some Widget {
        StatusWidget()
        AgentLiveActivity()
        StandbyLiveActivity()
        if #available(iOS 18.0, *) {
            NewChatControl()
        }
    }
}

/// Control Center, the Lock Screen and the Action Button: open Prometheus on a new chat.
@available(iOS 18.0, *)
struct NewChatControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "PrometheusNewChat") {
            ControlWidgetButton(action: NewChatIntent()) {
                Label("Ask Hermes", systemImage: "square.and.pencil")
            }
        }
        .displayName("Ask Hermes")
        .description("Open Prometheus on a new chat.")
    }
}
