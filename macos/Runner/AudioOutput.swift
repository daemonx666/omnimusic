import CoreAudio
import Foundation

/// Listen on the main queue so the channel, default device and jack
/// subscriptions change together. Core Audio retains each listener block.
final class AudioOutput {
  typealias Route = [String: String]
  var onChange: ((Route?) -> Void)?
  private let system = AudioObjectID(kAudioObjectSystemObject)
  private var device = AudioObjectID(kAudioObjectUnknown)
  private var listeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

  init() {
    observe(system, kAudioHardwarePropertyDefaultOutputDevice)
  }

  deinit { unsubscribe() }

  private func address(_ selector: AudioObjectPropertySelector,
                       _ scope: AudioObjectPropertyScope) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
  }

  private func number(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                      _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32 {
    var property = address(selector, scope)
    var value: UInt32 = 0
    var size = UInt32(MemoryLayout.size(ofValue: value))
    guard AudioObjectGetPropertyData(object, &property, 0, nil, &size, &value) == noErr else { return 0 }
    return value
  }

  private func string(_ selector: AudioObjectPropertySelector) -> String {
    var property = address(selector, kAudioObjectPropertyScopeGlobal)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout.size(ofValue: value))
    guard AudioObjectGetPropertyData(device, &property, 0, nil, &size, &value) == noErr,
          let value = value else { return "" }
    return value.takeRetainedValue() as String
  }

  private func observe(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                       _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) {
    var property = address(selector, scope)
    let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
      guard let self = self else { return }
      self.onChange?(self.current())
    }
    if AudioObjectHasProperty(object, &property),
       AudioObjectAddPropertyListenerBlock(object, &property, .main, listener) == noErr {
      listeners.append((object, property, listener))
    }
  }

  private func unsubscribe(deviceOnly: Bool = false) {
    listeners.removeAll { item in
      if deviceOnly && item.0 == system { return false }
      var property = item.1
      AudioObjectRemovePropertyListenerBlock(item.0, &property, .main, item.2)
      return true
    }
  }

  func current() -> Route? {
    let next = number(system, kAudioHardwarePropertyDefaultOutputDevice)
    let output = kAudioDevicePropertyScopeOutput
    if next != device {
      unsubscribe(deviceOnly: true)
      device = next
      if next != kAudioObjectUnknown {
        observe(next, kAudioDevicePropertyDataSource, output)
        observe(next, kAudioDevicePropertyJackIsConnected, output)
        observe(next, kAudioObjectPropertyName)
      }
    }
    guard device != kAudioObjectUnknown else { return nil }
    let name = string(kAudioObjectPropertyName)
    let uid = string(kAudioDevicePropertyDeviceUID)
    let kind: String
    switch number(device, kAudioDevicePropertyTransportType) {
    case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: kind = "bluetooth"
    case kAudioDeviceTransportTypeUSB: kind = "usb"
    case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: kind = "display"
    case kAudioDeviceTransportTypeAirPlay: kind = "airplay"
    case kAudioDeviceTransportTypeBuiltIn:
      let headphones = number(device, kAudioDevicePropertyJackIsConnected, output) != 0 ||
        number(device, kAudioDevicePropertyDataSource, output) == 0x6864706e || // 'hdpn'
        uid.lowercased().contains("headphone")
      kind = headphones ? "wired" : "speaker"
    default: kind = "output"
    }
    // A built-in jack and speaker can share the same device UID.
    return ["name": name, "kind": kind, "id": uid.isEmpty ? "" : "mac:\(uid):\(kind)"]
  }
}
