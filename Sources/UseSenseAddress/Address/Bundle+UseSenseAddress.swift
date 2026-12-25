//
//  Bundle+UseSenseAddress.swift
//  UseSenseAddress
//
//  The module's resources (its privacy manifest): the SwiftPM resource
//  bundle, the CocoaPods `UseSenseAddress` bundle, or the framework itself
//  (XCFramework, flat resources).
//

import Foundation

extension Bundle {
    static var useSenseAddressResources: Bundle {
        #if SWIFT_PACKAGE
        return .module
        #else
        let frameworkBundle = Bundle(for: AddressBundleToken.self)
        if let url = frameworkBundle.url(forResource: "UseSenseAddress", withExtension: "bundle"),
           let nested = Bundle(url: url) {
            return nested
        }
        return frameworkBundle
        #endif
    }
}

private final class AddressBundleToken {}
