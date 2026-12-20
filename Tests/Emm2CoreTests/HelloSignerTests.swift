import XCTest
@testable import Emm2Core

/// 方案 §5.4.2.2 的固定签名向量：客户端实现必须与服务端联调桩逐字节一致。
final class HelloSignerTests: XCTestCase {
    // 向量参数（方案 §5.4.2.2）
    private let deviceSecret = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
    private let deviceId = "3f1c9a52-7b64-4e18-9a0d-2c5b8e7f1a34"
    private let installationId = "9b2e7c41-5d3a-4f60-8c21-7e4d9a0b6f52"
    private let protocolVersion = 1
    private let ts: Int64 = 1766044800123
    private let nonce = "b7c1e9a2f4d6"
    private let seq: Int64 = 1

    private func vectorBody() -> JSONValue {
        .object([
            "deviceId": .string(deviceId),
            "installationId": .string(installationId),
            "protocolVersion": .int(Int64(protocolVersion)),
            "nonce": .string(nonce)
        ])
    }

    func testCanonicalBodyMatchesDocumentedText() {
        let expected = "{\"deviceId\":\"3f1c9a52-7b64-4e18-9a0d-2c5b8e7f1a34\","
            + "\"installationId\":\"9b2e7c41-5d3a-4f60-8c21-7e4d9a0b6f52\","
            + "\"nonce\":\"b7c1e9a2f4d6\",\"protocolVersion\":1}"
        XCTAssertEqual(HelloSigner.canonicalBody(vectorBody()), expected)
    }

    func testBodySHA256MatchesDocumentedValue() {
        XCTAssertEqual(
            HelloSigner.bodySHA256Hex(vectorBody()),
            "c1373bf90c99c2d87ac9028caf8532915ff9c9f5603ff1f3427c7763f5760e6e"
        )
    }

    func testSigningStringMatchesDocumentedValue() {
        let expected = "EMM2-AUTH|3f1c9a52-7b64-4e18-9a0d-2c5b8e7f1a34|"
            + "9b2e7c41-5d3a-4f60-8c21-7e4d9a0b6f52|1|1766044800123|b7c1e9a2f4d6|1|"
            + "c1373bf90c99c2d87ac9028caf8532915ff9c9f5603ff1f3427c7763f5760e6e"
        let actual = HelloSigner.signingString(
            deviceId: deviceId,
            installationId: installationId,
            protocolVersion: protocolVersion,
            ts: ts,
            nonce: nonce,
            seq: seq,
            bodySHA256Hex: HelloSigner.bodySHA256Hex(vectorBody())
        )
        XCTAssertEqual(actual, expected)
    }

    func testSignatureMatchesDocumentedValue() throws {
        let signingString = HelloSigner.signingString(
            deviceId: deviceId,
            installationId: installationId,
            protocolVersion: protocolVersion,
            ts: ts,
            nonce: nonce,
            seq: seq,
            bodySHA256Hex: HelloSigner.bodySHA256Hex(vectorBody())
        )
        let signature = try HelloSigner.signature(secretBase64: deviceSecret, signingString: signingString)
        XCTAssertEqual(signature, "OsRkltubjTBRadydDOW6zCl3uvDmbqQkj3ebU/BuGsI=")
    }

    func testSignHelloBodyAddsNonceAndSignature() throws {
        var body = vectorBody()
        body["signature"] = .string("stale")
        let signed = try HelloSigner.signHelloBody(
            body: body,
            deviceId: deviceId,
            installationId: installationId,
            protocolVersion: protocolVersion,
            ts: ts,
            seq: seq,
            nonce: nonce,
            secretBase64: deviceSecret
        )
        XCTAssertEqual(signed["nonce"]?.stringValue, nonce)
        XCTAssertEqual(signed["signature"]?.stringValue, "OsRkltubjTBRadydDOW6zCl3uvDmbqQkj3ebU/BuGsI=")
        // 旧 signature 不参与哈希
        XCTAssertEqual(HelloSigner.bodySHA256Hex(signed), "c1373bf90c99c2d87ac9028caf8532915ff9c9f5603ff1f3427c7763f5760e6e")
    }

    func testInstallationIdIsLowercasedInSigningString() {
        let upper = HelloSigner.signingString(
            deviceId: deviceId,
            installationId: installationId.uppercased(),
            protocolVersion: protocolVersion,
            ts: ts,
            nonce: nonce,
            seq: seq,
            bodySHA256Hex: "abc"
        )
        let lower = HelloSigner.signingString(
            deviceId: deviceId,
            installationId: installationId,
            protocolVersion: protocolVersion,
            ts: ts,
            nonce: nonce,
            seq: seq,
            bodySHA256Hex: "abc"
        )
        XCTAssertEqual(upper, lower)
    }

    func testInvalidSecretThrows() {
        XCTAssertThrowsError(try HelloSigner.signature(secretBase64: "not-base64!!", signingString: "x")) { error in
            XCTAssertEqual(error as? HelloSigner.SignError, .invalidSecret)
        }
    }
}
