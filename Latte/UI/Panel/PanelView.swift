import SwiftUI

/// Alto máximo disponible para el panel (lo fija la barra de menús según la pantalla).
@Observable
final class PanelLayout {
    var maxHeight: CGFloat = 900
}

/// Panel que se despliega desde la barra de menús.
struct PanelView: View {
    @Environment(WakeController.self) private var wake
    @Environment(Preferences.self) private var preferences
    @Environment(PanelLayout.self) private var layout
    var openSettings: () -> Void

    @State private var contentHeight: CGFloat = 560

    var body: some View {
        // En pantallas bajas el contenido se desplaza en lugar de cortarse.
        ScrollView {
            content
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { contentHeight = $0 }
        }
        .scrollDisabled(contentHeight <= layout.maxHeight)
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: 344, height: min(contentHeight, layout.maxHeight))
        .glassEffect(.regular, in: .rect(cornerRadius: 26))
    }

    private var content: some View {
        VStack(spacing: 16) {
            header

            VStack(spacing: 10) {
                PowerDial()
                SessionDetail()
            }

            ModePicker()

            DurationGrid()

            if wake.mode == .screenSaver {
                OLEDCard()
                    .transition(.move(edge: .top).combined(with: .opacity))
            }

            Banners()

            footer
        }
        .padding(18)
        .animation(.spring(duration: 0.35), value: wake.mode)
        .animation(.spring(duration: 0.35), value: wake.isActive)
    }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: "Latte")
                    .font(.headline)
                HStack(spacing: 5) {
                    Circle()
                        .fill(wake.isActive ? AnyShapeStyle(wake.mode.tint) : AnyShapeStyle(.tertiary))
                        .frame(width: 7, height: 7)
                    Text(statusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .contentTransition(.opacity)
                }
            }

            Spacer()

            HStack(spacing: 6) {
                Button(action: openSettings) {
                    Image(systemName: "gearshape.fill")
                }
                .help("Latte settings")
                .accessibilityLabel("Settings")

                Button { NSApp.terminate(nil) } label: {
                    Image(systemName: "power")
                }
                .help("Quit Latte")
                .accessibilityLabel("Quit")
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .controlSize(.regular)
        }
    }

    private var statusText: String {
        if wake.isActive {
            return wake.mode == .display ? String(localized: "Awake · display on") : String(localized: "Awake · OLED mode")
        }
        return wake.pausedForBattery ? String(localized: "Paused for low battery") : String(localized: "Your Mac can sleep")
    }

    @ViewBuilder private var footer: some View {
        if let hotKey = preferences.hotKey {
            HStack(spacing: 6) {
                Image(systemName: "command")
                Text("\(hotKey.display) to turn on or off from any app")
            }
            .font(.caption)
            .foregroundStyle(.tertiary)
            .frame(maxWidth: .infinity)
        }
    }
}

/// Línea bajo el dial: hasta cuándo dura la sesión y botón para alargarla.
private struct SessionDetail: View {
    @Environment(WakeController.self) private var wake

    var body: some View {
        Group {
            if let session = wake.session {
                if let end = session.end {
                    HStack(spacing: 10) {
                        Label("Until \(end.formatted(date: .omitted, time: .shortened))", systemImage: "clock")
                            .foregroundStyle(.secondary)
                        Button("+15 min") { wake.extend(minutes: 15) }
                            .buttonStyle(.glass)
                            .controlSize(.small)
                    }
                } else {
                    Label("No time limit", systemImage: "infinity")
                        .foregroundStyle(.secondary)
                }
            } else if wake.isClaudeHolding, let hold = wake.claudeHold, let end = hold.graceEnd {
                HStack(spacing: 10) {
                    Group {
                        if !wake.preferences.claudeWatch {
                            // Detección apagada: no sabemos si Claude ha terminado.
                            Label("Claude detection off · until \(end.formatted(date: .omitted, time: .shortened))", systemImage: "sparkle")
                        } else if hold.sawWork {
                            Label("Claude finished · until \(end.formatted(date: .omitted, time: .shortened))", systemImage: "sparkle")
                        } else {
                            Label("Waiting for Claude · until \(end.formatted(date: .omitted, time: .shortened))", systemImage: "sparkle")
                        }
                    }
                        .foregroundStyle(.secondary)
                    Button("+15 min") { wake.extend(minutes: 15) }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                }
            } else if wake.isClaudeHolding {
                Label("While Claude works, then \(Preferences.claudeGraceMinutes) min more", systemImage: "sparkle")
                    .foregroundStyle(.secondary)
            } else if wake.isAutomatic {
                Label(automaticText, systemImage: "app.badge.checkmark")
                    .foregroundStyle(.secondary)
            } else {
                Text("Click the cup to keep your Mac awake")
                    .foregroundStyle(.tertiary)
            }
        }
        .font(.callout)
        .lineLimit(1)
        .frame(height: 24)
    }

    /// Concuerda con el número de apps: «Mientras Keynote siga abierta», «Mientras Keynote y Zoom sigan abiertas».
    private var automaticText: String {
        let names = wake.automaticApps.map(\.name)
        let list = names.formatted(.list(type: .and))
        return names.count == 1
            ? String(localized: "While \(list) is open")
            : String(localized: "While \(list) are open")
    }
}
