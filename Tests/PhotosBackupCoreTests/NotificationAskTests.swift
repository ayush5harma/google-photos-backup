import Testing
@testable import PhotosBackupCore

/// When the app shows the system's notification question, and what its two
/// switches show. Both start on, and until 2026-12-29 the iPhone asked only
/// when one was turned on by hand: a new install never asked and never
/// notified.
@Suite struct NotificationAskTests {
    @Test func askedOnlyWhileNeverAskedAndWithASwitchOn() {
        #expect(NotificationAsk.asks(access: .notAsked, anySwitchOn: true))
        #expect(!NotificationAsk.asks(access: .notAsked, anySwitchOn: false))
        #expect(!NotificationAsk.asks(access: .allowed, anySwitchOn: true))
        #expect(!NotificationAsk.asks(access: .denied, anySwitchOn: true))
    }

    @Test func aSwitchShowsOffWhenTheSystemWouldShowNothing() {
        #expect(!NotificationAsk.shows(true, access: .denied))
        #expect(NotificationAsk.shows(true, access: .allowed))
        #expect(NotificationAsk.shows(true, access: .notAsked))
        #expect(!NotificationAsk.shows(false, access: .allowed))
    }
}
