// FineTuneTests/AudioEngineTapRoutingTests.swift
//
// Taps move between devices one at a time, so the target can change while earlier moves are
// still running. Whatever the order, every tap must end up on the device the engine reports.

import Testing
import Foundation
import AppKit
import AudioToolbox
@testable import FineTune

@Suite("AudioEngine — tap routing")
@MainActor
struct AudioEngineTapRoutingTests {
    private let usb = AudioDevice(id: 99, uid: "uid-usb", name: "USB Mixer", icon: nil, supportsAutoEQ: false)
    private let speakers = AudioDevice(id: 100, uid: "uid-speakers", name: "Speakers", icon: nil, supportsAutoEQ: false)

    private final class TapBox { var taps: [RecordingProcessTapController] = [] }

    private struct Rig {
        let engine: AudioEngine
        let volume: MockDeviceVolumeProviding
        let devices: MockAudioDeviceMonitor
        let processes: StubProcessMonitor
        let apps: [AudioApp]
        let box: TapBox

        /// The latest tap created for each app.
        @MainActor var taps: [RecordingProcessTapController] {
            apps.compactMap { app in box.taps.last { $0.app.id == app.id } }
        }
    }

    private func makeRig(appCount: Int = 4) -> Rig {
        let settings = SettingsManager(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString))
        var appSettings = settings.appSettings
        appSettings.showDeviceDisconnectAlerts = false
        settings.updateAppSettings(appSettings)
        settings.ensureDeviceInPriority(usb.uid)
        settings.ensureDeviceInPriority(speakers.uid)

        let devices = MockAudioDeviceMonitor()
        devices.addOutputDevice(usb)
        devices.addOutputDevice(speakers)
        let volume = MockDeviceVolumeProviding(deviceMonitor: devices)
        volume.defaultDeviceUID = usb.uid

        let processes = StubProcessMonitor()
        processes.activeApps = (1...appCount).map {
            AudioApp(id: pid_t(1000 + $0), processObjectIDs: [], name: "App \($0)", icon: NSImage(), bundleID: "com.test.app\($0)")
        }
        let permission = AudioRecordingPermission()
        permission.status = .authorized

