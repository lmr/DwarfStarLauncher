import SwiftUI

struct TrayTitleLabel: View {
    @Environment(ServerManager.self) private var serverManager

    var body: some View {
        Label(statusTitle(), systemImage: "circle.fill")
            .symbolRenderingMode(.palette)
            .foregroundStyle(colorForStatus(serverManager.status))
    }

    func statusTitle() -> String {
        switch serverManager.status {
        case .starting: return "Starting"
        case .running:  return "Running"
        case .stopped:  return "Stopped"
        case .error:    return "Error"
        }
    }

    private func colorForStatus(_ status: ServerStatus) -> Color {
        switch status {
        case .starting: return .yellow
        case .running: return .green
        case .stopped: return .secondary
        case .error: return .red
        }
    }
}
