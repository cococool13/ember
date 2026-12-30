import Foundation

enum NightShift {
    /// One connection for as long as Ember runs.
    private static let client: NSObject? = {
        dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_LAZY)
        return (NSClassFromString("CBBlueLightClient") as? NSObject.Type)?.init()
    }()

    static func disable() {
        let selector = NSSelectorFromString("setEnabled:")
        guard let client, client.responds(to: selector) else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(client.method(for: selector), to: Setter.self)(client, selector, false)
    }

    /// Calls `handler` on the main thread when somebody, or its own schedule, turns Night Shift on.
    static func whenTurnedOn(_ handler: @escaping @MainActor () -> Void) {
        let selector = NSSelectorFromString("setStatusNotificationBlock:")
        guard let client, client.responds(to: selector) else { return }
        let block: @convention(block) () -> Void = {
            // Turning it off is announced too.
            guard isOn else { return }
            Task { @MainActor in handler() }
        }
        client.perform(selector, with: block)
    }

    private static var isOn: Bool {
        let selector = NSSelectorFromString("getBlueLightStatus:")
        guard let client, client.responds(to: selector) else { return false }
        typealias Getter = @convention(c) (AnyObject, Selector, UnsafeMutableRawPointer) -> Bool
        // 40 bytes: active, enabled, sunSchedulePermitted, then the schedule.
        var status = [UInt8](repeating: 0, count: 64)
        return unsafeBitCast(client.method(for: selector), to: Getter.self)(client, selector, &status) && status[1] != 0
    }
}
