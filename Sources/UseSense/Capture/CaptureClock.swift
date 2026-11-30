import Foundation

/// Boot-clock hygiene for everything that leaves the device.
///
/// The host clock (`CACurrentMediaTime`, `mach_absolute_time`, camera
/// presentation times, `CMLogItem.timestamp`) counts seconds since the device
/// booted. Apple's required-reason rules for the System Boot Time API
/// (NSPrivacyAccessedAPICategorySystemBootTime, reason 35F9.1) allow it only
/// for measuring time between events on the device: neither the value nor
/// anything derived from it may be sent off the device.
///
/// So the SDK only ever uploads differences: a time relative to a capture
/// origin that was itself read on the same clock. Never an absolute reading.
enum CaptureClock {
    /// Milliseconds from `origin` to `host`, both on the host clock, floored
    /// at 0. The result is a duration, safe to send.
    static func ms(host: CFTimeInterval, origin: CFTimeInterval) -> Int {
        let ms = ((host - origin) * 1000).rounded()
        guard ms.isFinite, ms > 0 else { return 0 }
        return Int(ms)
    }
}
