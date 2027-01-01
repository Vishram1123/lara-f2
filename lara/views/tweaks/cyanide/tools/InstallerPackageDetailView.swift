//
//  InstallerPackageDetailView.swift
//  lara
//
//  Package detail + direct-tool destination router (ported from Cyanide
//  PackageDetailViewController, AGPL-3.0).
//

import SwiftUI

struct InstallerPackageDetailView: View {
    let package: InstallerPackage
    @ObservedObject private var mgr = laramgr.shared
    @ObservedObject private var queue = InstallerQueue.shared
    @ObservedObject private var store = RepoTweaksStore.shared
    @State private var values: [String: String] = [:]
    @State private var params: [JSTweakParam] = []
    @State private var working = false
    @State private var status: String?

    var body: some View {
        List {
            if let warning = package.unstableWarning, !warning.isEmpty {
                Section {
                    Text(L(warning))
                        .font(.footnote)
                        .foregroundColor(.red)
                }.laraCardRow()
            }

            if let issues = package.knownIssues, !issues.isEmpty {
                Section {
                    ForEach(issues, id: \.self) { issue in
                        Label(issue, systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                    }
                } header: {
                    HeaderLabel(text: "Known Issues", icon: "exclamationmark.triangle.fill")
                }.laraCardRow()
            }

            Section {
                HStack(spacing: 12) {
                    Image(systemName: package.symbolName)
                        .font(.title2)
                        .frame(width: 36)
                    VStack(alignment: .leading) {
                        Text(package.name)
                            .font(.headline)
                        Text("v\(package.version) • \(package.author)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                Text(package.longDescription)
                    .font(.footnote)
                    .foregroundColor(.secondary)
                LabeledContent("Category", value: package.category)
                if let repo = package.repoName, !repo.isEmpty {
                    LabeledContent("Source", value: repo)
                }
                if let repoURL = package.repoURL, !repoURL.isEmpty {
                    Text(repoURL)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .textSelection(.enabled)
                }
                if let reason = package.installDisabledReason {
                    Text(L(reason))
                        .font(.caption)
                        .foregroundColor(.orange)
                }
            } header: {
                HeaderLabel(text: "Information", icon: "info.circle")
            }.laraCardRow()

            if package.kind == .repoTweak, let url = package.repoURL, let tid = package.repoTweakID,
               !params.isEmpty {
                Section {
                    ForEach(params) { param in
                        JSTweakParamControl(param: param, values: $values)
                    }
                    Button {
                        store.setValues(values, url: url, tweakID: tid)
                    } label: {
                        Label("Save Parameters", systemImage: "square.and.arrow.down")
                    }
                } header: {
                    HeaderLabel(text: "Parameters", icon: "slider.horizontal.3")
                }.laraCardRow()
            }

            if package.kind == .directTool, let dest = package.directDestination {
                Section {
                    NavigationLink(destination: InstallerDestinationView(destination: dest, mgr: mgr)) {
                        Label("Open \(package.name)", systemImage: "arrow.up.forward.app")
                    }
                } header: {
                    HeaderLabel(text: "Open", icon: "arrow.up.forward.app")
                }.laraCardRow()
            } else if package.kind == .repoTweak, let url = package.repoURL, let tid = package.repoTweakID,
                      let (_, tweak) = store.tweak(url: url, tweakID: tid) {
                let installed = store.isInstalled(url: url, tweakID: tid)
                let key = RepoTweaksStore.storageKey(url: url, tweakID: tid)
                let running = store.runningKeys.contains(key)
                Section {
                    Toggle(isOn: Binding(
                        get: { installed },
                        set: { on in setRepoTweakEnabled(on, url: url, tweak: tweak) }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Enabled")
                            Text(L(running ? "Running" : (installed ? (mgr.rcready ? "Enabled" : "Enabled · waiting for RemoteCall") : "Disabled")))
                                .font(.caption)
                                .foregroundColor(running ? .green : .secondary)
                        }
                    }
                    .disabled(working || (!installed && (!mgr.rcready || !mgr.dsready || package.installDisabledReason != nil)))
                    if working {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("Applying…").font(.caption).foregroundColor(.secondary)
                        }
                    }
                    if let status, !status.isEmpty {
                        Text(L(status)).font(.caption).foregroundColor(.secondary)
                    }
                    if installed {
                        Button {
                            restartRepoTweak(url: url, tweak: tweak)
                        } label: {
                            Label("Restart", systemImage: "arrow.clockwise")
                        }
                        .disabled(working || !mgr.rcready || !mgr.dsready || package.installDisabledReason != nil)

                    }
                } header: {
                    HeaderLabel(text: "Tweak", icon: "switch.2")
                } footer: {
                    if !mgr.rcready {
                        Text("JavaScript tweaks need an open SpringBoard RemoteCall session.")
                    }
                }.laraCardRow()
            } else {
                let installed = package.isInstalled
                let intent = queue.intent(for: package)
                Section {
                    Button {
                        if let url = package.repoURL, let tid = package.repoTweakID {
                            store.setValues(values, url: url, tweakID: tid)
                        }
                        queue.toggle(package)
                    } label: {
                        HStack {
                            Text(actionTitle(installed: installed, intent: intent))
                            Spacer()
                        }
                    }
                    .disabled(!queue.canQueue(package) && intent == .none)
                } header: {
                    HeaderLabel(text: "Action", icon: "tray.and.arrow.down")
                } footer: {
                    if !mgr.dsready {
                        Text("Kernel R/W is not ready. Some tools need the exploit and an initialized system.")
                    } else if package.kind == .toggle && package.enabledKey == QuickLoaderStore.enabledKey && !mgr.rcready {
                        Text("QuickLoader needs an open RemoteCall session to run scripts.")
                    }
                }.laraCardRow()
            }
        }
        .navigationTitle(package.name)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            guard package.kind == .repoTweak,
                  let url = package.repoURL, let tid = package.repoTweakID else { return }
            let parsed = store.params(url: url, tweakID: tid)
            guard !parsed.isEmpty || store.cachedScript(url: url, tweakID: tid) != nil else { return }
            params = parsed
            values = JSTweakParams.defaultValues(for: parsed, existing: store.values(url: url, tweakID: tid))
        }
    }

    private func restartRepoTweak(url: String, tweak: RepoTweakEntry) {
        guard !working else { return }
        guard mgr.dsready, mgr.rcready, !mgr.appInBackground else {
            status = "RemoteCall is not ready. Initialize it first."
            return
        }
        working = true
        store.setValues(values, url: url, tweakID: tweak.id)
        store.installTweak(url: url, tweak: tweak) { ok in
            working = false
            status = ok ? "Restarted." : "Failed to restart. Check the log."
        }
    }

    private func setRepoTweakEnabled(_ on: Bool, url: String, tweak: RepoTweakEntry) {
        guard !working else { return }
        if on {
            guard mgr.dsready, mgr.rcready, !mgr.appInBackground else {
                status = "RemoteCall is not ready. Initialize it first."
                return
            }
            working = true
            store.setValues(values, url: url, tweakID: tweak.id)
            store.installTweak(url: url, tweak: tweak) { ok in
                working = false
                status = ok ? "Enabled and running." : "Failed to run. Check the log."
            }
        } else {
            working = true
            store.uninstallTweak(url: url, tweakID: tweak.id) {
                working = false
                status = "Disabled."
            }
        }
    }

    private func actionTitle(installed: Bool, intent: InstallerQueueIntent) -> String {
        switch intent {
        case .install: return "Cancel Queued Install"
        case .uninstall: return "Cancel Queued Removal"
        case .none:
            if installed {
                if package.kind == .repoTweak, let url = package.repoURL, let tid = package.repoTweakID,
                   let (_, tweak) = store.tweak(url: url, tweakID: tid), store.hasUpdate(url: url, tweak: tweak) {
                    return "Queue Update"
                }
                return "Queue Uninstall"
            }
            return "Queue Install"
        }
    }
}

struct InstallerDestinationView: View {
    let destination: InstallerDirectDestination
    @ObservedObject var mgr: laramgr

    @ViewBuilder
    var body: some View {
        switch destination {
        case .quickLoader: QuickLoaderView()
        case .repoTweaks: RepoTweaksView()
        case .installerSources: InstallerSourcesView()
        case .cacheCleaner: CacheCleanerView()
        case .daemonManager: DaemonManagerView()
        case .systemInfo: SystemInfoView()
        case .plistEditor: PlistEditorHomeView()
        case .hiddenSettings: HiddenSettingsView()
        case .jitCandidates: JitCandidatesView()
        case .keepAlive: KeepAliveView()
        case .updateChecker: UpdateCheckerView()
        case .appPicker: AppPickerDemoView()
        case .favorites: FavoritesView()
        case .sizeAnalyzer: SizeAnalyzerView()
        case .jsDocsTweak: JSTweakDocsView(mode: .tweak)
        case .jsDocsRepo: JSTweakDocsView(mode: .repo)
        case .decrypt: DecryptView()
        case .apps3: AppsView()
        case .jit: JitView()
        case .varclean: VarCleanView()
        case .gestalt: GestaltView(mgr: mgr)
        case .hiddenIcons: ShowHiddenIconsView(mgr: mgr)
        case .card: CardView()
        case .remoteCall: RemoteView(mgr: mgr)
        case .ota: OTAView(mgr: mgr)
        case .screenTime: ScreenTimeView(mgr: mgr)
        case .customOverwrite: CustomView(mgr: mgr)
        case .whitelist: WhitelistView()
        case .fontOverwrite: FontPicker(mgr: mgr)
        case .systemColor: SystemColor(mgr: mgr)
        }
    }
}
