import AssistantCore
import SwiftUI

/// The floating bar keeps one dark, glassy look in both appearances so it reads clearly over any app.
extension View {
    func floatingSurface(cornerRadius: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return background(Color(white: 0.11).opacity(0.9), in: shape)
            .background(.ultraThinMaterial, in: shape)
            .overlay(shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.26), .white.opacity(0.1)], startPoint: .top, endPoint: .bottom)))
            .clipShape(shape)
    }

    /// Real Liquid Glass on macOS 26; the tinted material stand-in before that.
    @ViewBuilder
    func liquidSurface(cornerRadius: CGFloat) -> some View {
        if #available(macOS 26, *) {
            glassEffect(.regular, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        } else {
            floatingSurface(cornerRadius: cornerRadius)
        }
    }

    /// A small capsule chip for menus and status inside the glass surfaces.
    func chip() -> some View {
        padding(.horizontal, 10).frame(height: 24)
            .background(.white.opacity(0.12), in: Capsule())
            .contentShape(Capsule())
    }
}

/// The app's mark, shown in the bar while it waits for a request.
struct LogoMark: View {
    var size: CGFloat = 20

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
            .fill(LinearGradient(colors: [Color(red: 0.2, green: 0.52, blue: 1), Color(red: 0.08, green: 0.24, blue: 0.7)], startPoint: .top, endPoint: .bottom))
            .frame(width: size, height: size)
            .overlay(Image(systemName: "cursorarrow.rays").font(.system(size: size * 0.55, weight: .semibold)).foregroundStyle(.white))
            .shadow(color: .blue.opacity(0.45), radius: 5)
    }
}

struct PillButtonStyle: ButtonStyle {
    var isPrimary = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(isPrimary ? Color.black : .white)
            .padding(.horizontal, 14).frame(height: 30)
            .background(isPrimary ? Color.white : .white.opacity(0.14), in: Capsule())
            .opacity(!isEnabled ? 0.4 : configuration.isPressed ? 0.7 : 1)
            .contentShape(Capsule())
    }
}

struct RoundIconButtonStyle: ButtonStyle {
    var isFilled = false
    @State private var isHovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .labelStyle(.iconOnly)
            .font(.system(size: isFilled ? 11 : 15, weight: isFilled ? .bold : .medium))
            .foregroundStyle(isFilled ? Color.black : .white.opacity(0.72))
            .frame(width: 26, height: 26)
            .background(isFilled ? Color.white : .white.opacity(isHovering ? 0.14 : 0), in: Circle())
            .opacity(configuration.isPressed ? 0.6 : 1)
            .contentShape(Circle())
            .onHover { isHovering = $0 }
    }
}

/// A small breathing light that shows the assistant is at work.
struct ActivityOrb: View {
    var isActive = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isBright = false

    var body: some View {
        Circle()
            .fill(isActive ? AnyShapeStyle(LinearGradient(colors: [Color(red: 0.55, green: 0.83, blue: 1), Color(red: 0.2, green: 0.45, blue: 1)], startPoint: .topLeading, endPoint: .bottomTrailing)) : AnyShapeStyle(.white.opacity(0.35)))
            .frame(width: 10, height: 10)
            .shadow(color: isActive ? .blue.opacity(0.9) : .clear, radius: isBright ? 6 : 2)
            .scaleEffect(isActive && isBright ? 1.15 : 0.9)
            .animation(isActive && !reduceMotion ? .easeInOut(duration: 0.8).repeatForever() : .default, value: isBright)
            .onAppear { isBright = true }
    }
}

struct Waveform: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 20, paused: reduceMotion)) { timeline in
            HStack(spacing: 2.5) {
                ForEach(0..<4) { bar in
                    let phase = timeline.date.timeIntervalSinceReferenceDate * 5 + Double(bar) * 1.1
                    Capsule().fill(.white).frame(width: 2.5, height: 7 + 7 * abs(sin(phase)))
                }
            }
            .frame(width: 22, height: 16)
        }
    }
}

extension AttributedString {
    /// Model replies use light Markdown. Falls back to the plain text if it can't be parsed.
    init(reply: String) {
        self = (try? AttributedString(markdown: reply, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(reply)
    }
}

extension TurnMetrics {
    private var tokensPerSecond: Double? {
        let writing = total - firstEvent
        return outputTokens > 0 && writing > 0.05 ? Double(outputTokens) / writing : nil
    }

    var summary: String { total.formatted(.number.precision(.fractionLength(1))) + " s" + (tokensPerSecond.map { " · \(Int($0)) tok/s" } ?? "") }

    var detail: String {
        "Last step: first output after \(firstEvent.formatted(.number.precision(.fractionLength(2)))) s over \(transport). Requested \(requestedSpeed.title); the server reported “\(reportedTier ?? "nothing")”."
    }
}
