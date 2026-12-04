import XCTest
@_spi(UseSenseAddress) @testable import UseSenseSDK

/// A document capture whose type was already chosen (server proof of address
/// sends `documentType`) decodes as a one-type list: the primer's title, and
/// never a one-item picker. No em dashes anywhere in this repository.
final class FlowDocumentActionTests: XCTestCase {
    private func types(_ raw: [String: Any]) throws -> [String] {
        guard case .captureDocument(_, let types, _, _, _) = try PendingAction.decode(raw) else {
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
}
