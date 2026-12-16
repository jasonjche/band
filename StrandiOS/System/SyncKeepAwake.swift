#if os(iOS)
import Combine
import Foundation

private extension UserDefaults {
    /// KVO-observable accessor for the single `syncKeepScreenOn` preference. Observing this key
    /// directly fires ONLY when this preference toggles — unlike `UserDefaults.didChangeNotification`,
    /// which fires synchronously on every `UserDefaults.set` across the entire app and caused main-
    /// thread `CFPrefsSearchListSource` lock contention under frequent writes.
    @objc dynamic var syncKeepScreenOn: Bool {
        bool(forKey: ScreenIdle.strapSyncKeepAwakeKey)
    }
}

/// Holds the screen awake while a strap history sync runs, when Settings → "Keep screen on while syncing"
/// is on (default OFF). Follows `LiveState.backfilling` for the whole sync, whichever trigger started it
/// (Sync now, the Sync Strap shortcut, a foreground or periodic sync), and releases the hold the moment the
/// sync ends or the toggle is switched off.
///
/// A Combine subscription attached once at launch, not a modifier on `StrandiOSApp.body`: that modifier
/// chain has already exceeded the type-checker's budget (#1767).
@MainActor
final class SyncKeepAwake {
    static let shared = SyncKeepAwake()

    private var cancellable: AnyCancellable?

    private init() {}

    func attach(to live: LiveState) {
        let enabled = UserDefaults.standard
            .publisher(for: \.syncKeepScreenOn, options: [.initial, .new])
            .removeDuplicates()
        cancellable = live.$backfilling
            .removeDuplicates()
            .combineLatest(enabled)
            .map { backfilling, on in backfilling && on }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { hold in
                MainActor.assumeIsolated { ScreenIdle.hold(.strapSync, hold) }
            }
    }
}
#endif
