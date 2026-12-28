import AssistantCore
import SwiftUI

/// What hangs below the bar when there is more to say than fits in it.
struct CardView: View {
    @Bindable var model: AppModel
    let card: AppModel.Card

    var body: some View {
        Group {
            switch card {
            case .approval(let request): approval(request)
            case .question(let question): Text(question).font(.system(size: 14, weight: .medium)).fixedSize(horizontal: false, vertical: true)
            case .reply(let text): dismissible { Text(AttributedString(reply: text)).textSelection(.enabled) }
            case .problem(let text, let recovery): problem(text, recovery)
            case .history: history
            }
        }
        .font(.system(size: 13.5))
        .foregroundStyle(.white.opacity(0.94))
        .lineSpacing(2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .frame(width: 460)
        .liquidSurface(cornerRadius: 22)
    }

    private func dismissible(@ViewBuilder content: () -> some View) -> some View {
        HStack(alignment: .top, spacing: 10) {
            content().fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            Button("Close", systemImage: "xmark") { model.dismissCard() }.buttonStyle(RoundIconButtonStyle()).padding(-5)
        }
    }

    private func approval(_ request: String) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.shield").font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text("Allow this step?").font(.system(size: 12, weight: .medium)).foregroundStyle(.white.opacity(0.6))
                    Text(request).font(.system(size: 14, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: 8) {
                Spacer()
                Button("Don’t Allow") { model.respond(approved: false) }.buttonStyle(PillButtonStyle())
                Button("Allow Once") { model.respond(approved: true) }.buttonStyle(PillButtonStyle(isPrimary: true))
            }
        }
    }

    private func problem(_ text: String, _ recovery: ProviderError.Recovery) -> some View {
        dismissible {
            VStack(alignment: .leading, spacing: 12) {
                Text(text)
                switch recovery {
                case .manageUsage: Link("Manage Usage", destination: ChatGPTAuth.usageSettingsURL).buttonStyle(PillButtonStyle(isPrimary: true))
                case .signIn: Button("Sign In") { model.showSettings(.model) }.buttonStyle(PillButtonStyle(isPrimary: true))
                case .checkKey: Button("Open Settings") { model.showSettings(.model) }.buttonStyle(PillButtonStyle(isPrimary: true))
                case .none: EmptyView()
                }
            }
        }
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Conversation").font(.system(size: 13, weight: .semibold))
                Spacer()
                if let metrics = model.metrics { Text(metrics.summary).font(.system(size: 11)).foregroundStyle(.white.opacity(0.5)).help(metrics.detail) }
                Button("Close", systemImage: "xmark") { model.dismissCard() }.buttonStyle(RoundIconButtonStyle()).padding(-5)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 9) { ForEach(model.entries) { row($0) } }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }
            .defaultScrollAnchor(.bottom)
            .frame(height: 300)
        }
    }

    @ViewBuilder private func row(_ entry: AppModel.Entry) -> some View {
        switch entry.kind {
        case .user:
            HStack {
                Spacer(minLength: 48)
                Text(entry.text)
                    .font(.system(size: 13))
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(LinearGradient(colors: [Color(red: 0.16, green: 0.42, blue: 0.98), Color(red: 0.1, green: 0.3, blue: 0.85)], startPoint: .top, endPoint: .bottom), in: RoundedRectangle(cornerRadius: 17, style: .continuous))
            }
        case .assistant:
            HStack(alignment: .top, spacing: 8) {
                LogoMark(size: 17).padding(.top, 2)
                Text(AttributedString(reply: entry.text)).fixedSize(horizontal: false, vertical: true)
            }
        case .step, .notice:
            HStack(spacing: 8) {
                Image(systemName: "arrow.turn.down.right").font(.system(size: 10, weight: .semibold))
                Text(entry.text).font(.system(size: 12))
            }
            .foregroundStyle(.white.opacity(0.55))
            .padding(.leading, 25)
        case .error: Text(entry.text).foregroundStyle(Color(red: 1, green: 0.62, blue: 0.58))
        }
    }
}
