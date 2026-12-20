import XCTest
@testable import Emm2Core

final class CryptoAndCodecTests: XCTestCase {
    func testSHA256KnownAnswers() {
        XCTAssertEqual(
            SHA256.hexDigest(""),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        )
        XCTAssertEqual(
            SHA256.hexDigest("abc"),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
        XCTAssertEqual(
            SHA256.hexDigest("The quick brown fox jumps over the lazy dog"),
            "d7a8fbb307d7809469ca9abcb0082e4f8d5651e46d3cdb762d02d0bf37c9e592"
        )
    }

    func testHmacSHA256RFC4231Case1() {
        // RFC 4231 Test Case 1
        let key = [UInt8](repeating: 0x0B, count: 20)
        let mac = SHA256.hmac(key: key, message: Array("Hi There".utf8))
        XCTAssertEqual(
            SHA256.hexString(mac),
            "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7"
        )
    }

    func testULIDFormat() {
        let id = ULID.newId(timestampMs: 1766044800123)
        XCTAssertEqual(id.count, 26)
        XCTAssertTrue(ULID.isValid(id))
        XCTAssertFalse(ULID.isValid("bad"))
    }

    func testEnvelopeRoundTrip() throws {
        let body = JSONValue.object(["taskId": .int(100238), "runs": .int(3)])
        let envelope = Envelope(type: "TASK_ACCEPT", seq: 42, body: body, ts: 1766044861234, ref: "01JG909Z8Y7X6W5V4T3S2R1Q0P")
        let text = envelope.encodedString
        let decoded = try Envelope.decode(text)
        XCTAssertEqual(decoded.type, "TASK_ACCEPT")
        XCTAssertEqual(decoded.seq, 42)
        XCTAssertEqual(decoded.ts, 1766044861234)
        XCTAssertEqual(decoded.ref, "01JG909Z8Y7X6W5V4T3S2R1Q0P")
        XCTAssertEqual(decoded.body, body)
    }

    func testEnvelopeDecodeIgnoresUnknownFields() throws {
        let text = "{\"v\":1,\"type\":\"HEARTBEAT_ACK\",\"id\":\"01JG90B2D4F6H8K0M2P4R6T8VW\",\"ts\":1766044800456,"
            + "\"seq\":1,\"extra\":\"ignored\",\"body\":{\"hasPending\":false}}"
        let envelope = try Envelope.decode(text)
        XCTAssertEqual(envelope.type, "HEARTBEAT_ACK")
        XCTAssertEqual(envelope.bodyBool("hasPending"), false)
    }

    func testEnvelopeRejectsBadFrames() {
        XCTAssertThrowsError(try Envelope.decode("not json"))
        XCTAssertThrowsError(try Envelope.decode("{\"v\":2,\"type\":\"HELLO\",\"id\":\"01JG90B2D4F6H8K0M2P4R6T8VW\",\"ts\":1,\"seq\":1,\"body\":{}}"))
        XCTAssertThrowsError(try Envelope.decode("{\"v\":1,\"type\":\"HELLO\",\"id\":\"short\",\"ts\":1,\"seq\":1,\"body\":{}}"))
        XCTAssertThrowsError(try Envelope.decode("{\"v\":1,\"type\":\"HELLO\",\"id\":\"01JG90B2D4F6H8K0M2P4R6T8VW\",\"ts\":1,\"seq\":0,\"body\":{}}"))
    }

    func testSequenceWindowSemantics() {
        var window = SequenceWindow()

        XCTAssertEqual(window.accept(0), .invalid)
        XCTAssertEqual(window.accept(1), .accepted)
        XCTAssertEqual(window.accept(1), .duplicate)
        XCTAssertEqual(window.accept(2), .accepted)
        XCTAssertEqual(window.accept(65), .accepted)   // 窗口内（2..65）
        XCTAssertEqual(window.highest, 65)
        XCTAssertEqual(window.accept(65), .duplicate)
        XCTAssertEqual(window.accept(1), .outOfWindow)  // 已滑出窗口
    }

    func testSequenceWindowFirstFrameBeyondWindowRejected() {
        var window = SequenceWindow()
        XCTAssertEqual(window.accept(65), .outOfWindow)
    }

    func testBinaryFrameRoundTrip() throws {
        let transferId = UUID(uuidString: "3f1c9a52-7b64-4e18-9a0d-2c5b8e7f1a34")!
        let frame = BinaryFrame(
            transferId: transferId,
            chunkIndex: 3,
            chunkCount: 9,
            isLastChunk: false,
            payload: [0x01, 0x02, 0x03]
        )
        let encoded = frame.encoded()
        XCTAssertEqual(encoded.count, BinaryFrame.headerLength + 3)
        XCTAssertEqual([UInt8](encoded[0..<4]), [0x45, 0x32, 0x42, 0x31])
        XCTAssertEqual(encoded[6], 0x20)  // headerLen=32 小端低字节
        XCTAssertEqual(encoded[7], 0x00)

        let decoded = try BinaryFrame.decode(encoded)
        XCTAssertEqual(decoded.transferId, transferId)
        XCTAssertEqual(decoded.chunkIndex, 3)
        XCTAssertEqual(decoded.chunkCount, 9)
        XCTAssertFalse(decoded.isLastChunk)
        XCTAssertEqual(decoded.payload, [0x01, 0x02, 0x03])
    }

    func testBinaryFrameSlice() {
        let transferId = UUID()
        let data = Data([UInt8](repeating: 0x41, count: 1000))
        let frames = BinaryFrame.slice(data, transferId: transferId, chunkSize: 400)
        XCTAssertEqual(frames.count, 3)
        XCTAssertEqual(frames.map { $0.chunkIndex }, [0, 1, 2])
        XCTAssertEqual(frames.map { $0.chunkCount }, [3, 3, 3])
        XCTAssertEqual(frames.map { $0.isLastChunk }, [false, false, true])
        XCTAssertEqual(frames.reduce(0) { $0 + $1.payload.count }, 1000)
    }

    func testReconnectPolicyDelays() {
        var policy = ReconnectPolicy()
        // unitRandom 0.5 表示不加抖动
        XCTAssertEqual(policy.delay(attempt: 1, unitRandom: 0.5), 1, accuracy: 0.0001)
        XCTAssertEqual(policy.delay(attempt: 2, unitRandom: 0.5), 2, accuracy: 0.0001)
        XCTAssertEqual(policy.delay(attempt: 5, unitRandom: 0.5), 16, accuracy: 0.0001)
        XCTAssertEqual(policy.delay(attempt: 6, unitRandom: 0.5), 30, accuracy: 0.0001)

        // 抖动上下界 ±20%
        XCTAssertEqual(policy.delay(attempt: 1, unitRandom: 0.0), 0.8, accuracy: 0.0001)
        XCTAssertEqual(policy.delay(attempt: 1, unitRandom: 1.0), 1.2, accuracy: 0.0001)

        // 网络类失败永不放弃
        for _ in 0..<20 {
            XCTAssertNotNil(policy.recordFailure(isAuthFailure: false, unitRandom: 0.5))
        }

        policy.reset()
        // 鉴权失败连续 6 次后停止
        for _ in 1...5 {
            XCTAssertNotNil(policy.recordFailure(isAuthFailure: true, unitRandom: 0.5))
        }
        XCTAssertNil(policy.recordFailure(isAuthFailure: true, unitRandom: 0.5))
    }
}
