import XCTest
@_spi(UseSenseAddress) @testable import UseSenseSDK

/// A document capture whose type was already chosen (server proof of address
/// sends `documentType`) decodes as a one-type list: the primer's title, and
/// never a one-item picker. No em dashes anywhere in this repository.
final class FlowDocumentActionTests: XCTestCase {
    private func types(_ raw: [String: Any]) throws -> [String] {
        guard case .captureDocument(_, let types, _, _, _, _) = try PendingAction.decode(raw) else {
            XCTFail("not a document capture")
            return []
        }
        return types
    }

    func testDocumentTypeBecomesTheOneType() throws {
        XCTAssertEqual(try types(["kind": "capture", "capture": "document", "documentCategory": "proof_of_address", "documentType": "Bank statement"]), ["Bank statement"])
    }

    func testAListStillWinsAndNothingMeansNoTypes() throws {
        XCTAssertEqual(try types(["kind": "capture", "capture": "document", "documentTypes": ["Passport", "Driving licence"], "documentType": "Ignored"]), ["Passport", "Driving licence"])
        XCTAssertEqual(try types(["kind": "capture", "capture": "document"]), [])
    }

    func testRetakeDecodesWithItsWordsAndIsAbsentOtherwise() throws {
        let raw: [String: Any] = ["kind": "capture", "capture": "document", "documentType": "Bank statement",
                                  "retake": ["reason": "wrong_document", "title": "That doesn't look like a bank statement", "message": "It looks like an electricity bill.", "retriesLeft": 1]]
        guard case .captureDocument(_, _, _, _, _, let retake) = try PendingAction.decode(raw) else { return XCTFail("not a document capture") }
        XCTAssertEqual(retake, DocumentRetake(reason: "wrong_document", title: "That doesn't look like a bank statement", message: "It looks like an electricity bill.", retriesLeft: 1))
        guard case .captureDocument(_, _, _, _, _, let none) = try PendingAction.decode(["kind": "capture", "capture": "document", "retake": ["title": ""]]) else { return XCTFail("not a document capture") }
        XCTAssertNil(none, "a retake without words is ignored")
    }
}
