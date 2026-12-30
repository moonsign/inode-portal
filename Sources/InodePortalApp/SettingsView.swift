import AppKit
import InodePortalCore
import SwiftUI

/// Native macOS Settings window (`⌘,` and header gear button).
struct SettingsView: View {
    @EnvironmentObject private var languageStore: LanguageStore
    @EnvironmentObject private var autoRun: AutoRunStore
    @EnvironmentObject private var updateStore: AppUpdateStore

    private var language: AppLanguage { languageStore.language }

    private var autoRunBinding: Binding<Bool> {
        Binding(
            get: { autoRun.isEnabled },
            set: { autoRun.setEnabled($0) }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            generalSection
            updatesSection
        }
        .padding(18)
        .frame(width: 480)
        .fixedSize(horizontal: true, vertical: true)
        .background {
            if #available(macOS 26.0, *) {
                LiquidGlassBackdrop()
            } else {
                Color(nsColor: .windowBackgroundColor)
            }
        }
        .environment(\.locale, language.locale)
        .onAppear {
            autoRun.refresh()
        }
    }

    private var generalSection: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                sectionTitle(language.localized("settings.section.general"), systemImage: "gearshape")

                HStack(alignment: .center, spacing: 12) {
                    Text(language.localized("settings.language.label"))
                    Spacer(minLength: 12)
                    Picker(language.localized("settings.language.label"), selection: $languageStore.preference) {
                        Text(language.localized("settings.language.system")).tag(AppLanguagePreference.system)
                        Text("English").tag(AppLanguagePreference.english)
                        Text("简体中文").tag(AppLanguagePreference.chinese)
                    }
                    .labelsHidden()
                    .frame(width: 164)
                    .accessibilityLabel(language.localized("settings.language.accessibility"))
                }

                Divider()

                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(language.localized("settings.autorun.label"))
                        Text(language.localized("settings.autorun.help"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Toggle(language.localized("settings.autorun.label"), isOn: autoRunBinding)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .tint(appAccent)
                        .accessibilityLabel(language.localized("settings.autorun.accessibility"))
                }

                if let errorMessage = autoRun.errorMessage {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .padding(.top, 1)
                        Text(errorMessage.text(language))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.orange.opacity(0.10))
                    )
                }
            }
        }
    }

    private var updatesSection: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    sectionTitle(language.localized("settings.section.updates"), systemImage: "arrow.down.circle")
                    Spacer()
                    Text(language.localized("settings.updates.current_version", updateStore.currentVersionString, updateStore.currentBuildString))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }

                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(language.localized("settings.updates.auto_check"))
                        Text(language.localized("settings.updates.auto_check_help"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Toggle(language.localized("settings.updates.auto_check"), isOn: $updateStore.autoCheckEnabled)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .tint(appAccent)
                }

                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(language.localized("settings.updates.auto_install"))
                        Text(language.localized("settings.updates.auto_install_help"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Toggle(language.localized("settings.updates.auto_install"), isOn: $updateStore.autoInstallWhenIdle)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .tint(appAccent)
                        .disabled(!updateStore.autoCheckEnabled)
                }

                Divider()

                updateStatusView

                HStack(spacing: 8) {
                    Button {
                        updateStore.checkForUpdates(userInitiated: true)
                    } label: {
                        Text(language.localized("settings.updates.check_now"))
                    }
                    .appSecondaryButton()
                    .controlSize(.regular)
                    .disabled(updateStore.isBusy)

                    if case .available = updateStore.state {
                        Button {
                            updateStore.installAvailableUpdate()
                        } label: {
                            Text(language.localized("settings.updates.install_relaunch"))
                                .foregroundStyle(appProminentLabelColor())
                        }
                        .appProminentButton(tint: onlineGreen)
                        .controlSize(.regular)
                    } else if case .manualInstallReady(_, let zipURL) = updateStore.state {
                        Button {
                            NSWorkspace.shared.activateFileViewerSelecting([zipURL])
                        } label: {
                            Text(language.localized("settings.updates.reveal_zip"))
                        }
                        .appSecondaryButton()
                        .controlSize(.regular)
                    }

                    Spacer()

                    Button {
                        updateStore.openReleasePage()
                    } label: {
                        Text(language.localized("settings.updates.release_page"))
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }
            }
        }
    }

    @ViewBuilder
    private var updateStatusView: some View {
        switch updateStore.state {
        case .idle:
            if let checked = updateStore.lastCheckedAt {
                Text(language.localized("settings.updates.last_checked", AppTimeFormat.mediumTime(checked)))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text(language.localized("settings.updates.never_checked"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .checking:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(language.localized("settings.updates.checking"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .upToDate(let checkedAt):
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(onlineGreen)
                Text(language.localized("settings.updates.up_to_date", AppTimeFormat.mediumTime(checkedAt)))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .available(let release):
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.caption)
                        .foregroundStyle(appAccent)
                    Text(language.localized("settings.updates.available", release.tagName))
                        .font(.caption.weight(.semibold))
                }
                if !release.notes.isEmpty {
                    Text(release.notes)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(appAccent.opacity(0.08))
            )
        case .downloading(let release, let progress):
            VStack(alignment: .leading, spacing: 4) {
                Text(language.localized("settings.updates.downloading", release.tagName, Int((progress * 100).rounded())))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
            }
        case .verifying(let release):
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(language.localized("settings.updates.verifying", release.tagName))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .installing(let release):
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(language.localized("settings.updates.installing", release.tagName))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .manualInstallReady(let release, let zipURL):
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "checkmark.shield.fill")
                    .font(.caption)
                    .foregroundStyle(onlineGreen)
                    .padding(.top, 1)
                Text(language.localized("settings.updates.manual_ready", release.tagName, zipURL.lastPathComponent))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(onlineGreen.opacity(0.10))
            )
        case .failed(let message):
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.top, 1)
                Text(message.text(language))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.red.opacity(0.10))
            )
        }
    }
}
