import SwiftUI
import WidgetKit

private struct LaunchEntry: TimelineEntry {
    let date: Date
}

private struct LaunchProvider: TimelineProvider {
    func placeholder(in context: Context) -> LaunchEntry {
        LaunchEntry(date: .now)
    }

    func getSnapshot(in context: Context, completion: @escaping (LaunchEntry) -> Void) {
        completion(placeholder(in: context))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<LaunchEntry>) -> Void) {
        completion(Timeline(entries: [placeholder(in: context)], policy: .never))
    }
}

private struct ComplicationView: View {
    @Environment(\.widgetFamily) private var family

    var body: some View {
        Group {
            switch family {
            case .accessoryCircular:
                ZStack {
                    AccessoryWidgetBackground()
                    VStack(spacing: 1) {
                        icon.font(.system(size: 16, weight: .semibold))
                        Text("Paseo")
                            .font(.system(size: 9, weight: .semibold))
                            .lineLimit(1)
                    }
                }
            case .accessoryCorner:
                icon
                    .font(.system(size: 19, weight: .semibold))
                    .widgetLabel("Paseo")
            case .accessoryRectangular:
                HStack(spacing: 6) {
                    icon.font(.headline)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Paseo").font(.headline)
                        Text("点击查看 Agent").font(.caption)
                    }
                    .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            default:
                Label("Paseo", systemImage: "terminal")
            }
        }
        .containerBackground(.fill.tertiary, for: .widget)
    }

    private var icon: some View {
        Image(systemName: "terminal")
            .widgetAccentable()
            .accessibilityHidden(true)
    }
}

@main
struct PaseoWatchWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "PaseoWatchLauncher", provider: LaunchProvider()) { _ in
            ComplicationView()
        }
        .configurationDisplayName("Paseo")
        .description("快速打开 Paseo 查看和审批 Agent。")
        .supportedFamilies([.accessoryCircular, .accessoryCorner, .accessoryInline, .accessoryRectangular])
    }
}