        let box = TapBox()
        let engine = AudioEngine(
            permission: permission,
            settingsManager: settings,
            autoEQProfileManager: AutoEQProfileManager(),
            deviceProvider: devices,
            processMonitor: processes,
            deviceVolumeMonitor: volume,
            tapFactory: { app, uids, _ in
                let tap = RecordingProcessTapController(app: app, deviceUIDs: uids)
                tap.switchDuration = .milliseconds(20)
                box.taps.append(tap)
                return tap
            },
            isAlive: { _ in true },
            startMonitorsAutomatically: false
        )
        engine.applyPersistedSettings()
        return Rig(engine: engine, volume: volume, devices: devices, processes: processes, apps: processes.activeApps, box: box)
    }

    private func makeDefault(_ device: AudioDevice, in rig: Rig) {
        rig.volume.defaultDeviceUID = device.uid
        _ = rig.engine.setDefaultOutputDevice(device.id)
    }

    /// Waits until every tap has stayed on `device` for a while. One look isn't enough: a move
    /// that is still running can take a tap away again.
    private func expectSettled(_ rig: Rig, on device: AudioDevice) async throws {
        let target = Array(repeating: [device.uid], count: rig.apps.count)
        var stableChecks = 0
        for _ in 0..<500 where stableChecks < 15 {
            try await Task.sleep(for: .milliseconds(20))
            stableChecks = rig.taps.map(\.currentDeviceUIDs) == target ? stableChecks + 1 : 0
        }
        #expect(rig.taps.map(\.currentDeviceUIDs) == target)
        #expect(stableChecks == 15)
    }

    @Test("A device that drops out and comes straight back gets every tap back")
    func quickReconnect() async throws {
        let rig = makeRig()
        #expect(rig.taps.count == 4)

        rig.devices.onDeviceDisconnected?(usb.uid, usb.name)
        makeDefault(speakers, in: rig)
        try await Task.sleep(for: .milliseconds(10))
        makeDefault(usb, in: rig)
        try await expectSettled(rig, on: usb)

        #expect(rig.apps.allSatisfy { rig.engine.getDeviceUID(for: $0) == usb.uid })
    }

    @Test("A tap whose device is back before its turn is rebuilt, not skipped")
    func rebuildsAfterInstantReconnect() async throws {
        let rig = makeRig()
        rig.devices.onDeviceDisconnected?(usb.uid, usb.name)
        makeDefault(usb, in: rig)
        for _ in 0..<500 where rig.taps.contains(where: { $0.rebuildCount == 0 }) {
            try await Task.sleep(for: .milliseconds(20))
        }

        try await expectSettled(rig, on: usb)
        #expect(rig.taps.map(\.rebuildCount) == [1, 1, 1, 1])
    }

    @Test("Switching back and forth ends on the last choice", arguments: [5, 30, 50])
    func rapidSwitching(gapMs: Int) async throws {
        let rig = makeRig()
        for device in [speakers, usb, speakers, usb, speakers] {
            makeDefault(device, in: rig)
            try await Task.sleep(for: .milliseconds(gapMs))
        }
        try await expectSettled(rig, on: speakers)
    }

    @Test("Audible apps are moved before silent ones")
    func audibleFirst() async throws {
        let rig = makeRig()
        let audible = rig.apps[3]
        rig.processes.streamingPIDs = [audible.id]

        makeDefault(speakers, in: rig)
        while !rig.taps.contains(where: { $0.currentDeviceUIDs == [speakers.uid] }) {
            try await Task.sleep(for: .milliseconds(1))
        }

        #expect(rig.taps[3].currentDeviceUIDs == [speakers.uid])
        #expect(rig.taps[3].lastSwitchTreatedSourceAsSilent == false)
    }

    @Test("A tap that can't be moved is recreated on the new device")
    func failedMoveRecreates() async throws {
        let rig = makeRig(appCount: 2)
        let stuck = rig.taps[0]
        stuck.failsToSwitch = true

        makeDefault(speakers, in: rig)
        try await expectSettled(rig, on: speakers)

        #expect(stuck.events.contains(.invalidate))
        #expect(rig.taps[0] !== stuck)
    }

    @Test("Only taps that have been silent for a while are suspended, once")
    func suspendsIdleTaps() async {
        let rig = makeRig(appCount: 3)
        let (silent, streaming, neverPlayed) = (rig.taps[0], rig.taps[1], rig.taps[2])
        silent.isRendering = true
        streaming.isRendering = true
        rig.processes.streamingPIDs = [streaming.app.id]
        let start = Date()

        await rig.engine.suspendIdleTaps(now: start)
        await rig.engine.suspendIdleTaps(now: start.addingTimeInterval(20))
        #expect(silent.suspendCount == 0)

        await rig.engine.suspendIdleTaps(now: start.addingTimeInterval(31))
        await rig.engine.suspendIdleTaps(now: start.addingTimeInterval(33))
        #expect(silent.suspendCount == 1)
        #expect(streaming.suspendCount == 0)
        #expect(neverPlayed.suspendCount == 0)
    }

    @Test("Playing again restarts the wait")
    func playbackResetsIdleTime() async {
        let rig = makeRig(appCount: 1)
        let tap = rig.taps[0]
        tap.isRendering = true
        let start = Date()

        await rig.engine.suspendIdleTaps(now: start)
        rig.processes.streamingPIDs = [tap.app.id]
        await rig.engine.suspendIdleTaps(now: start.addingTimeInterval(20))
        rig.processes.streamingPIDs = []
        await rig.engine.suspendIdleTaps(now: start.addingTimeInterval(40))
        #expect(tap.suspendCount == 0)
        await rig.engine.suspendIdleTaps(now: start.addingTimeInterval(71))
        #expect(tap.suspendCount == 1)
    }
}
