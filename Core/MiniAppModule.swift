import SwiftUI

struct MiniAppDescriptor: Identifiable, Hashable {
    let id: String
    let title: String
    let subtitle: String
    let systemImage: String
    let assetImage: String?
    let gradientColors: [Color]
    let badge: String?
    private let viewBuilder: (@escaping () -> Void) -> AnyView
    private let onLaunchHandler: (() -> Void)?
    private let onShutdownHandler: (() -> Void)?

    init<Content: View>(
        id: String,
        title: String,
        subtitle: String,
        systemImage: String,
        assetImage: String? = nil,
        gradientColors: [Color],
        badge: String? = nil,
        onLaunch: (() -> Void)? = nil,
        onShutdown: (() -> Void)? = nil,
        @ViewBuilder makeView: @escaping (@escaping () -> Void) -> Content
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.assetImage = assetImage
        self.gradientColors = gradientColors
        self.badge = badge
        self.onLaunchHandler = onLaunch
        self.onShutdownHandler = onShutdown
        self.viewBuilder = { onExit in AnyView(makeView(onExit)) }
    }

    func prepareLaunch() {
        onLaunchHandler?()
    }

    func performShutdown() {
        onShutdownHandler?()
    }

    func makeRootView(onExit: @escaping () -> Void) -> AnyView {
        viewBuilder(onExit)
    }

    static func == (lhs: MiniAppDescriptor, rhs: MiniAppDescriptor) -> Bool {
        lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}
