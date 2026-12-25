import SwiftUI

struct SuperAppHomeView: View {
    @StateObject private var router = SuperAppRouter.shared
    @StateObject private var lockManager = ModuleLockManager.shared
    @Environment(\.scenePhase) private var scenePhase

    @State private var activeApp: MiniAppDescriptor?
    @State private var countdown = SideloadCountdownProvider.current()
    @State private var showCountdownDetail = false
    @State private var authErrorMessage: String?

    private let columns = [
        GridItem(.flexible(), spacing: 16),
        GridItem(.flexible(), spacing: 16)
    ]

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.05, green: 0.06, blue: 0.12),
                    Color(red: 0.08, green: 0.07, blue: 0.18),
                    Color(red: 0.04, green: 0.05, blue: 0.09)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 24) {
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("SuperApp")
                                .font(.system(size: 32, weight: .bold, design: .rounded))
                                .foregroundStyle(.white)
                            Text("Modüler Uygulama Merkezi")
                                .font(.subheadline)
                                .foregroundStyle(.white.opacity(0.65))
                        }

                        Spacer()

                        VStack(alignment: .trailing, spacing: 6) {
                            Button {
                                countdown = SideloadCountdownProvider.current()
                                showCountdownDetail = true
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "clock.badge.checkmark")
                                        .font(.caption2.weight(.bold))
                                    Text(countdown.badgeText)
                                        .font(.caption.weight(.bold).monospacedDigit())
                                }
                                .foregroundStyle(countdown.accentColor)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(countdown.accentColor.opacity(0.14), in: Capsule())
                                .overlay(Capsule().stroke(countdown.accentColor.opacity(0.35), lineWidth: 1))
                            }
                            .buttonStyle(.plain)

                            Text("\(AppRegistry.modules.count) Uygulama")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.75))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(.white.opacity(0.10), in: Capsule())
                                .overlay(Capsule().stroke(.white.opacity(0.15), lineWidth: 1))
                        }
                    }
                    .padding(.top, 12)

                    LazyVGrid(columns: columns, spacing: 16) {
                        ForEach(AppRegistry.modules) { app in
                            AppModuleCard(
                                app: app,
                                isLocked: lockManager.isLocked(app.id),
                                onTap: { openApp(app) },
                                onToggleLock: { toggleLock(for: app) }
                            )
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 32)
            }
        }
        .onAppear {
            OrientationManager.shared.lockPortrait()
            countdown = SideloadCountdownProvider.current()
            SuperAppRouter.shared.registerQuickActions()
            consumePendingQuickAction()
        }
        .onChange(of: scenePhase) { newPhase in
            if newPhase == .active {
                countdown = SideloadCountdownProvider.current()
                if activeApp == nil {
                    OrientationManager.shared.lockPortrait()
                }
                consumePendingQuickAction()
            }
        }
        .onChange(of: router.pendingModuleID) { _ in
            consumePendingQuickAction()
        }
        .fullScreenCover(item: $activeApp, onDismiss: {
            OrientationManager.shared.lockPortrait()
        }) { app in
            ModuleContainerView(app: app) {
                closeActiveApp(app)
            }
            .preferredColorScheme(.dark)
        }
        .alert("7 Günlük İmza Sayacı", isPresented: $showCountdownDetail) {
            Button("Tamam", role: .cancel) {}
        } message: {
            Text(countdown.detailMessage)
        }
        .alert("Face ID", isPresented: Binding(
            get: { authErrorMessage != nil },
            set: { if !$0 { authErrorMessage = nil } }
        )) {
            Button("Tamam", role: .cancel) {}
        } message: {
            Text(authErrorMessage ?? "")
        }
    }

    private func openApp(_ app: MiniAppDescriptor) {
        if lockManager.isLocked(app.id) {
            lockManager.authenticate(reason: "\(app.title) modülünü açmak için doğrulayın.") { success, err in
                if success {
                    launchNow(app)
                } else if let err = err {
                    authErrorMessage = err
                }
            }
        } else {
            launchNow(app)
        }
    }

    private func launchNow(_ app: MiniAppDescriptor) {
        if let current = activeApp, current.id != app.id {
            closeActiveApp(current)
        }
        SuperAppResourceCleaner.cancelPendingCleanup()
        app.prepareLaunch()
        activeApp = app
    }

    private func closeActiveApp(_ app: MiniAppDescriptor) {
        app.performShutdown()
        activeApp = nil
        OrientationManager.shared.lockPortrait()
        SuperAppResourceCleaner.purgeTemporaryFilesAndCaches()
    }

    private func toggleLock(for app: MiniAppDescriptor) {
        lockManager.toggleLock(for: app) { err in
            if let err = err {
                authErrorMessage = err
            }
        }
    }

    private func consumePendingQuickAction() {
        guard let targetID = router.pendingModuleID else { return }
        router.pendingModuleID = nil
        guard let target = AppRegistry.modules.first(where: { $0.id == targetID }) else { return }
        if activeApp?.id == target.id { return }
        openApp(target)
    }
}

