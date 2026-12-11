import ActivityKit
import SwiftUI
import WidgetKit

@main
struct UploadActivityBundle: WidgetBundle {
    var body: some Widget {
        UploadLiveActivity()
    }
}

/// A file on its way: the Lock Screen banner and the Dynamic Island.
struct UploadLiveActivity: Widget {

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: UploadAttributes.self) { context in
            LockScreenUpload(context: context)
                .activitySystemActionForegroundColor(Tint.island)
        } dynamicIsland: { context in
            let state = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Badge(done: state.done, size: 36)
                        .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Percent(state: state, isStale: context.isStale)
                        .font(.title3.weight(.semibold))
                        .padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(context.attributes.name)
                            .font(.headline)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Subtitle(context: context)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    ProgressView(value: state.fraction)
                        .tint(state.done ? Tint.done : Tint.island)
                        .padding(.horizontal, 4)
                        .padding(.top, 6)
                }
            } compactLeading: {
                Image(systemName: state.done ? "checkmark" : "arrow.up")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(state.done ? Tint.done : Tint.island)
            } compactTrailing: {
                Percent(state: state, isStale: context.isStale)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(state.done ? Tint.done : Tint.island)
            } minimal: {
                Gauge(value: state.fraction) {
                    EmptyView()
                } currentValueLabel: {
                    Image(systemName: state.done ? "checkmark" : "arrow.up")
                        .font(.system(size: 9, weight: .bold))
                }
                .gaugeStyle(.accessoryCircularCapacity)
                .tint(state.done ? Tint.done : Tint.island)
            }
            .keylineTint(Tint.island)
        }
    }
}

private enum Tint {
    /// The app's accent as it looks on black.
    static let island = Color(red: 0x7A / 255, green: 0xAC / 255, blue: 0xF6 / 255)
    static let done = Color(red: 0x5C / 255, green: 0xCB / 255, blue: 0x88 / 255)
    /// The app's accent in light mode.
    static let lockLight = Color(red: 0x30 / 255, green: 0x67 / 255, blue: 0xB8 / 255)
    static let doneLight = Color(red: 0x2E / 255, green: 0x9A / 255, blue: 0x57 / 255)
}

private struct LockScreenUpload: View {

    let context: ActivityViewContext<UploadAttributes>
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let state = context.state
        let accent = state.done ? (scheme == .dark ? Tint.done : Tint.doneLight) : (scheme == .dark ? Tint.island : Tint.lockLight)
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                Badge(done: state.done, size: 40, tint: accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(context.attributes.name)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Subtitle(context: context)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Percent(state: state, isStale: context.isStale)
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(accent)
            }
            ProgressView(value: state.fraction)
                .tint(accent)
        }
        .padding(16)
    }
}

private struct Badge: View {

    let done: Bool
    let size: CGFloat
    var tint = Tint.island

    var body: some View {
        Image(systemName: done ? "checkmark" : "arrow.up")
            .font(.system(size: size * 0.42, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(Circle().fill(done ? Tint.done : tint))
    }
}

private struct Percent: View {

    let state: UploadAttributes.ContentState
    /// The numbers stopped coming: the last percent would only look stuck.
    var isStale = false

    var body: some View {
        if state.done {
            Image(systemName: "checkmark")
        } else if isStale {
            Image(systemName: "ellipsis")
        } else {
            Text("\(state.percent)%")
                .monospacedDigit()
                .contentTransition(.numericText(value: Double(state.percent)))
        }
    }
}

private struct Subtitle: View {

    let context: ActivityViewContext<UploadAttributes>

    var body: some View {
        let state = context.state
        if state.done {
            Text("Sent to \(context.attributes.place)")
        } else if context.isStale {
            // A suspended app gets no progress, though the file keeps going.
            Text("Still sending to \(context.attributes.place)")
        } else if state.total > 0 {
            Text("\(bytes(state.sent)) of \(bytes(state.total)) · \(context.attributes.place)")
        } else {
            Text("Sending to \(context.attributes.place)")
        }
    }

    private func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }
}
