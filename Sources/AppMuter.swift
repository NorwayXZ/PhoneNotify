import Foundation
import CoreAudio
import AudioToolbox

// Silence individual apps that won't pause (live streams, Electron players such as Douyin) with a
// Core Audio process tap whose mute behaviour drops that process's output (macOS 14.2+).
// The tap sits in a private aggregate device that is kept running, so the mute is in effect until we
// destroy it. Needs "System Audio Recording" permission (asked once, at launch).

enum AppMuter {
    private struct Entry { let tap: AudioObjectID; let agg: AudioObjectID; let proc: AudioDeviceIOProcID? }
    private static var entries: [Entry] = []
    private static let q = DispatchQueue(label: "appmuter")
    static var isActive: Bool { q.sync { !entries.isEmpty } }


    /// Mute the given audio process objects. Returns false if Core Audio refused (usually: no permission).
    @discardableResult
    static func mute(_ objs: [AudioObjectID]) -> Bool {
        guard #available(macOS 14.2, *), !objs.isEmpty else { return false }
        return q.sync {
            let desc = CATapDescription(stereoMixdownOfProcesses: objs)
            desc.name = "PhoneNotify mute"
            desc.isPrivate = true
            desc.muteBehavior = .muted
            var tap = AudioObjectID(kAudioObjectUnknown)
            let st = AudioHardwareCreateProcessTap(desc, &tap)
            guard st == noErr, tap != kAudioObjectUnknown else { log("appmute: create tap failed \(st)"); return false }
            var aggDesc: [String: Any] = [
                kAudioAggregateDeviceNameKey: "PhoneNotify Mute",
                kAudioAggregateDeviceUIDKey: "com.norway.phonenotify.mute.\(UUID().uuidString)",
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: desc.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]],
            ]
            if let out = defaultOutputUID() {
                aggDesc[kAudioAggregateDeviceMainSubDeviceKey] = out
                aggDesc[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: out]]
            }
            var agg = AudioObjectID(kAudioObjectUnknown)
            guard AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &agg) == noErr else {
                log("appmute: aggregate failed"); AudioHardwareDestroyProcessTap(tap); return false
            }
            var proc: AudioDeviceIOProcID?
            AudioDeviceCreateIOProcIDWithBlock(&proc, agg, nil) { _, _, _, _, _ in }
            if let proc { AudioDeviceStart(agg, proc) }
            entries.append(Entry(tap: tap, agg: agg, proc: proc))
            log("appmute: muted \(objs.count) audio process(es)")
            return true
        }
    }

    static func unmuteAll() {
        guard #available(macOS 14.2, *) else { return }
        q.sync {
            for e in entries {
                if let p = e.proc { AudioDeviceStop(e.agg, p); AudioDeviceDestroyIOProcID(e.agg, p) }
                AudioHardwareDestroyAggregateDevice(e.agg)
                AudioHardwareDestroyProcessTap(e.tap)
            }
            if !entries.isEmpty { log("appmute: restored \(entries.count) tap(s)") }
            entries = []
        }
    }

    /// Trigger the one-time "System Audio Recording" permission prompt while the user is at the Mac.
    static func requestPermission() {
        guard #available(macOS 14.2, *) else { return }
        q.async {
            let desc = CATapDescription(stereoMixdownOfProcesses: [])
            desc.isPrivate = true; desc.muteBehavior = .unmuted
            var tap = AudioObjectID(kAudioObjectUnknown)
            let st = AudioHardwareCreateProcessTap(desc, &tap)
            if st == noErr { AudioHardwareDestroyProcessTap(tap) }
            log("appmute: permission probe status=\(st)")
        }
    }

    private static func defaultOutputUID() -> String? {
        var dev = AudioObjectID(0), size = UInt32(MemoryLayout<AudioObjectID>.size)
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &dev) == noErr else { return nil }
        var uid: Unmanaged<CFString>?; size = UInt32(MemoryLayout<CFString?>.size)
        a.mSelector = kAudioDevicePropertyDeviceUID
        guard AudioObjectGetPropertyData(dev, &a, 0, nil, &size, &uid) == noErr else { return nil }
        return uid?.takeRetainedValue() as String?
    }
}
