import CoreAudio
import Foundation
import os

struct AudioOutput: Identifiable, Equatable, Sendable {
  let uid: String
  let name: String
  let deviceID: UInt32
  var id: String { uid }
}

struct AudioSnapshot: Equatable, Sendable {
  var outputs: [AudioOutput]
  var selectedUID: String?
  var volume: Double?
  var canSetVolume: Bool
  var isMuted: Bool?
  var canSelectOutput: Bool

  static let empty = AudioSnapshot(
    outputs: [], selectedUID: nil, volume: nil, canSetVolume: false, isMuted: nil,
    canSelectOutput: false)
  static let sample = AudioSnapshot(
    outputs: [
      AudioOutput(uid: "preview-speakers", name: "Mac Speakers", deviceID: 1),
      AudioOutput(uid: "preview-headphones", name: "Headphones", deviceID: 2),
    ], selectedUID: "preview-speakers", volume: 0.55, canSetVolume: true, isMuted: false,
    canSelectOutput: true)

  var selected: AudioOutput? { outputs.first { $0.uid == selectedUID } }
  var isValid: Bool {
    let unique = Set(outputs.map(\.uid)).count == outputs.count
    let validVolume = volume.map { $0.isFinite && (0...1).contains($0) } ?? true
    return unique && outputs.allSatisfy { !$0.uid.isEmpty && !$0.name.isEmpty }
      && (selectedUID == nil || selected != nil)
      && validVolume
      && (!canSetVolume || (selected != nil && volume != nil))
  }
}

/// A mute reading paired with a writer for the device it came from.
struct AudioMuteTarget: Sendable {
  let isMuted: Bool
  let setMuted: @Sendable (Bool) async -> String?
}

/// Per-channel hardware loses its relative levels when all the channels reach zero.
struct AudioVolumeBalance {
  private var beforeSilence: [String: [UInt32: Double]] = [:]

  mutating func apply(
    _ value: Double, uid: String, levels: [UInt32: Double], write: (UInt32, Double) -> Bool
  ) -> Bool {
    let reference: [UInt32: Double]
    if levels.values.max() == 0, let previous = beforeSilence[uid], previous.keys == levels.keys {
      reference = previous
    } else {
      reference = levels
    }
    let peak = reference.values.max() ?? 0
    var written: [(UInt32, Double)] = []
    for (channel, oldLevel) in levels.sorted(by: { $0.key < $1.key }) {
      let scaled = peak > 0 ? value * (reference[channel] ?? oldLevel) / peak : value
      guard write(channel, scaled) else {
        for (channel, oldLevel) in written { _ = write(channel, oldLevel) }
        return false
      }
      written.append((channel, oldLevel))
    }
    beforeSilence[uid] = value == 0 && levels.count > 1 && peak > 0 ? reference : nil
    return true
  }
}

/// Public HAL properties only. Reading and installing listeners never changes audio settings.
enum AudioSystem {
  private static let system = AudioObjectID(kAudioObjectSystemObject)
  private static let balance = OSAllocatedUnfairLock(initialState: AudioVolumeBalance())

  static func read() -> AudioSnapshot? {
    guard let outputs = outputs(),
      let selectedID = uint32(system, kAudioHardwarePropertyDefaultOutputDevice)
    else { return nil }
    let selected = outputs.first { $0.deviceID == selectedID }
    let controls = selected.map { volumeControls($0.deviceID) } ?? []
    let values = controls.map(\.value)
    return AudioSnapshot(
      outputs: outputs, selectedUID: selected?.uid, volume: values.max(),
      canSetVolume: !controls.isEmpty && controls.allSatisfy(\.settable),
      isMuted: selected.flatMap { muted($0.deviceID) },
      canSelectOutput: settable(system, kAudioHardwarePropertyDefaultOutputDevice))
  }

  static func selectOutput(_ uid: String) -> String? {
    guard let device = outputs()?.first(where: { $0.uid == uid }) else {
      return "That output is no longer connected. Refresh and choose another device."
    }
    guard settable(system, kAudioHardwarePropertyDefaultOutputDevice) else {
      return "macOS cannot change the output here. Open Sound Settings."
    }
    var address = address(kAudioHardwarePropertyDefaultOutputDevice)
    var requested = AudioDeviceID(device.deviceID)
    let status = AudioObjectSetPropertyData(
      system, &address, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &requested)
    return status == noErr
      ? nil : "The output could not be changed. Refresh or open Sound Settings."
  }