// MARK: - Module Container with Unobtrusive Floating Exit Control

private struct ModuleContainerView: View {
    let app: MiniAppDescriptor
    let onExit: () -> Void

    var body: some View {
        ModuleRootHost(app: app, onExit: onExit)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .trailing) {
                FloatingExitButtonOverlay(onExit: onExit)
            }
    }
}

private struct ModuleRootHost: View {
    let app: MiniAppDescriptor
    let onExit: () -> Void

    var body: some View {
        app.makeRootView(onExit: onExit)
    }
}

private struct FloatingExitButtonOverlay: View {
    let onExit: () -> Void

    @State private var verticalOffset: CGFloat = 0
    @GestureState private var dragDelta: CGFloat = 0

    var body: some View {
        GeometryReader { geo in
            Button(action: onExit) {
                HStack(spacing: 4) {
                    Image(systemName: "square.grid.2x2.fill")
                        .font(.system(size: 13, weight: .bold))
                }
                .foregroundStyle(.white.opacity(0.92))
                .frame(width: 34, height: 34)
                .background(.ultraThinMaterial, in: Circle())
                .overlay(Circle().stroke(.white.opacity(0.25), lineWidth: 0.8))
                .shadow(color: .black.opacity(0.35), radius: 6, x: 0, y: 3)
            }
            .opacity(0.68)
            .padding(.trailing, 8)
            .offset(y: clampedOffset(in: geo.size.height))
            .gesture(
                DragGesture(minimumDistance: 6)
                    .updating($dragDelta) { value, state, _ in
                        state = value.translation.height
                    }
                    .onEnded { value in
                        let maxY = max(60, (geo.size.height / 2) - 80)
                        verticalOffset = min(max(verticalOffset + value.translation.height, -maxY), maxY)
                    }
            )
            .accessibilityLabel("SuperApp Ana Menüye Dön")
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
        }
    }

    private func clampedOffset(in height: CGFloat) -> CGFloat {
        let maxY = max(60, (height / 2) - 80)
        return min(max(verticalOffset + dragDelta, -maxY), maxY)
    }
}

// MARK: - App Module Card

private struct AppModuleCard: View {
    let app: MiniAppDescriptor
    let isLocked: Bool
    let onTap: () -> Void
    let onToggleLock: () -> Void

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top) {
                    ZStack {
                        if let assetImage = app.assetImage, !assetImage.isEmpty {
                            Image(assetImage)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 54, height: 54)
                                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                                .shadow(color: (app.gradientColors.first ?? .pink).opacity(0.45), radius: 10, x: 0, y: 6)
                        } else {
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .fill(
                                    LinearGradient(
                                        colors: app.gradientColors,
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    )
                                )
                                .frame(width: 54, height: 54)
                                .shadow(color: (app.gradientColors.first ?? .pink).opacity(0.45), radius: 10, x: 0, y: 6)

                            Image(systemName: app.systemImage)
                                .font(.system(size: 24, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                    }

                    Spacer()

                    VStack(alignment: .trailing, spacing: 6) {
                        Button(action: onToggleLock) {
                            Image(systemName: isLocked ? "faceid" : "lock.open")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(isLocked ? Color.pink : Color.white.opacity(0.65))
                                .frame(width: 28, height: 28)
                                .background(
                                    (isLocked ? Color.pink.opacity(0.2) : Color.white.opacity(0.10)),
                                    in: Circle()
                                )
                        }
                        .buttonStyle(.plain)

                        if let badge = app.badge, !badge.isEmpty {
                            Text(badge)
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.white.opacity(0.9))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(.white.opacity(0.14), in: Capsule())
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 5) {
                        Text(app.title)
                            .font(.headline.weight(.bold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        if isLocked {
                            Image(systemName: "lock.fill")
                                .font(.caption2)
                                .foregroundStyle(.pink)
                        }
                    }

                    Text(app.subtitle)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.68))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }

                HStack {
                    Spacer()
                    Image(systemName: "arrow.up.right.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.white.opacity(0.75))
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, minHeight: 168, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(Color.white.opacity(0.07))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .stroke(
                        LinearGradient(
                            colors: [
                                isLocked ? Color.pink.opacity(0.45) : Color.white.opacity(0.22),
                                Color.white.opacity(0.05)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1
                    )
            )
        }
        .buttonStyle(ScaleCardButtonStyle())
        .contextMenu {
            Button(action: onToggleLock) {
                Label(
                    isLocked ? "Face ID Kilidini Kapat" : "Face ID ile Kilitle",
                    systemImage: isLocked ? "lock.open.fill" : "faceid"
                )
            }
        }
    }
}

private struct ScaleCardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1.0)
            .animation(.spring(response: 0.25, dampingFraction: 0.75), value: configuration.isPressed)
    }
}
