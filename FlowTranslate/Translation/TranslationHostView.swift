import FlowTranslateCore
import SwiftUI
import Translation

/// Hidden host view that owns the system's on-device translation sessions and answers the
/// requests of `TranslationService`. Fully local; the first time a language pair is used the
/// system downloads the language pack (still on-device).
struct TranslationHostView: View {
    @ObservedObject var service: TranslationService
    @State private var configuration: TranslationSession.Configuration?
    @State private var configuredRoute: TranslationRoute?
    /// The old session may still be ending when the next one starts.
    @State private var openSessions = 0

    var body: some View {
        let route = configuredRoute
        return Color.clear
            .frame(width: 0, height: 0)
            .translationTask(configuration) { @MainActor session in
                guard let route else { return }
                openSessions += 1
                defer { openSessions -= 1 }
                // Ensure the on-device language pack is installed first (shows the
                // system download sheet on first use). Without this, translate()
                // throws and the second caption silently never appears.
                do {
                    try await session.prepareTranslation()
                } catch {
                    guard !Task.isCancelled else { return }
                    service.onUnavailable?()
                }
                guard !Task.isCancelled else { return }
                async let accurate: Void = serveAccurateModel(of: route)
                await service.serve(route.first, of: route) {
                    try await session.translate($0).targetText
                }
                await accurate
            }
            .onAppear { resetConfiguration() }
            .onChange(of: service.route) { _, _ in resetConfiguration() }
            .onChange(of: service.lostSessions) { _, _ in
                if openSessions == 0 { configuration?.invalidate() }
            }
    }

    /// A second session, because each one translates with a single model.
    private func serveAccurateModel(of route: TranslationRoute) async {
        #if compiler(>=6.3)
        guard route.isTwoSpeed, #available(macOS 26.4, *) else { return }
        let session = TranslationSession(
            installedSource: Locale.Language(identifier: route.source),
            target: Locale.Language(identifier: route.target), preferredStrategy: .highFidelity)
        await service.serve(.accurate, of: route) { try await session.translate($0).targetText }
        #endif
    }

    private func resetConfiguration() {
        configuredRoute = service.route
        configuration = configuredRoute.map { route in
            var next = TranslationSession.Configuration(
                source: Locale.Language(identifier: route.source),
                target: Locale.Language(identifier: route.target))
            #if compiler(>=6.3)
            if #available(macOS 26.4, *), route.final != .system {
                next.preferredStrategy = route.live == nil ? .highFidelity : .lowLatency
            }
            #endif
            return next
        }
    }
}

extension TranslationRoute {
    /// The models this Mac has for a language pair, or nil when Apple cannot translate it.
    /// Always chosen by name: the system's default depends on the SDK the app was built with.
    static func resolve(source: String, target: String) async -> TranslationRoute? {
        let from = Locale.Language(identifier: source), to = Locale.Language(identifier: target)
        #if compiler(>=6.3)
        if #available(macOS 26.4, *) {
            let fast = LanguageAvailability(preferredStrategy: .lowLatency)
            let accurate = LanguageAvailability(preferredStrategy: .highFidelity)
            return await TranslationRoute(
                source: source, target: target,
                fast: Availability(fast.status(from: from, to: to)),
                accurate: Availability(accurate.status(from: from, to: to)))
        }
        #endif
        let status = await LanguageAvailability().status(from: from, to: to)
        return status == .unsupported ? nil : TranslationRoute(system: source, target: target)
    }
}

private extension TranslationRoute.Availability {
    init(_ status: LanguageAvailability.Status) {
        switch status {
        case .installed: self = .installed
        case .supported: self = .downloadable
        default: self = .unsupported
        }
    }
}
