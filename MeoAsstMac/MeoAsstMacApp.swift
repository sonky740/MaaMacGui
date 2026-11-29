//
//  MeoAsstMacApp.swift
//  MeoAsstMac
//
//  Created by hguandl on 8/10/2022.
//

import CoreServices
import Sparkle
import SwiftUI

@main
struct MeoAsstMacApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate
    @StateObject private var appViewModel: MAAViewModel
    @State private var newViewModel: NewViewModel

    private let updaterController: SPUStandardUpdaterController
    private let updaterDelegate = MaaUpdaterDelegate()

    init() {
        let viewModel = MAAViewModel()
        let newModel = NewViewModel(parent: viewModel)
        _appViewModel = StateObject(wrappedValue: viewModel)
        _newViewModel = State(wrappedValue: newModel)
        #if DEBUG
        let isRelease = false
        #else
        let isRelease = true
        #endif
        updaterController = .init(startingUpdater: isRelease, updaterDelegate: updaterDelegate, userDriverDelegate: nil)
        appDelegate.keepManualPlayMenu = { viewModel.manualPlay }
        appDelegate.beforeTermination = { systemLogout in
            await viewModel.stopForTermination(systemLogout: systemLogout)
            await newModel.waitLogStoreToFinish()
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(appViewModel)
                .environment(newViewModel)
                .onAppear {
                    TaskTimerManager.shared.connectToModel(viewModel: appViewModel)
                }
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                OpenLogFileView()
            }
            CommandGroup(after: .appInfo) {
                CheckForUpdatesView(updater: updaterController.updater)
            }
            SidebarCommands()
            TaskCommands(viewModel: appViewModel)
        }

        MenuBarExtra {
            Toggle(isOn: Binding(get: { appViewModel.manualPlay }, set: { enabled in
                Task { await appViewModel.setManualPlay(enabled) }
            })) {
                Text(verbatim: "직접 플레이")
            }
            .disabled(appViewModel.changingManualPlay)
            if appViewModel.manualPlaySaveFailed {
                Button("차단 상태 다시 저장") { appViewModel.persistManualPlay() }
                    .disabled(appViewModel.changingManualPlay)
            }
        } label: {
            if appViewModel.changingManualPlay {
                Text(verbatim: "직접 플레이 전환 중")
            } else if appViewModel.manualPlaySaveFailed {
                Text(verbatim: "이번 실행에서만 차단")
            } else if appViewModel.manualPlay {
                Label("직접 플레이 중", systemImage: "gamecontroller.fill")
                    .labelStyle(.titleAndIcon)
            } else {
                Label("MAA", systemImage: "gamecontroller")
                    .labelStyle(.iconOnly)
            }
        }

        Settings {
            TabView {
                ConnectionSettingsView()
                    .disabled(appViewModel.unattended.running)
                    .tabItem {
                        Label("连接设置", systemImage: "rectangle.connected.to.line.below")
                    }

                GameSettingsView()
                    .disabled(appViewModel.unattended.running)
                    .tabItem {
                        Label("游戏设置", systemImage: "gamecontroller")
                    }

                UpdaterSettingsView(updater: updaterController.updater)
                    .tabItem {
                        Label("更新设置", systemImage: "square.and.arrow.down")
                    }

                SystemSettingsView()
                    .tabItem {
                        Label("系统设置", systemImage: "wrench.adjustable")
                    }
            }
            .environmentObject(appViewModel)
            .frame(maxWidth: 360, minHeight: 240)
        }
    }
}

final class MaaUpdaterDelegate: NSObject, SPUUpdaterDelegate {
    @AppStorage("MaaUseBetaChannel") private var useBetaChannel = false

    func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        if useBetaChannel {
            return Set(["beta"])
        } else {
            return Set()
        }
    }
}

private class AppDelegate: NSObject, NSApplicationDelegate {
    fileprivate var keepManualPlayMenu: (() -> Bool)?
    fileprivate var beforeTermination: ((Bool) async -> Void)?
    private var terminationTask: Task<Void, Never>?

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let beforeTermination else { return .terminateNow }
        if terminationTask != nil { return .terminateLater }

        let reason = NSAppleEventManager.shared().currentAppleEvent?.paramDescriptor(forKeyword: AEKeyword(kAEQuitReason))?.enumCodeValue
        let systemLogout = [kAEShutDown, kAERestart, kAEReallyLogOut, kAELogOut].contains { reason == OSType($0) }
        terminationTask = Task {
            await beforeTermination(systemLogout)
            sender.reply(toApplicationShouldTerminate: true)
        }

        return .terminateLater
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        keepManualPlayMenu?() != true
    }
}
