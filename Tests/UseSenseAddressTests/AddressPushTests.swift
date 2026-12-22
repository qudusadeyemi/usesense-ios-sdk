import XCTest
@_spi(UseSenseAddress) @testable import UseSenseSDK
@_spi(UseSenseAR) @testable import UseSenseAddress

/// Hosted push: the app's APNs token is registered for every window held,
/// and a tapped Sense push opens its prompt.
@MainActor
final class AddressPushTests: XCTestCase {
    func test_theTokenIsRegisteredForEveryObservationWindow_withItsBuildEnvironment() async throws {
        let module = AddressModule()
        module.store = AddressTokenStore(storage: InMemoryAddressSecretStorage())
        module.store.save(AddressToken(token: "obs_1", tokenType: "observation", windowId: "win_1", claimId: nil, expiresAt: nil, firstSeenAt: Date(), apiBaseURL: "https://api.usesense.ai"))
        module.store.save(AddressToken(token: "obs_2", tokenType: "observation", windowId: "win_2", claimId: nil, expiresAt: nil, firstSeenAt: Date(), apiBaseURL: "https://api.usesense.ai"))
        module.store.save(AddressToken(token: "adr_1", tokenType: "address", windowId: nil, claimId: "c1", expiresAt: nil, firstSeenAt: Date(), apiBaseURL: "https://api.usesense.ai"))
        let seen = LockedBox<[URLRequest]>()
        seen.set([])
        module.makeClient = { base in
            AddressModuleClient(baseURL: base) { request in
                seen.set((seen.value ?? []) + [request])
                return (Data(), HTTPURLResponse(url: request.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!)
            }
        }
        module.pushDevice = { nil }
        await module.registerPush()
        XCTAssertEqual(seen.value?.count, 0, "no token handed over yet: nothing sent")

        let device = AddressPushDevice(token: AddressPushDevice.hex(Data([0xAB, 0x01, 0xFF])), apnsEnvironment: "sandbox")
        XCTAssertEqual(device.token, "ab01ff")
        module.pushDevice = { device }
        await module.registerPush()
        let requests = seen.value ?? []
        XCTAssertEqual(requests.map(\.url!.path).sorted(), ["/v1/address/windows/win_1/push-token", "/v1/address/windows/win_2/push-token"])
        XCTAssertEqual(Set(requests.map(\.httpMethod)), ["PUT"])
        XCTAssertEqual(requests.first { $0.url!.path.contains("win_1") }?.value(forHTTPHeaderField: "Authorization"), "Bearer obs_1")
        let body = try JSONSerialization.jsonObject(with: requests[0].httpBody!) as? [String: String]
        XCTAssertEqual(body, ["platform": "ios", "token": "ab01ff", "apns_environment": "sandbox"])

        seen.set([])
        await module.registerPush(only: "win_2")
        XCTAssertEqual(seen.value?.map(\.url!.path), ["/v1/address/windows/win_2/push-token"])
    }

    func test_aSensePushIsReadAsItsPrompt_andAnyoneElsesIsNot() {
        let info: [AnyHashable: Any] = ["aps": ["alert": ["title": "t"]], "usesense": ["notification_id": "n_7", "window_id": "win_1", "claim_id": "c_1", "template": "NT-CHECKIN-SLOT"]]
        let prompt = AddressPushPayload.prompt(fromUserInfo: info)
        XCTAssertEqual(prompt?.notificationId, "n_7")
        XCTAssertEqual(prompt?.windowId, "win_1")
        XCTAssertEqual(prompt?.claimId, "c_1")
        XCTAssertNil(prompt?.exchangeCode)
        XCTAssertTrue(AddressCheck.isAddressPush(userInfo: info))
        XCTAssertNil(AddressPushPayload.prompt(fromUserInfo: ["aps": [:], "other": ["notification_id": "x"]]))
        XCTAssertNil(AddressPushPayload.prompt(fromUserInfo: ["usesense": ["window_id": "win_1"]]))
    }

    func test_theBuildEnvironmentComesFromTheProvisioningProfile() {
        XCTAssertEqual(AddressPushDevice.detectEnvironment(profile: nil), "production")
        let dev = Data("<plist><dict><key>Entitlements</key><dict><key>aps-environment</key>\n\t\t<string>development</string></dict></dict></plist>".utf8)
        XCTAssertEqual(AddressPushDevice.detectEnvironment(profile: dev), "sandbox")
        let prod = Data("<key>aps-environment</key><string>production</string>".utf8)
        XCTAssertEqual(AddressPushDevice.detectEnvironment(profile: prod), "production")
    }

    func test_aTappedPushIsMarkedOpenedOnTheServer() async {
        let module = AddressModule()
        module.store = AddressTokenStore(storage: InMemoryAddressSecretStorage())
        let token = AddressToken(token: "obs_1", tokenType: "observation", windowId: "win_1", claimId: nil, expiresAt: nil, firstSeenAt: Date(), apiBaseURL: "https://api.usesense.ai")
        module.store.save(token)
        let seen = LockedBox<[String]>()
        seen.set([])
        module.makeClient = { base in
            AddressModuleClient(baseURL: base) { request in
                seen.set((seen.value ?? []) + [request.url!.path])
                return (Data("{}".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        }
        let prompt = AddressPushPayload.prompt(fromUserInfo: ["usesense": ["notification_id": "n_7", "window_id": "win_1"]])
        await module.markOpened(prompt, token: token)
        XCTAssertEqual(seen.value, ["/v1/address/windows/win_1/prompts/n_7/handled"])
    }
}
