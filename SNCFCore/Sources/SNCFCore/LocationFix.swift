import CoreLocation
import Observation
import os

/// One long-lived location client per process, shared by the widget, which needs a fix to pick a
/// station, and by the host app, which takes one at launch: asking for the permission is not asking
/// for a position, so without that the system often has nothing cached.
///
/// It has to be long-lived. A freshly created `CLLocationManager` answers `.notDetermined` until
/// locationd has replied to it, so reading the status off a throwaway manager — as this did — makes
/// an authorized process believe it has no permission. The status is now stored and kept up to date
/// by the delegate, and a fix is attempted whatever it says: the status only names the failure.
@MainActor
@Observable
public final class LocationFix: NSObject, CLLocationManagerDelegate {
    public static let shared = LocationFix()
    /// Read with: log show --last 5m --info --predicate 'subsystem == "trains-near-me"'
    public static let log = Logger(subsystem: "trains-near-me", category: "location")

    @ObservationIgnored private let manager = CLLocationManager()
    public private(set) var status: CLAuthorizationStatus

    private override init() {
        status = manager.authorizationStatus
        super.init()
        manager.delegate = self
        // Kilometre accuracy is enough between villages, not in a city where stations are 1 km apart.
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    /// macOS only ever grants "always" to a widget; iOS only ever grants "when in use".
    public var isAuthorized: Bool {        #if os(macOS)
        return status == .authorizedAlways
        #else
        return [.authorizedAlways, .authorizedWhenInUse].contains(status)
        #endif
    }

    #if DEBUG
    /// True while the screenshot script is driving the host app, which feeds a position through
    /// simctl: skip the permission alert that would otherwise sit on top of every captured screen.
    static var screenshotMode: Bool {
        ProcessInfo.processInfo.environment["SCREENSHOT_TAB"] != nil
    }
    #endif

    /// Only the host app can ask: an extension cannot show the prompt.
    public func requestAuthorization() {
        #if DEBUG
        // The screenshot script feeds a position through simctl and must not have the system
        // permission alert sitting on top of every captured screen.
        if Self.screenshotMode { return }
        #endif
        manager.requestWhenInUseAuthorization()
    }

    /// Within this, two stations a few hundred metres apart are still told apart.
    nonisolated static let preciseAccuracy: CLLocationAccuracy = 200
    /// Past this, a fix may be another town: no station beats the wrong one.
    nonisolated static let fallbackMaxAge: TimeInterval = 60 * 60

    /// With "Precise Location" off, every fix is a few kilometres wide: waiting for a better one is
    /// waiting for nothing.
    nonisolated static func isPrecise(_ location: CLLocation, reducedAccuracy: Bool) -> Bool {
        reducedAccuracy || (location.horizontalAccuracy >= 0 && location.horizontalAccuracy <= preciseAccuracy)
    }

    nonisolated static func isUsableCache(_ location: CLLocation, within age: TimeInterval, reducedAccuracy: Bool, now: Date = .now) -> Bool {
        location.timestamp.timeIntervalSince(now) > -age && isPrecise(location, reducedAccuracy: reducedAccuracy)
    }

    /// A negative accuracy marks an invalid fix.
    nonisolated static func moreAccurate(_ candidate: CLLocation, than best: CLLocation?) -> CLLocation? {
        guard candidate.horizontalAccuracy >= 0 else { return best }
        guard let best, best.horizontalAccuracy <= candidate.horizontalAccuracy else { return candidate }
        return best
    }

    nonisolated static func fallback(_ location: CLLocation?, now: Date = .now) -> CLLocation? {
        guard let location, location.timestamp.timeIntervalSince(now) > -fallbackMaxAge else { return nil }
        return location
    }

    /// The system's cached fix while it is fresh and precise enough, otherwise a live one. A widget
    /// gets about 30 s to build its timeline and a cold fix over Wi-Fi regularly needs ten of them, so
    /// the wait is long enough to succeed and short enough to leave time for the SNCF request. The first
    /// live update is often a coarse cell-tower estimate, so updates are read until one is precise,
    /// and the most accurate one seen so far answers when time runs out.
    public func current(cachedWithin: TimeInterval = 15 * 60, timeout: TimeInterval = 12) async -> CLLocation? {
        #if DEBUG
        // Screenshot mode: return the position simctl set, without CLLocationUpdate.liveUpdates(),
        // which would implicitly raise the permission alert over every captured screen.
        if Self.screenshotMode {
            return manager.location ?? CLLocation(latitude: 45.19149, longitude: 5.71454)
        }
        #endif
        let process = ProcessInfo.processInfo.processName
        // A refusal is the one status worth trusting early: locationd never reports it by mistake.
        if status == .denied || status == .restricted {
            Self.log.notice("\(process, privacy: .public): refused, status=\(self.status.rawValue, privacy: .public)")
            return nil
        }
        let reduced = manager.accuracyAuthorization == .reducedAccuracy
        if let cached = manager.location, Self.isUsableCache(cached, within: cachedWithin, reducedAccuracy: reduced) {
            Self.log.notice("\(process, privacy: .public): cached fix, \(Int(-cached.timestamp.timeIntervalSinceNow), privacy: .public)s old, ±\(Int(cached.horizontalAccuracy), privacy: .public)m")
            return cached
        }

        let started = Date.now
        let best = OSAllocatedUnfairLock<CLLocation?>(initialState: nil)
        let precise = await withTaskGroup(of: CLLocation?.self) { group in
            group.addTask {
                do {
                    for try await update in CLLocationUpdate.liveUpdates() {
                        guard let location = update.location else { continue }
                        best.withLock { $0 = Self.moreAccurate(location, than: $0) }
                        if Self.isPrecise(location, reducedAccuracy: reduced) { return location }
                    }
                } catch {}
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(timeout))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        let live = precise ?? best.withLock { $0 }
        let fallback = Self.fallback(manager.location)
        Self.log.notice("""
            \(process, privacy: .public): status=\(self.status.rawValue, privacy: .public) \
            live=\(live.map { Int($0.horizontalAccuracy) } ?? -1, privacy: .public)m \
            after \(Int(-started.timeIntervalSinceNow), privacy: .public)s stale=\(fallback != nil, privacy: .public)
            """)
        // Rather an old fix than none, as long as it is recent: the widget shows the time of its
        // last update anyway.
        return live ?? fallback
    }

    nonisolated public func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let granted = manager.authorizationStatus
        Task { @MainActor in
            status = granted
            Self.log.notice("\(ProcessInfo.processInfo.processName, privacy: .public): status now \(granted.rawValue, privacy: .public)")
        }
    }
}
