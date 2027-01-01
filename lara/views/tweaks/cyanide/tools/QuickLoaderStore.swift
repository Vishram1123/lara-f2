//
//  QuickLoaderStore.swift
//  lara
//
//  Persistent state and runtime for the QuickLoader JS slot.
//  Keys mirror Cyanide's QuickLoader.m (AGPL-3.0) so existing settings survive.
//

import Foundation
import Combine

final class QuickLoaderRuntime: ObservableObject {
    static let shared = QuickLoaderRuntime()
    @Published var running = false
    @Published var activeName: String = ""
    let engine = JSTweakEngine(label: "quickloader")

    private init() {}

    func run(script: String, name: String, values: [String: String], completion: ((Bool) -> Void)? = nil) {
        let mgr = laramgr.shared
        guard mgr.dsready, mgr.rcready, mgr.sbProc != nil,
              !mgr.appInBackground, !mgr.lifecycleTeardownInFlight,
              !mgr.backgroundSuspendInFlight, !mgr.sceneTransitioning else {
            cyLog("QuickLoader: RemoteCall is not ready; script not started")
            running = false
            DispatchQueue.main.async { completion?(false) }
            return
        }
        let compiled = JSTweakParams.compile(script: script, values: values)
        activeName = name
        running = true
        engine.run(script: compiled.code, name: name, values: compiled.values) { [weak self] ok in
            guard let self else { return }
            self.running = ok && self.engine.hasActiveTimers
            completion?(ok)
        }
    }

    func stop(completion: (() -> Void)? = nil) {
        engine.stop {
            DispatchQueue.main.async {
                self.running = false
                completion?()
            }
        }
    }
}

enum QuickLoaderStore {
    static let sourceScriptNameKey = "QuickLoaderSourceScriptName"
    static let sourceRawJSKey = "QuickLoaderSourceRawJS"
    static let sourceValuesKey = "QuickLoaderSourceValues"
    static let sourceRepoURLKey = "QuickLoaderSourceRepoURL"
    static let sourceTweakIDKey = "QuickLoaderSourceTweakID"
    static let savedJSKey = "QuickLoaderSavedJS"
    static let enabledKey = "QuickLoaderEnabled"

    static var defaults: UserDefaults { .standard }

    static var scriptName: String {
        get { defaults.string(forKey: sourceScriptNameKey) ?? "" }
        set { defaults.set(newValue, forKey: sourceScriptNameKey) }
    }

    static var rawScript: String {
        get { defaults.string(forKey: sourceRawJSKey) ?? "" }
        set { defaults.set(newValue, forKey: sourceRawJSKey) }
    }

    static var values: [String: String] {
        get {
            let raw = defaults.dictionary(forKey: sourceValuesKey) ?? [:]
            var out: [String: String] = [:]
            for (k, v) in raw {
                if let s = v as? String { out[k] = s }
            }
            return out
        }
        set { defaults.set(newValue, forKey: sourceValuesKey) }
    }

    static var repoURL: String {
        get { defaults.string(forKey: sourceRepoURLKey) ?? "" }
        set {
            if newValue.isEmpty { defaults.removeObject(forKey: sourceRepoURLKey) }
            else { defaults.set(newValue, forKey: sourceRepoURLKey) }
        }
    }

    static var tweakID: String {
        get { defaults.string(forKey: sourceTweakIDKey) ?? "" }
        set {
            if newValue.isEmpty { defaults.removeObject(forKey: sourceTweakIDKey) }
            else { defaults.set(newValue, forKey: sourceTweakIDKey) }
        }
    }

    static var savedJS: String {
        get { defaults.string(forKey: savedJSKey) ?? "" }
        set { defaults.set(newValue, forKey: savedJSKey) }
    }

    static var isDrivenByRepo: Bool {
        !repoURL.isEmpty && !tweakID.isEmpty
    }

    static var isRepoInstalled: Bool {
        isDrivenByRepo && !savedJS.isEmpty
    }

    static func saveLocalScript(name: String, rawScript: String, values input: [String: String]) -> Bool {
        guard !rawScript.isEmpty else { return false }
        let compiled = JSTweakParams.compile(script: rawScript, values: input)
        guard !compiled.code.isEmpty else { return false }
        scriptName = name.isEmpty ? "local.js" : name
        self.rawScript = rawScript
        self.values = compiled.values
        repoURL = ""
        tweakID = ""
        savedJS = compiled.code
        defaults.synchronize()
        cyLog("QuickLoader queued local script: \(scriptName)")
        TweakProfileStore.shared.notifyExternalDefaultsChanged()
        return true
    }

    static func saveRepoTweak(repoURL url: String, tweakID id: String, displayName: String,
                              rawScript: String, values input: [String: String]) -> Bool {
        guard !url.isEmpty, !id.isEmpty, !rawScript.isEmpty else { return false }
        let compiled = JSTweakParams.compile(script: rawScript, values: input)
        guard !compiled.code.isEmpty else { return false }
        if isDrivenByRepo && (repoURL != url || tweakID != id) {
            // Previous repo owner lost the QuickLoader slot.
            let oldRepo = repoURL
            let oldID = tweakID
            if !oldRepo.isEmpty && !oldID.isEmpty {
                defaults.removeObject(forKey: RepoTweaksStore.installedVersionKey(url: oldRepo, tweakID: oldID))
            }
        }
        scriptName = displayName.isEmpty ? id : displayName
        self.rawScript = rawScript
        self.values = compiled.values
        repoURL = url
        tweakID = id
        savedJS = compiled.code
        defaults.synchronize()
        cyLog("QuickLoader queued repo script: \(scriptName)")
        TweakProfileStore.shared.notifyExternalDefaultsChanged()
        return true
    }

    static func clear() {
        defaults.removeObject(forKey: sourceScriptNameKey)
        defaults.removeObject(forKey: sourceRawJSKey)
        defaults.removeObject(forKey: sourceValuesKey)
        defaults.removeObject(forKey: sourceRepoURLKey)
        defaults.removeObject(forKey: sourceTweakIDKey)
        defaults.removeObject(forKey: savedJSKey)
        defaults.set(false, forKey: enabledKey)
        defaults.synchronize()
        TweakProfileStore.shared.notifyExternalDefaultsChanged()
    }

    static func runSavedIfAvailable() {
        guard defaults.bool(forKey: enabledKey), !savedJS.isEmpty else { return }
        let compiled = JSTweakParams.compile(script: rawScript, values: values)
        QuickLoaderRuntime.shared.run(script: rawScript, name: scriptName, values: compiled.values)
    }
}