  static func setVolume(_ uid: String, value: Double) -> String? {
    guard value.isFinite, (0...1).contains(value) else {
      return "Choose a volume between 0 and 100 percent."
    }
    guard let device = outputs()?.first(where: { $0.uid == uid }),
      uint32(system, kAudioHardwarePropertyDefaultOutputDevice) == device.deviceID
    else {
      return "The output changed or disconnected. Refresh and try again."
    }
    let controls = volumeControls(device.deviceID)
    guard !controls.isEmpty, controls.allSatisfy(\.settable) else {
      return "Adjust volume on this device."
    }
    let levels = Dictionary(uniqueKeysWithValues: controls.map { ($0.element, $0.value) })
    let applied = balance.withLock { balance in
      balance.apply(value, uid: uid, levels: levels) { element, level in
        var scalar = Float32(level)
        var property = address(
          kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput, element: element
        )
        return AudioObjectSetPropertyData(
          device.deviceID, &property, 0, nil, UInt32(MemoryLayout<Float32>.size), &scalar) == noErr
      }
    }
    return applied ? nil : "The volume could not be changed. Refresh or adjust it on this device."
  }

  static func prepareMute() -> AudioMuteTarget? {
    guard let device = uint32(system, kAudioHardwarePropertyDefaultOutputDevice),
      let uid = string(device, kAudioDevicePropertyDeviceUID)
    else { return nil }
    let controls = muteControls(device)
    guard !controls.isEmpty,
      controls.allSatisfy({ control in
        settable(
          device, kAudioDevicePropertyMute, scope: kAudioDevicePropertyScopeOutput,
          element: control.element)
      })
    else { return nil }
    return AudioMuteTarget(isMuted: controls.allSatisfy(\.muted)) { enabled in
      await Task.detached { setMuted(enabled, device: device, uid: uid) }.value
    }
  }

  private static func setMuted(_ enabled: Bool, device: AudioDeviceID, uid: String) -> String? {
    let routeChanged =
      "The output changed before mute was confirmed. Try again on the current output."
    guard uint32(system, kAudioHardwarePropertyDefaultOutputDevice) == device,
      string(device, kAudioDevicePropertyDeviceUID) == uid
    else { return routeChanged }
    let controls = muteControls(device)
    guard !controls.isEmpty else { return "Mute is unavailable on this output." }
    var changed: [MuteControl] = []
    for control in controls where control.muted != enabled {
      guard writeMute(enabled, device: device, element: control.element) else {
        // Restore only the channels already changed on this device.
        if string(device, kAudioDevicePropertyDeviceUID) == uid {
          for previous in changed {
            _ = writeMute(previous.muted, device: device, element: previous.element)
          }
        }
        return "The output could not be muted or unmuted. Refresh or open Sound Settings."
      }
      changed.append(control)
    }
    return uint32(system, kAudioHardwarePropertyDefaultOutputDevice) == device ? nil : routeChanged
  }

