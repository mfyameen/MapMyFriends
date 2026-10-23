//
//  ThirdSweepTests.swift
//  MapMyFriendsTests
//
//  Bugs and coverage gaps from the third review (October 2026). The failure-toast and
//  Settings footer tests were written to fail first; the rest pin behavior that had no test.
//

import Contacts
import CoreLocation
import Foundation
import Testing
@testable import MapMyFriends

private func makeAddress(_ street: String) -> ContactsManager.RawContactAddress {
    ContactsManager.RawContactAddress(
        contactID: street, fullName: "Contact \(street)", addressLabel: "Home",
        addressString: street, thumbnailImageData: nil, phoneNumber: nil
    )
}

// MARK: - Failure toast

struct FailureToastCountTests {

    @Test func addressesAlreadyKnownNotToExistAreNotAnnouncedAgain() {
        // Every contact edit re-runs unpinned addresses, so the same "could not be mapped"
        // toast came back after renaming anyone.
        let cache = MockCacheManager()
        cache.storage["nowhere"] = CachedCoordinate(lat: 0, lng: 0, cachedAt: Date(), notFound: true)

        let result = GeocodingRunner.launch(cache: cache, geocoder: MockGeocoder.alwaysSucceeding(), addresses: [makeAddress("nowhere")])

        #expect(result.reportedFailureCount == 0)
        #expect(result.summary?.failed == 1, "Still listed as not on the map")
    }

    @Test func freshFailuresAreStillAnnounced() {
        let cache = MockCacheManager()
        cache.storage["known"] = CachedCoordinate(lat: 0, lng: 0, cachedAt: Date(), notFound: true)
        let geocoder = MockGeocoder.alwaysSucceeding()
        geocoder.outcomes["new"] = .notFound
        geocoder.fail("offline")

        let result = GeocodingRunner.launch(
            cache: cache, geocoder: geocoder,
            addresses: [makeAddress("known"), makeAddress("new"), makeAddress("offline")]
        )

        #expect(result.reportedFailureCount == 2)
    }
}

// MARK: - Saving progress

struct PeriodicSaveTests {

    @Test func longRunsSaveEveryTenLookupsAndAtTheEnd() {
        // A run killed halfway through keeps what it had geocoded.
        let cache = MockCacheManager()
        let addresses = (1...25).map { makeAddress("street \($0)") }

        _ = GeocodingRunner.launch(cache: cache, geocoder: MockGeocoder.alwaysSucceeding(), addresses: addresses)

        #expect(cache.saveToDiskCallCount == 3, "After 10, after 20, and when the run finishes")
        #expect(cache.storage.count == 25)
    }
}

// MARK: - Reading contacts

struct RawAddressTests {

    private let formatter = CNPostalAddressFormatter()

    private func contact(label: String?, phones: [(String, String)] = []) -> CNContact {
        let postal = CNMutablePostalAddress()
        postal.street = "1 Infinite Loop"
        postal.city = "Cupertino"
        let contact = CNMutableContact()
        contact.givenName = "Pat"
        contact.postalAddresses = [CNLabeledValue(label: label, value: postal)]
        contact.phoneNumbers = phones.map { CNLabeledValue(label: $0.0, value: CNPhoneNumber(stringValue: $0.1)) }
        return contact
    }

    @Test func unlabeledAddressIsCalledOther() {
        let raw = ContactsManager.rawAddresses(from: contact(label: nil), formatter: formatter)
        #expect(raw.map(\.addressLabel) == ["Other"])
    }

    @Test func mobileNumberIsPreferredOverTheFirstOne() {
        let raw = ContactsManager.rawAddresses(
            from: contact(label: CNLabelHome, phones: [(CNLabelWork, "111"), (CNLabelPhoneNumberMobile, "222")]),
            formatter: formatter
        )
        #expect(raw.first?.phoneNumber == "222")
    }

    @Test func iPhoneLabelCountsAsMobile() {
        let raw = ContactsManager.rawAddresses(
            from: contact(label: CNLabelHome, phones: [(CNLabelHome, "111"), (CNLabelPhoneNumberiPhone, "333")]),
            formatter: formatter
        )
        #expect(raw.first?.phoneNumber == "333")
    }

    @Test func withoutAMobileTheFirstNumberIsUsed() {
        let raw = ContactsManager.rawAddresses(
            from: contact(label: CNLabelHome, phones: [(CNLabelWork, "111"), (CNLabelHome, "222")]),
            formatter: formatter
        )
        #expect(raw.first?.phoneNumber == "111")
    }

    @Test func noPhoneNumberIsNil() {
        let raw = ContactsManager.rawAddresses(from: contact(label: CNLabelHome), formatter: formatter)
        #expect(raw.count == 1)
        #expect(raw.first?.phoneNumber == nil)
    }
}

// MARK: - Bundled configuration

struct BundledConfigurationTests {

    private let appBundle = Bundle(for: CacheManager.self)

    private func plist(_ url: URL?) throws -> [String: Any] {
        let url = try #require(url)
        let data = try Data(contentsOf: url)
        return try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    private func settingsSpecifiers() throws -> [[String: Any]] {
        let root = try plist(appBundle.url(forResource: "Root", withExtension: "plist", subdirectory: "Settings.bundle"))
        return try #require(root["PreferenceSpecifiers"] as? [[String: Any]])
    }

    @Test func settingsFootersAreOnGroupsWhereIOSShowsThem() throws {
        // iOS only reads FooterText on a group; on a toggle it was silently dropped.
        for specifier in try settingsSpecifiers() where specifier["FooterText"] != nil {
            #expect(specifier["Type"] as? String == "PSGroupSpecifier", "\(specifier["Title"] ?? "?")")
        }
        let footers = try settingsSpecifiers().compactMap { $0["FooterText"] as? String }
        #expect(footers.count == 2, "Both explanations are still there")
    }

    @Test func settingsTogglesMatchTheFlagsTheAppReads() throws {
        FeatureFlags.registerDefaults()
        let registered = UserDefaults.standard.volatileDomain(forName: UserDefaults.registrationDomain)

        var toggles: [String: Bool] = [:]
        for specifier in try settingsSpecifiers() where specifier["Type"] as? String == "PSToggleSwitchSpecifier" {
            let key = try #require(specifier["Key"] as? String)
            toggles[key] = specifier["DefaultValue"] as? Bool
        }

        // Keys must be ones the app registers, or the switch changes nothing.
        #expect(Set(toggles.keys).isSubset(of: Set(registered.keys)))
        // Values are compared to FeatureFlags.registerDefaults() rather than read back: the
        // registration domain is process-wide and other suites register into it in parallel.
        #expect(toggles == ["open_contact_on_pin_tap": false, "hide_geocoding_toasts": true])
    }

    @Test func privacyManifestDeclaresTheUserDefaultsReason() throws {
        let manifest = try plist(appBundle.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"))
        let apis = try #require(manifest["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        let userDefaults = apis.first { $0["NSPrivacyAccessedAPIType"] as? String == "NSPrivacyAccessedAPICategoryUserDefaults" }
        #expect((userDefaults?["NSPrivacyAccessedAPITypeReasons"] as? [String])?.contains("CA92.1") == true)
    }
}

// MARK: - MapKit answers

struct EmptyGeocodeAnswerTests {

    @Test func noResultAndNoErrorIsAFailureNotAPin() {
        // Not remembered as "not found": with no error there's no telling it wasn't transient.
        guard case .failed = MapKitGeocoder.outcome(coordinate: nil, error: nil) else {
            Issue.record("Expected .failed")
            return
        }
    }
}
