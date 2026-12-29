import Foundation
@testable import PadBridgeKit
import Testing

@MainActor
struct TransferTests {
    @Test func uploadWaitsForApprovalAndSave() throws {
        let pad = TransferSession(host: false)
        let mac = TransferSession(host: true)
        var approvedID: UUID?
        var savedItem: TransferItem?
        var messages: [TransferMessage] = []
        func nextMessage() throws -> TransferMessage {
            let message = messages.popLast()
            return try #require(message)
        }
        mac.approve = { id, request in
            #expect(request == .receive(name: "原稿.txt", count: TransferSession.blockSize + 1))
            approvedID = id
        }
        pad.send = { messages.append($0) }
        mac.send = { messages.append($0) }
        mac.save = { _, item in savedItem = item }
        let item = try TransferItem(name: "原稿.txt", bytes: Data(repeating: 0xff, count: TransferSession.blockSize + 1))
        pad.offer(item)
        mac.receive(try nextMessage())
        #expect(messages.isEmpty)
        let id = try #require(approvedID)
        mac.accept(id)
        for _ in 0 ..< 2 {
            pad.receive(try nextMessage())
            #expect(messages.count == 1)
            let packet = WireMessage.control(.transfer(try nextMessage()))
            let encoded = try packet.encoded()
            let decoded = try WireMessage(type: encoded.type, payload: encoded.payload)
            guard case let .control(.transfer(chunk)) = decoded else {
                Issue.record("転送メッセージを復元できない")
                return
            }
            mac.receive(chunk)
        }
        #expect(savedItem == item)
        #expect(messages.isEmpty)
        #expect(pad.isBusy && mac.isBusy)
        mac.saved(id)
        pad.receive(try nextMessage())
        #expect(!pad.isBusy && !mac.isBusy)
    }

    @Test func requestedClipboardAndEmptyFile() throws {
        for item in [try TransferItem(clipboard: "テスト β🙂"), try TransferItem(name: "empty", bytes: Data())] {
            let pad = TransferSession(host: false)
            let mac = TransferSession(host: true)
            var received: TransferItem?
            pad.send = mac.receive
            mac.send = pad.receive
            mac.approve = { id, request in
                #expect(request == .send(file: item.name != nil))
                mac.offer(item, approvalID: id)
            }
            pad.save = { id, result in
                received = result
                pad.saved(id)
            }
            pad.request(file: item.name != nil)
            #expect(received == item)
            #expect(!pad.isBusy && !mac.isBusy)
            pad.send = { _ in }
            mac.send = { _ in }
            mac.approve = { _, _ in }
            pad.save = { _, _ in }
        }
    }

    @Test func rejectUnsafeMetadata() throws {
        for name in ["", ".", "..", "/tmp/a", "../b", "dir/file", "dir\\file", "a:b", "a\u{202e}txt", "b\n", "a\0", String(repeating: "あ", count: 86)] {
            #expect(throws: TransferFailure.invalid) { try TransferItem.validate(name: name, count: 1) }
        }
        #expect(throws: TransferFailure.size) { try TransferItem.validate(name: "a", count: Int.max) }
        #expect(throws: TransferFailure.size) { try TransferItem.validate(name: nil, count: TransferItem.textLimit + 1) }
        #expect(throws: TransferFailure.size) { try TransferItem.validate(name: nil, count: -1) }
        #expect(throws: TransferFailure.emptyClipboard) { try TransferItem(clipboard: nil) }
        #expect(throws: TransferFailure.emptyClipboard) { try TransferItem.validate(name: nil, count: 0) }
        #expect(throws: TransferFailure.invalid) { try TransferItem(name: nil, bytes: Data([0xff])) }
    }

    @Test func rejectsUnrequestedOrWrongPayload() throws {
        let pad = TransferSession(host: false)
        var failure: TransferFailure?
        pad.finished = { failure = $0 }
        pad.save = { _, _ in Issue.record("要求していないデータは保存しない") }
        pad.receive(.offer(UUID(), name: nil, count: 4))
        #expect(!pad.isBusy)
        pad.request(file: true)
        let id = try #require(pad.id)
        pad.receive(.offer(id, name: nil, count: 4))
        #expect(!pad.isBusy)
        #expect(failure == .invalid)
        for (position, count) in [(1, 4), (0, 5), (0, 3)] {
            failure = nil
            pad.request(file: false)
            let nextID = try #require(pad.id)
            pad.receive(.offer(nextID, name: nil, count: 4))
            pad.receive(.chunk(nextID, offset: position, bytes: Data(repeating: 1, count: count)))
            #expect(failure == .invalid)
            #expect(!pad.isBusy)
        }
    }

    @Test func disconnectDropsPartialData() throws {
        let pad = TransferSession(host: false)
        pad.save = { _, _ in Issue.record("切断後に転送を再開しない") }
        pad.request(file: true)
        let id = try #require(pad.id)
        let size = TransferSession.blockSize
        pad.receive(.offer(id, name: "part", count: size + 1))
        pad.receive(.chunk(id, offset: 0, bytes: Data(repeating: 0x42, count: size)))
        #expect(pad.progress != nil)
        pad.reset()
        #expect(!pad.isBusy && pad.progress == nil)
        pad.receive(.chunk(id, offset: size, bytes: Data([0x41])))
        #expect(!pad.isBusy)
    }

    @Test func staleRepliesAndCancellation() throws {
        let host = TransferSession(host: true)
        var messages: [TransferMessage] = []
        host.send = { messages.append($0) }
        let first = UUID(), second = UUID()
        host.receive(.request(first, file: false))
        host.receive(.request(second, file: true))
        #expect(messages == [.failed(second, .busy)])
        host.reset()
        host.receive(.request(second, file: false))
        try host.offer(TransferItem(clipboard: "同じ操作でも前の端末には送らない"), approvalID: first)
        #expect(messages.count == 1)
        host.receive(.failed(first, .cancelled))
        #expect(host.id == second)
        host.fail(.cancelled)
        #expect(messages.last == .failed(second, .cancelled))
        #expect(!host.isBusy)
    }
}
