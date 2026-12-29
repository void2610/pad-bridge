import Foundation
@testable import PadBridgeKit
import Testing

struct PhoneDockTests {
    @Test func messageRoundTrips() throws {
        let app = try #require(PhoneDockApp(id: "com.apple.TextEdit", name: "テキストエディット"))
        let messages: [PhoneDockMessage] = [
            .running([app], frontmost: app.id),
            .requestCatalog(offset: 0),
            .catalog([app], offset: 0, hasMore: false),
            .requestIcon(id: app.id),
            .icon(id: app.id, png: Data([1, 2, 3])),
            .icon(id: app.id, png: nil),
            .activate(id: app.id),
            .launchFailed(id: app.id),
        ]
        for message in messages {
            let wire = WireMessage.control(.phoneDock(message))
            let encoded = try wire.encoded()
            #expect(try WireMessage(type: encoded.type, payload: encoded.payload) == wire)
        }
    }

    @Test func searchByNameAndBundleID() throws {
        let app = try #require(PhoneDockApp(id: "com.apple.TextEdit", name: "テキストエディット"))
        #expect(app.matches(""))
        #expect(app.matches("テキスト"))
        #expect(app.matches("textedit"))
        #expect(!app.matches("Safari"))
    }

    @Test(arguments: ["", "..", "../Other.app", "file:///Other.app", "https://example.org", "app\nname", String(repeating: "a", count: 256)])
    func invalidBundleIDsAreRejected(_ id: String) throws {
        #expect(!PhoneDockApp.validID(id))
        let data = try JSONEncoder().encode(["id": id, "name": "Editor"])
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(PhoneDockApp.self, from: data)
        }
    }

    @Test func catalogPagesAreBounded() throws {
        let size = PhoneDockMessage.pageSize
        let apps = try (0 ... size).map { index in
            try #require(PhoneDockApp(id: "test.\(index)", name: "App \(index)"))
        }
        #expect(PhoneDockMessage.catalogPage([], offset: 0) == .catalog([], offset: 0, hasMore: false))
        #expect(PhoneDockMessage.catalogPage(apps, offset: 0) == .catalog(Array(apps.prefix(size)), offset: 0, hasMore: true))
        #expect(PhoneDockMessage.catalogPage(apps, offset: size) == .catalog([apps[size]], offset: size, hasMore: false))
        for invalid in [Int.min, -1, 1, size * 2, Int.max] {
            #expect(PhoneDockMessage.catalogPage(apps, offset: invalid) == nil)
        }
        let limit = PhoneDockMessage.maxApps
        let large = Array(repeating: apps[0], count: limit + 1)
        #expect(PhoneDockMessage.catalogPage(large, offset: limit - size) == .catalog(Array(large.prefix(size)), offset: limit - size, hasMore: false))
        #expect(PhoneDockMessage.catalogPage(large, offset: limit) == nil)
    }
}
