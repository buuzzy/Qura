import AppKit
import Carbon.HIToolbox

/// Register only Control-Option-Q. No keyboard tap, key logging or input monitor.
@MainActor final class StopShortcut {
    private var handler: EventHandlerRef?
    private var hotKey: EventHotKeyRef?
    private static weak var owner: StopShortcut?
    private var action: (() -> Void)?

    func install(_ stop: @escaping () -> Void) -> Bool {
        remove()
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        guard InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            guard let event else { return OSStatus(eventNotHandledErr) }
            var received = EventHotKeyID(signature: 0, id: 0)
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, numericCast(MemoryLayout<EventHotKeyID>.size), nil, &received) == noErr,
                  received.signature == 0x51757261, received.id == 1 else { return OSStatus(eventNotHandledErr) }
            DispatchQueue.main.async { StopShortcut.owner?.action?() }
            return noErr
        }, 1, &spec, nil, &handler) == noErr else { return false }
        let key = EventHotKeyID(signature: 0x51757261, id: 1)
        guard RegisterEventHotKey(UInt32(kVK_ANSI_Q), UInt32(controlKey | optionKey), key,
                                  GetApplicationEventTarget(), 0, &hotKey) == noErr else {
            remove(); return false
        }
        Self.owner = self; action = stop
        return true
    }
    func remove() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
        if Self.owner === self { Self.owner = nil }
        hotKey = nil; handler = nil; action = nil
    }
}
