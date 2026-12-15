import SwiftUI
import SteadCore

struct ContentView: View {
    @EnvironmentObject private var controller: EngineController
    @State private var showLogs = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 28) {
                Spacer()
                indicator
                VStack(spacing: 8) {
                    Text(controller.status.title)
                        .font(.title2.weight(.semibold))
                        .multilineTextAlignment(.center)
                    if !controller.status.detail.isEmpty {
                        Text(controller.status.detail)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    if let seconds = controller.readySeconds, controller.status.isReady {
                        Text(String(format: "%.1f с до готовности Docker", seconds))
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
                Spacer()
                VStack(spacing: 12) {
                    Button {
                        showLogs = true
                    } label: {
                        Label("Логи", systemImage: "doc.text.magnifyingglass")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)

                    Button(role: .destructive) {
                        controller.resetGolden()
                    } label: {
                        Label("Сбросить золотой снапшот", systemImage: "arrow.counterclockwise")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(controller.busy)
                }
            }
            .padding(24)
            .navigationTitle("Stead")
            .sheet(isPresented: $showLogs) {
                LogsView()
                    .environmentObject(controller)
            }
        }
    }

    private var indicator: some View {
        ZStack {
            Circle()
                .stroke(indicatorColor.opacity(0.25), lineWidth: 14)
                .frame(width: 132, height: 132)
            Circle()
                .fill(indicatorColor)
                .frame(width: 72, height: 72)
            if controller.status.isBusy {
                ProgressView()
                    .progressViewStyle(.circular)
                    .tint(.black)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: controller.status.indicator)
    }

    private var indicatorColor: Color {
        switch controller.status.indicator {
        case .idle: return .gray
        case .busy: return .orange
        case .ready: return .green
        case .failed: return .red
        }
    }
}
