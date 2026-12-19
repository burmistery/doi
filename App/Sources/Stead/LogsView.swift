import SwiftUI
import SteadCore

struct LogsView: View {
    @EnvironmentObject private var controller: EngineController
    @Environment(\.dismiss) private var dismiss
    @State private var showPicker = false

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    Text(controller.viewedText.isEmpty ? loc("Логов пока нет") : controller.viewedText)
                        .font(.system(.caption2, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .id("bottom")
                }
                .background(Color(uiColor: .secondarySystemBackground))
                .onChange(of: controller.viewedText) { _, _ in
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
            .navigationTitle(loc(controller.viewedTitle))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Закрыть") { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        showPicker = true
                    } label: {
                        Image(systemName: "clock.arrow.circlepath")
                    }
                    Button {
                        controller.copyViewed()
                    } label: {
                        Label(controller.copied ? loc("Скопировано") : loc("Копировать"),
                              systemImage: controller.copied ? "checkmark" : "doc.on.doc")
                    }
                }
            }
            .confirmationDialog("Сессия логов", isPresented: $showPicker, titleVisibility: .visible) {
                Button("Текущий запуск") { controller.viewSession(nil) }
                ForEach(controller.sessions) { session in
                    Button(Self.title(for: session)) { controller.viewSession(session.url) }
                }
            } message: {
                Text("Старые запуски приложения сохраняются отдельными файлами")
            }
        }
    }

    private static func title(for session: SessionSummary) -> String {
        Self.formatter.string(from: session.startedAt)
    }

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "dd.MM HH:mm:ss"
        return formatter
    }()
}
