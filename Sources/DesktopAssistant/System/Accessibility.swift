import AppKit
import ApplicationServices

/// Thin helpers over the Accessibility C API.
extension AXUIElement {
    static func application(_ pid: pid_t) -> AXUIElement {
        let element = AXUIElementCreateApplication(pid)
        // An unresponsive app must not stall the assistant or its Stop button.
        AXUIElementSetMessagingTimeout(element, 0.8)
        return element
    }

    func value(_ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(self, attribute as CFString, &value) == .success ? value : nil
    }

    func string(_ attribute: String) -> String? { (value(attribute) as? String).flatMap { $0.isEmpty ? nil : $0 } }
    func bool(_ attribute: String) -> Bool? { value(attribute) as? Bool }

    func element(_ attribute: String) -> AXUIElement? {
        guard let value = value(attribute), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    func elements(_ attribute: String) -> [AXUIElement] { value(attribute) as? [AXUIElement] ?? [] }

    @discardableResult
    func set(_ attribute: String, _ value: CFTypeRef) -> Bool { AXUIElementSetAttributeValue(self, attribute as CFString, value) == .success }

    func isSettable(_ attribute: String) -> Bool {
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(self, attribute as CFString, &settable) == .success && settable.boolValue
    }

    func hitTest(_ point: CGPoint) -> AXUIElement? {
        var element: AXUIElement?
        return AXUIElementCopyElementAtPosition(self, Float(point.x), Float(point.y), &element) == .success ? element : nil
    }

    var frame: CGRect? {
        guard let position = value(kAXPositionAttribute), let size = value(kAXSizeAttribute) else { return nil }
        var origin = CGPoint.zero, extent = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &origin), AXValueGetValue(size as! AXValue, .cgSize, &extent) else { return nil }
        return CGRect(origin: origin, size: extent)
    }

    func setFrame(_ frame: CGRect) -> Bool {
        var origin = frame.origin, size = frame.size
        guard let position = AXValueCreate(.cgPoint, &origin), let extent = AXValueCreate(.cgSize, &size) else { return false }
        // Size, move, size again: some apps clamp the first resize to the old position.
        set(kAXSizeAttribute, extent)
        return set(kAXPositionAttribute, position) && set(kAXSizeAttribute, extent)
    }
}
