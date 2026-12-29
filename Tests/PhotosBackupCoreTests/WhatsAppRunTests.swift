import Foundation
import Testing
@testable import PhotosBackupCore

/// What a run does about WhatsApp and what is remembered for the next one.
@Suite struct WhatsAppRunTests {
    private func owing(_ keys: [String]) -> WhatsAppState {
        var state = WhatsAppState()
        state.set(keys, on: true)
        state.owed = true
        return state
    }

    @Test func nothingWantedOwesNothing() {
        var state = owing(["a", "b"])
        #expect(state.owesARun)
        state.set(["a"], on: false)
        #expect(state.owed == true && state.owesARun)
        state.set(["b"], on: false)
        #expect(state.owed == nil && !state.owesARun)

        state = owing([])
        state.includeNewChats = true
        state.owed = true
        state.includeNewChats = false
        #expect(state.owed == nil)

        // A mark written before this rule owes nothing either.
        state = WhatsAppState()
        state.owed = true
        #expect(!state.isWanted && !state.owesARun)
    }

    @Test func turnOffAllReachesChatsThatAreNoLongerListed() {
        var state = owing(["a", "gone"])
        state.turnAllOff()
        #expect(state.chatsOn.isEmpty && !state.isWanted && state.owed == nil)
    }

    @Test func choicesThatCannotBeReadAreNeverWrittenOver() throws {
        let fixture = try WhatsAppFixture()
        let store = WhatsAppStore(url: fixture.root.appendingPathComponent("whatsapp.json"))
        try Data("not json".utf8).write(to: store.url)

        var choices = WhatsAppChoices(store: store)
        #expect(choices.isUnreadable && choices.state == WhatsAppState())
        try choices.change { $0.set(["a"], on: true) }
        #expect(choices.state.isOn("a"))
        #expect(try Data(contentsOf: store.url) == Data("not json".utf8))

        // Forget Folder is the person's own word to start again.
        choices.forget()
        #expect(!choices.isUnreadable && choices.state == WhatsAppState())
        try choices.change { $0.set(["a"], on: true) }
        #expect(try store.load().isOn("a"))
    }

    /// Forgetting a folder turns the chats off, not archiving back on.
    @Test func forgetFolderKeepsTheArchiveSwitchAsItWas() throws {
        let fixture = try WhatsAppFixture()
        let store = WhatsAppStore(url: fixture.root.appendingPathComponent("whatsapp.json"))
        var choices = WhatsAppChoices(store: store)
        try choices.change {
            $0.set(["a"], on: true)
            $0.archivesFiled = false
        }
        choices.forget()
        #expect(!choices.state.archivesFiled && !choices.state.isOn("a"))
        #expect(try !store.load().archivesFiled)
        #expect(!WhatsAppChoices(store: store).state.isOn("a"))
    }

    /// Nothing is saved over choices that cannot be read, but the switch the
    /// person turned off since is still what they said.
    @Test func forgettingUnreadableChoicesKeepsTheSwitchTurnedOffSince() throws {
        let fixture = try WhatsAppFixture()
        let store = WhatsAppStore(url: fixture.root.appendingPathComponent("whatsapp.json"))
        try Data("not json".utf8).write(to: store.url)
        var choices = WhatsAppChoices(store: store)
        try choices.change { $0.archivesFiled = false }
        choices.forget()
        #expect(!choices.state.archivesFiled)
        #expect(try !store.load().archivesFiled)
    }

    @Test func choicesAreWrittenOnlyWhenTheyChange() throws {
        let fixture = try WhatsAppFixture()
        let store = WhatsAppStore(url: fixture.root.appendingPathComponent("whatsapp.json"))
        var choices = WhatsAppChoices(store: store)
        try choices.change { _ in }
        #expect(!FileManager.default.fileExists(atPath: store.url.path))
        try choices.change { $0.includeNewChats = true }
        #expect(try store.load().includeNewChats)
    }

    @Test func turnOnAllAndOffAllAreNotOfferedOverASearch() {
        #expect(WhatsAppChatList.offersAll(search: ""))
        #expect(WhatsAppChatList.offersAll(search: "   "))
        #expect(!WhatsAppChatList.offersAll(search: "a"))
    }

    @Test func aShortTurnTakesOnlyAReadAlreadyMade() {
        #expect(WhatsAppReadOutcome.mayRead(shortTurn: false, ready: false))
        #expect(WhatsAppReadOutcome.mayRead(shortTurn: true, ready: true))
        #expect(!WhatsAppReadOutcome.mayRead(shortTurn: true, ready: false))
    }

    @Test func aReadStoppedOrNoLongerWantedIsNotAFailure() {
        #expect(WhatsAppReadOutcome(ready: true, stopped: false, wanted: true) == .take)
        #expect(WhatsAppReadOutcome(ready: false, stopped: false, wanted: true) == .unreadable)
        #expect(WhatsAppReadOutcome(ready: false, stopped: true, wanted: true) == .quiet)
        #expect(WhatsAppReadOutcome(ready: false, stopped: false, wanted: false) == .quiet)
        #expect(WhatsAppReadOutcome(ready: true, stopped: true, wanted: true) == .quiet)
    }

    @Test func chatsJoinARunOnceAndOnlyAfterPhotos() {
        var turn = WhatsAppTurn()
        #expect(!turn.includesChats)
        // A mutating call cannot be made inside #expect.
        let first = turn.bringInChats(wanted: true)
        #expect(first && turn.includesChats)
        let second = turn.bringInChats(wanted: true)
        #expect(!second)
    }

    /// Another pass reloads the albums and plans again: not for someone who
    /// has no WhatsApp chat on.
    @Test func aRunWithNoChatWantedMakesNoExtraPass() {
        var turn = WhatsAppTurn()
        let again = turn.bringInChats(wanted: false)
        #expect(!again && !turn.includesChats)
    }
}
