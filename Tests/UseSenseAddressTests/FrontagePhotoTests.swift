import XCTest
import UIKit
@_spi(UseSenseAddress) @testable import UseSenseSDK
@_spi(UseSenseAR) @testable import UseSenseAddress

/// The frontage photo on a location step: the upload object each step owns,
/// and the picker's own delegate.
@MainActor
final class FrontagePhotoTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AddressCheck.register()
    }

    private func response(_ id: String = "doc_1", status: String = "stored") -> FlowsClient.UploadDocumentResponse {
        FlowsClient.UploadDocumentResponse(documentId: id, status: status, reason: nil, message: nil)
    }

    /// Collects the statuses an upload reports.
    private final class Log { var statuses: [FrontagePhotoUpload.Status] = [] }

    private func makeUpload(_ log: Log) -> FrontagePhotoUpload {
        FrontagePhotoUpload { log.statuses.append($0) }
    }

    func test_aSuccessfulUploadHoldsTheDocumentId() async {
        let log = Log()
        let upload = makeUpload(log)
        upload.start { self.response("doc_9") }
        XCTAssertTrue(upload.isUploading)
        let id = await upload.settle()
        XCTAssertEqual(id, "doc_9")
        XCTAssertEqual(log.statuses, [.uploading, .done(documentId: "doc_9")])
    }

    func test_aFailedStatusOrAThrownErrorLeavesNoId() async {
        let log = Log()
        let failed = makeUpload(log)
        failed.start { self.response(status: "failed") }
        let failedId = await failed.settle()
        XCTAssertNil(failedId)
        XCTAssertEqual(failed.status, .failed)

        let thrown = makeUpload(Log())
        thrown.start { throw URLError(.notConnectedToInternet) }
        let thrownId = await thrown.settle()
        XCTAssertNil(thrownId)
        XCTAssertEqual(thrown.status, .failed)
    }

    func test_aPhotoThatCannotBePreparedIsAFailure() {
        let log = Log()
        let upload = makeUpload(log)
        upload.markFailed()
        XCTAssertEqual(log.statuses, [.failed])
        XCTAssertNil(upload.documentId)
    }

    func test_continueWaitsForAnUploadInFlight_soThePhotoIsNotDropped() async {
        // The defect: Continue read the id at once, while the upload was
        // still running, and the photo was lost.
        let upload = makeUpload(Log())
        upload.start {
            try await Task.sleep(nanoseconds: 200_000_000)
            return self.response("doc_slow")
        }
        XCTAssertNil(upload.documentId, "not there yet when Continue is tapped")
        let id = await upload.settle()
        XCTAssertEqual(id, "doc_slow")
    }

    func test_theWaitIsBounded_andTheStepGoesOnWithoutThePhoto() async {
        let upload = makeUpload(Log())
        upload.start {
            try await Task.sleep(nanoseconds: 30_000_000_000)
            return self.response("doc_never")
        }
        let started = Date()
        let id = await upload.settle(timeoutNs: 150_000_000)
        XCTAssertNil(id)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        XCTAssertEqual(upload.status, .failed)
    }

    func test_settleWithNothingInFlightReturnsAtOnce() async {
        let upload = makeUpload(Log())
        let none = await upload.settle()
        XCTAssertNil(none)
        upload.start { self.response("doc_1") }
        _ = await upload.settle()
        let again = await upload.settle()
        XCTAssertEqual(again, "doc_1")
    }

    func test_anUploadThatFinishesAfterTheStepEndedSaysNothing() async {
        // The defect: the late completion wrote its status and id onto
        // whatever step was current by then.
        let log = Log()
        let upload = makeUpload(log)
        let gate = Gate()
        upload.start {
            await gate.wait()
            return self.response("doc_late")
        }
        upload.cancel()
        await gate.open()
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(log.statuses, [.uploading], "nothing reported after cancel")
        XCTAssertNil(upload.documentId)

        // And a cancelled upload does not start again.
        upload.start { self.response("doc_again") }
        upload.markFailed()
        XCTAssertEqual(log.statuses, [.uploading])
    }

    func test_aSecondPhotoReplacesTheFirst() async {
        let log = Log()
        let upload = makeUpload(log)
        let gate = Gate()
        upload.start {
            await gate.wait()
            return self.response("doc_first")
        }
        upload.start { self.response("doc_second") }
        let id = await upload.settle()
        await gate.open()
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(id, "doc_second")
        XCTAssertEqual(upload.documentId, "doc_second", "the first upload's late result is ignored")
    }

    // MARK: - The picker's delegate

    func test_captureMethodTellsTheTruthAboutTheSource() {
        XCTAssertEqual(FrontagePickerCoordinator.captureMethod(for: .camera), "camera")
        XCTAssertEqual(FrontagePickerCoordinator.captureMethod(for: .photoLibrary), "upload")
        XCTAssertEqual(FrontagePickerCoordinator.captureMethod(for: .savedPhotosAlbum), "upload")
    }

    func test_aSwipeDismissalEndsThePick() {
        let coordinator = FrontagePickerCoordinator()
        var ended = 0
        var picked = 0
        coordinator.onEnd = { ended += 1 }
        coordinator.onPick = { _, _ in picked += 1 }
        let host = UIViewController()
        coordinator.presentationControllerDidDismiss(
            UIPresentationController(presentedViewController: host, presenting: nil)
        )
        XCTAssertEqual(ended, 1)
        XCTAssertEqual(picked, 0)
    }
}

/// A one-shot gate a test opens when it wants a suspended upload to go on.
private actor Gate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        opened = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}