  private static func writeMute(
    _ enabled: Bool, device: AudioDeviceID, element: AudioObjectPropertyElement
  ) -> Bool {
    var property = address(
      kAudioDevicePropertyMute, scope: kAudioDevicePropertyScopeOutput, element: element)
    var value: UInt32 = enabled ? 1 : 0
    return AudioObjectSetPropertyData(
      device, &property, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr
  }

  private static func outputs() -> [AudioOutput]? {
    guard let devices = uint32Array(system, kAudioHardwarePropertyDevices) else { return nil }
    return devices.compactMap { device in
      guard uint32(device, kAudioDevicePropertyDeviceIsAlive) == 1,
        let streams = uint32Array(
          device, kAudioDevicePropertyStreams, scope: kAudioDevicePropertyScopeOutput),
        !streams.isEmpty,
        uint32(
          device, kAudioDevicePropertyDeviceCanBeDefaultDevice,
          scope: kAudioDevicePropertyScopeOutput) == 1,
        let uid = string(device, kAudioDevicePropertyDeviceUID), !uid.isEmpty
      else { return nil }
      let name = string(device, kAudioObjectPropertyName) ?? "Audio Output"
      return AudioOutput(uid: uid, name: name.isEmpty ? "Audio Output" : name, deviceID: device)
    }.sorted {
      let comparison = $0.name.localizedCaseInsensitiveCompare($1.name)
      return comparison == .orderedSame ? $0.uid < $1.uid : comparison == .orderedAscending
    }
  }

  private struct VolumeControl {
    let element: AudioObjectPropertyElement
    let value: Double
    let settable: Bool
  }

  private static func volumeControls(_ device: AudioDeviceID) -> [VolumeControl] {
    func control(_ element: AudioObjectPropertyElement) -> VolumeControl? {
      guard
        let scalar = float32(
          device, kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput,
          element: element), scalar.isFinite, (0...1).contains(scalar)
      else { return nil }
      return VolumeControl(
        element: element, value: Double(scalar),
        settable: settable(
          device, kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput,
          element: element))
    }
    if let master = control(kAudioObjectPropertyElementMain) { return [master] }
    return channelControls(device, read: control)
  }

  private struct MuteControl {
    let element: AudioObjectPropertyElement
    let muted: Bool
  }

  private static func muteControls(_ device: AudioDeviceID) -> [MuteControl] {
    func control(_ element: AudioObjectPropertyElement) -> MuteControl? {
      guard
        let value = uint32(
          device, kAudioDevicePropertyMute, scope: kAudioDevicePropertyScopeOutput, element: element
        )
      else { return nil }
      return MuteControl(element: element, muted: value != 0)
    }
    if let master = control(kAudioObjectPropertyElementMain) { return [master] }
    return channelControls(device, read: control)
  }

  /// Device-wide controls must cover all output channels, including separate streams on
  /// an aggregate output. A missing control makes the corresponding operation unavailable.
  private static func channelControls<Control>(
    _ device: AudioDeviceID, read: (AudioObjectPropertyElement) -> Control?
  ) -> [Control] {
    guard
      let streams = uint32Array(
        device, kAudioDevicePropertyStreams, scope: kAudioDevicePropertyScopeOutput),
      !streams.isEmpty
    else { return [] }
    return channelControls(streams: streams, channelRange: outputChannelRange, read: read)
  }

  static func channelControls<Control>(
    streams: [UInt32], channelRange: (UInt32) -> Range<UInt32>?,
    read: (AudioObjectPropertyElement) -> Control?
  ) -> [Control] {
    var controls: [Control] = []
    var seen = Set<UInt32>()
    for stream in streams {
      guard let range = channelRange(stream) else { return [] }
      for channel in range where seen.insert(channel).inserted {
        guard let control = read(channel) else { return [] }
        controls.append(control)
      }
    }
    return controls
  }

  private static func outputChannelRange(_ stream: UInt32) -> Range<UInt32>? {
    var property = address(kAudioStreamPropertyVirtualFormat)
    var format = AudioStreamBasicDescription()
    var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    guard AudioObjectGetPropertyData(stream, &property, 0, nil, &size, &format) == noErr,
      size == MemoryLayout<AudioStreamBasicDescription>.size,
      let first = uint32(stream, kAudioStreamPropertyStartingChannel), first > 0,
      format.mChannelsPerFrame > 0, format.mChannelsPerFrame <= UInt32.max - first
    else { return nil }
    return first..<(first + format.mChannelsPerFrame)
  }

  private static func muted(_ device: AudioDeviceID) -> Bool? {
    let controls = muteControls(device)
    return controls.isEmpty ? nil : controls.allSatisfy(\.muted)
  }

  private static func address(
    _ selector: AudioObjectPropertySelector,
    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
    element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
  ) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
  }

  private static func settable(
    _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
    element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
  ) -> Bool {
    var property = address(selector, scope: scope, element: element)
    var writable: DarwinBoolean = false
    return AudioObjectHasProperty(object, &property)
      && AudioObjectIsPropertySettable(object, &property, &writable) == noErr && writable.boolValue
  }

  private static func uint32(
    _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
    element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
  ) -> UInt32? {
    var property = address(selector, scope: scope, element: element)
    var size = UInt32(MemoryLayout<UInt32>.size)
    var value: UInt32 = 0
    guard AudioObjectGetPropertyData(object, &property, 0, nil, &size, &value) == noErr,
      size == MemoryLayout<UInt32>.size
    else { return nil }
    return value
  }

