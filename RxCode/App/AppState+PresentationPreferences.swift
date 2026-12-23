import Foundation
import RxCodeCore

extension AppState {
    func selectedThemeDidChange() {
        workspaceDefaults.set(selectedTheme.rawValue, for: "selectedTheme")
        ThemeStore.shared.current = selectedTheme
        themeRevision += 1
    }

    func fontSizeAdjustmentDidChange() {
        workspaceDefaults.set(fontSizeAdjustment, for: "fontSizeAdjustment")
        ThemeStore.shared.fontSizeAdjustment = fontSizeAdjustment
        themeRevision += 1
    }

    func messageFontSizeAdjustmentDidChange() {
        workspaceDefaults.set(messageFontSizeAdjustment, for: "messageFontSizeAdjustment")
        ThemeStore.shared.messageFontSizeAdjustment = messageFontSizeAdjustment
        themeRevision += 1
    }

    func notificationsEnabledDidChange() {
        workspaceDefaults.set(notificationsEnabled, for: "notificationsEnabled")
        if notificationsEnabled != notificationRouting.isEnabled(.responseComplete) {
            notificationRouting[.responseComplete] = notificationsEnabled ? .all : []
        }
    }

    func notificationRoutingDidChange() {
        workspaceDefaults.set(notificationRouting.storageValue, for: NotificationRouting.defaultsKey)
        NotificationService.shared.routing = notificationRouting
        let responseEnabled = notificationRouting.isEnabled(.responseComplete)
        if notificationsEnabled != responseEnabled { notificationsEnabled = responseEnabled }
    }

    func autoPreviewSettingsDidChange() {
        if let data = try? JSONEncoder().encode(autoPreviewSettings) {
            workspaceDefaults.set(data, for: AppState.autoPreviewSettingsKey)
        }
    }

    func increaseFontSize() {
        guard fontSizeAdjustment < ThemeStore.maxFontSizeAdjustment else { return }
        fontSizeAdjustment += 1
    }

    func decreaseFontSize() {
        guard fontSizeAdjustment > ThemeStore.minFontSizeAdjustment else { return }
        fontSizeAdjustment -= 1
    }

    func increaseMessageFontSize() {
        guard messageFontSizeAdjustment < ThemeStore.maxFontSizeAdjustment else { return }
        messageFontSizeAdjustment += 1
    }

    func decreaseMessageFontSize() {
        guard messageFontSizeAdjustment > ThemeStore.minFontSizeAdjustment else { return }
        messageFontSizeAdjustment -= 1
    }

    /// Shipped feature cards the user has not yet seen, in display order.
    var unseenWhatsNewFeatures: [WhatsNewFeature] {
        WhatsNewFeature.all.filter { !seenWhatsNewSlugs.contains($0.slug) }
    }

    func markWhatsNewSeen(_ slug: String) {
        markWhatsNewSeen([slug])
    }

    func markWhatsNewSeen<S: Sequence>(_ slugs: S) where S.Element == String {
        var changed = false
        for slug in slugs where seenWhatsNewSlugs.insert(slug).inserted {
            changed = true
        }
        guard changed else { return }
        workspaceDefaults.set(Array(seenWhatsNewSlugs), for: Self.seenWhatsNewKey)
    }

    /// Marks every shipped feature as seen. Used for brand-new installs so the
    /// "What's New" sheet never greets a first-time user.
    func markAllWhatsNewSeen() {
        markWhatsNewSeen(WhatsNewFeature.all.map(\.slug))
    }
}