  private static func float32(
    _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
    scope: AudioObjectPropertyScope, element: AudioObjectPropertyElement
  ) -> Float32? {
    var property = address(selector, scope: scope, element: element)
    var size = UInt32(MemoryLayout<Float32>.size)
    var value: Float32 = 0
    guard AudioObjectGetPropertyData(object, &property, 0, nil, &size, &value) == noErr,
      size == MemoryLayout<Float32>.size
    else { return nil }
    return value
  }

  private static func uint32Array(
    _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
  ) -> [UInt32]? {
    var property = address(selector, scope: scope)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(object, &property, 0, nil, &size) == noErr,
      size % UInt32(MemoryLayout<UInt32>.stride) == 0
    else { return nil }
    if size == 0 { return [] }
    var values = [UInt32](repeating: 0, count: Int(size) / MemoryLayout<UInt32>.stride)
    let status = values.withUnsafeMutableBytes { buffer in
      AudioObjectGetPropertyData(object, &property, 0, nil, &size, buffer.baseAddress!)
    }
    guard status == noErr, size % UInt32(MemoryLayout<UInt32>.stride) == 0,
      Int(size) <= values.count * MemoryLayout<UInt32>.stride
    else {
      return nil
    }
    return Array(values.prefix(Int(size) / MemoryLayout<UInt32>.stride))
  }

  private static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector)
    -> String?
  {
    var property = address(selector)
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    var value: Unmanaged<CFString>?
    guard AudioObjectGetPropertyData(object, &property, 0, nil, &size, &value) == noErr,
      let value
    else { return nil }
    return value.takeRetainedValue() as String
  }
}

/// The lock protects registrations and teardown; callbacks capture only a Sendable change handler.
final class AudioSystemObservation: @unchecked Sendable {
  private struct Listener {
    let object: AudioObjectID
    var address: AudioObjectPropertyAddress
    let block: AudioObjectPropertyListenerBlock
  }

  private let lock = NSLock()
  private let queue = DispatchQueue(label: "com.user.toggledeck.audio-observation")
  private let changed: @Sendable () -> Void
  private var systemListeners: [Listener] = []
  private var deviceListeners: [Listener] = []
  private var selectedDevice: UInt32?
  private var stopped = false

  init(changed: @escaping @Sendable () -> Void) {
    self.changed = changed
    for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice] {
      if let listener = add(
        AudioObjectID(kAudioObjectSystemObject), selector: selector,
        scope: kAudioObjectPropertyScopeGlobal, element: kAudioObjectPropertyElementMain)
      {
        systemListeners.append(listener)
      }
    }
  }

  func observeDevice(_ device: UInt32?) {
    lock.lock()
    defer { lock.unlock() }
    guard !stopped, selectedDevice != device else { return }
    remove(deviceListeners)
    deviceListeners = []
    selectedDevice = device
    guard let device else { return }
    if let alive = add(
      device, selector: kAudioDevicePropertyDeviceIsAlive, scope: kAudioObjectPropertyScopeGlobal,
      element: kAudioObjectPropertyElementMain)
    {
      deviceListeners.append(alive)
    }
    for selector in [kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyMute] {
      if let listener = add(
        device, selector: selector, scope: kAudioDevicePropertyScopeOutput,
        element: kAudioObjectPropertyElementWildcard)
      {
        deviceListeners.append(listener)
      }
    }
  }

  func stop() {
    lock.lock()
    defer { lock.unlock() }
    guard !stopped else { return }
    stopped = true
    remove(systemListeners + deviceListeners)
    systemListeners = []
    deviceListeners = []
  }

  deinit { stop() }

  private func add(
    _ object: AudioObjectID, selector: AudioObjectPropertySelector,
    scope: AudioObjectPropertyScope, element: AudioObjectPropertyElement
  ) -> Listener? {
    var property = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    let changed = changed
    let block: AudioObjectPropertyListenerBlock = { _, _ in changed() }
    guard AudioObjectAddPropertyListenerBlock(object, &property, queue, block) == noErr else {
      return nil
    }
    return Listener(object: object, address: property, block: block)
  }

  private func remove(_ listeners: [Listener]) {
    for var listener in listeners {
      _ = AudioObjectRemovePropertyListenerBlock(
        listener.object, &listener.address, queue, listener.block)
    }
  }
}
