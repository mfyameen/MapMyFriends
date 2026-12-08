//
//  MapViewController.swift
//  MapMyFriends
//

import Contacts
import ContactsUI
import MapKit
import SwiftUI
import UIKit

class MapViewController: UIViewController {

    // MARK: - Properties

    /// Contact store notifications are coalesced over this window so a burst of edits
    /// triggers a single refresh instead of one per notification.
    private let contactChangeDebounceInterval: TimeInterval

    let mapView = MKMapView()
    private let locationManager: LocationProviding
    private let contactsManager: ContactFetching
    private let geocodingManager: GeocodingManager
    /// The "Hide Mapping Progress" setting; tests pass their own instead of sharing UserDefaults.
    private let hidesGeocodingToasts: () -> Bool

    private var progressBanner: UIView?
    private var progressLabel: UILabel?
    /// Lets the map move on its own only for the launch view.
    private var camera = InitialCameraPolicy()
    private var isRefreshing = false
    /// Gates contact store changes until the initial geocoding pass has finished.
    private let contactChangeCoalescer = ContactChangeCoalescer()
    private var contactChangeDebounceWorkItem: DispatchWorkItem?
    /// A contacts fetch failed, or a lookup couldn't reach Apple Maps, this session; retried
    /// the next time the app comes to the foreground. Addresses Apple Maps can't find don't
    /// count: they're skipped without a lookup until their not-found entry expires, so a
    /// foreground refresh would only re-read every contact to skip them again.
    private(set) var hasUnmappedAddresses = false

    /// What the empty-map card says, or `nil` when it's hidden.
    enum EmptyState: Equatable {
        /// A complete fetch found no contact with an address.
        case noAddresses(limitedAccess: Bool)
        /// Contacts access is off. Shown after the denial alert so the map isn't left blank
        /// with no explanation once it's dismissed.
        case accessDenied
    }
    /// Set only from complete, successful fetches: denied or failed ones say nothing about
    /// what's in Contacts.
    private(set) var emptyState: EmptyState? {
        didSet { updateEmptyCard() }
    }
    private let emptyCard = EmptyMapCardView()

    /// Addresses that aren't on the map, keyed like pins (`UnmappedContact.key`).
    private var unmappedByKey: [String: UnmappedContact] = [:] {
        didSet { updateUnmappedButton() }
    }
    private let unmappedButton = UIButton(configuration: .filled())

    /// Contacts whose address isn't on the map, in list order.
    var unmappedContacts: [UnmappedContact] {
        unmappedByKey.values.sorted { a, b in
            switch a.fullName.localizedStandardCompare(b.fullName) {
            case .orderedAscending: true
            case .orderedDescending: false
            case .orderedSame: a.addressString.localizedStandardCompare(b.addressString) == .orderedAscending
            }
        }
    }

    /// Whether the "N not on the map" button is showing.
    var isShowingUnmappedButton: Bool { !unmappedButton.isHidden }

    /// Whether the "Mapping N of M contacts" banner is up (or fading in).
    var isShowingProgressBanner: Bool { progressBanner != nil }

    /// Location is asked for once: as soon as the first lookup finishes, so the prompt doesn't
    /// land on top of the Contacts one and there's something on the map to explain it. Not at
    /// the end of the run, which on first launch can be minutes away. Tapping the location
    /// button asks straight away.
    private var hasRequestedLocation = false

    /// The user moved the map by hand; from now on it never moves on its own.
    func userDidMoveMap() {
        camera.noteUserMovedMap()
    }

    // MARK: - Lifecycle

    /// Every dependency defaults to the real one; tests pass fakes. Defaults are built in the
    /// body because default-argument expressions can't touch main-actor state.
    init(
        contacts: ContactFetching? = nil,
        geocoding: GeocodingManager? = nil,
        location: LocationProviding? = nil,
        contactChangeDebounceInterval: TimeInterval = 1.0,
        hidesGeocodingToasts: (() -> Bool)? = nil
    ) {
        self.contactsManager = contacts ?? ContactsManager()
        self.geocodingManager = geocoding ?? GeocodingManager()
        self.locationManager = location ?? CLLocationManager()
        self.hidesGeocodingToasts = hidesGeocodingToasts ?? { FeatureFlags.hideGeocodingToasts }
        self.contactChangeDebounceInterval = contactChangeDebounceInterval
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        title = "Map My Friends"
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            image: UIImage(systemName: "info.circle"),
            style: .plain,
            target: self,
            action: #selector(showAbout)
        )

        setupMapView()
        setupOverlays()
        setupGeocodingCallbacks()
        setupLocationManager()
        observeContactChanges()
        loadContacts()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        contactChangeDebounceWorkItem?.cancel()
    }

    // MARK: - Map Setup

    private func setupMapView() {
        mapView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(mapView)
        NSLayoutConstraint.activate([
            mapView.topAnchor.constraint(equalTo: view.topAnchor),
            mapView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            mapView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            mapView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])

        mapView.delegate = self
        mapView.showsUserLocation = true

        ContactPinViews.register(on: mapView)

        let trackingButton = MKUserTrackingButton(mapView: mapView)
        trackingButton.translatesAutoresizingMaskIntoConstraints = false
        trackingButton.backgroundColor = .clear
        view.addSubview(trackingButton)
        NSLayoutConstraint.activate([
            trackingButton.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12),
            trackingButton.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
        ])

    }

    // MARK: - About

    @objc private func showAbout() {
        let aboutVC = UIHostingController(rootView: AboutView())
        aboutVC.modalPresentationStyle = .pageSheet
        present(aboutVC, animated: true)
    }

    // MARK: - Location

    private func setupLocationManager() {
        // Authorization is requested later, by `requestLocationIfNeeded`. If it was granted on
        // an earlier launch, setting the delegate is enough: the authorization callback starts
        // updates right away.
        locationManager.delegate = self
    }

    private func requestLocationIfNeeded() {
        guard !hasRequestedLocation else { return }
        hasRequestedLocation = true
        locationManager.requestWhenInUseAuthorization()
    }

    // MARK: - Contact Change Observation

    private func observeContactChanges() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(contactStoreDidChange),
            name: .CNContactStoreDidChange,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )
    }

    /// Failed geocodes otherwise wait for a relaunch or a contact edit. A refresh diffs them
    /// back in (they have no pin), and successful ones are cached so this is cheap.
    @objc private func appWillEnterForeground(_ notification: Notification) {
        guard hasUnmappedAddresses else { return }
        contactStoreDidChange(notification)
    }

    @objc private func contactStoreDidChange(_ notification: Notification) {
        switch contactChangeCoalescer.noteChange() {
        case .deferUntilInitialLoadCompletes:
            // Almost certainly the permission grant that kicked off the initial load.
            // It will be applied once that load has finished.
            break
        case .scheduleRefresh:
            scheduleContactRefresh()
        }
    }

    /// Coalesces rapid `CNContactStoreDidChange` bursts into a single refresh.
    private func scheduleContactRefresh() {
        contactChangeDebounceWorkItem?.cancel()

        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard !self.isRefreshing else {
                // A refresh is already in flight; retry after it settles so the change isn't lost.
                self.scheduleContactRefresh()
                return
            }
            self.refreshContacts()
        }

        contactChangeDebounceWorkItem = workItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + contactChangeDebounceInterval,
            execute: workItem
        )
    }

    // MARK: - Contacts & Geocoding

    private func loadContacts() {
        contactsManager.requestAccessAndFetch { [weak self] result in
            guard let self else { return }
            if case .success(let allAddresses) = result {
                self.geocodingManager.forgetAddresses(notIn: allAddresses)
                self.emptyState = allAddresses.isEmpty
                    ? .noAddresses(limitedAccess: self.contactsManager.hasLimitedAccess)
                    : nil
                if allAddresses.isEmpty {
                    // Nothing to geocode, so there's no completion to wait for.
                    self.requestLocationIfNeeded()
                }
            }
            guard case .success(let rawAddresses) = result, !rawAddresses.isEmpty else {
                if case .denied = result {
                    self.emptyState = .accessDenied
                    self.showContactsAccessDeniedAlert()
                } else if case .failed = result {
                    self.hasUnmappedAddresses = true
                }
                // No geocoding will run, so unblock refreshes explicitly.
                if self.contactChangeCoalescer.noteInitialLoadComplete() {
                    self.scheduleContactRefresh()
                }
                return
            }
            self.geocodingManager.process(
                addresses: rawAddresses,
                userLocation: self.locationManager.location?.coordinate
            )
        }
    }

    private func refreshContacts() {
        isRefreshing = true
        geocodingManager.cancel()
        // A cancelled run never completes, so nothing else would take its banner down. If this
        // refresh starts a new run, that run puts one back up.
        hideProgressBanner()

        contactsManager.requestAccessAndFetch { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let rawAddresses):
                self.geocodingManager.forgetAddresses(notIn: rawAddresses)
                self.emptyState = rawAddresses.isEmpty
                    ? .noAddresses(limitedAccess: self.contactsManager.hasLimitedAccess)
                    : nil
                self.diffAndUpdate(newAddresses: rawAddresses)
                if rawAddresses.isEmpty {
                    self.requestLocationIfNeeded()
                }
            case .denied:
                // Pins already on the map stay; the card says why nothing new will appear.
                self.emptyState = .accessDenied
            case .failed:
                // Not knowing what's in the store is not the same as it being empty:
                // leave every pin alone and try again later.
                self.hasUnmappedAddresses = true
            }
            self.isRefreshing = false
        }
    }

    /// - Parameter newAddresses: A complete, successful fetch. Revoked access and failed
    ///   enumerations never get here, so an empty list really means no contact has an address.
    private func diffAndUpdate(newAddresses: [ContactsManager.RawContactAddress]) {
        hasUnmappedAddresses = false

        let existingAnnotations = mapView.annotations.compactMap { $0 as? ContactAnnotation }
        let existingContacts = existingAnnotations.map { $0.mappedContact }

        let result = ContactDiffer.diff(newAddresses: newAddresses, existing: existingContacts)

        // Remove stale annotations
        let annotationsToRemove = result.toRemoveIndices.map { existingAnnotations[$0] }
        if !annotationsToRemove.isEmpty {
            mapView.removeAnnotations(annotationsToRemove)
        }

        // Forget unmapped entries for deleted contacts, and clear the ones about to be retried
        // (anything unmapped has no pin, so it's always in `toAdd`); the run reports them again.
        let currentKeys = Set(newAddresses.map { "\($0.contactID)|\($0.addressString)" })
        let retrying = Set(result.toAdd.map { "\($0.contactID)|\($0.addressString)" })
        unmappedByKey = unmappedByKey.filter { currentKeys.contains($0.key) && !retrying.contains($0.key) }

        // Geocode and add new addresses
        if !result.toAdd.isEmpty {
            geocodingManager.process(
                addresses: result.toAdd,
                userLocation: locationManager.location?.coordinate
            )
        }
    }

    private func setupGeocodingCallbacks() {
        geocodingManager.onContactResolved = { [weak self] mappedContact in
            guard let self else { return }
            let annotation = ContactAnnotation(mappedContact: mappedContact)
            self.mapView.addAnnotation(annotation)
            self.unmappedByKey["\(mappedContact.contactID)|\(mappedContact.addressString)"] = nil
            // A pin is on the map, so the location prompt has context.
            self.requestLocationIfNeeded()
        }

        geocodingManager.onSummary = { [weak self] summary in
            guard let self, !summary.unmapped.isEmpty else { return }
            for contact in summary.unmapped {
                self.unmappedByKey[contact.key] = contact
            }
            if summary.unmapped.contains(where: { $0.reason == .couldNotConnect }) {
                self.hasUnmappedAddresses = true
            }
        }

        geocodingManager.onProgress = { [weak self] completed, total in
            guard let self else { return }
            // Also when the first lookup found nothing: waiting for a pin could mean waiting
            // for the whole run.
            self.requestLocationIfNeeded()
            guard !self.hidesGeocodingToasts() else { return }
            self.updateProgressBanner(completed: completed, total: total)
        }

        geocodingManager.onComplete = { [weak self] failedCount in
            guard let self else { return }
            self.hideProgressBanner()
            self.centerOnAnnotationsIfNeeded()
            // Normally already asked during the run; this covers a run with nothing to look up
            // and no pins, such as every address being one Apple Maps couldn't find last time.
            self.requestLocationIfNeeded()
            if failedCount > 0, !self.hidesGeocodingToasts() {
                self.showGeocodingFailureBanner(count: failedCount)
            }

            // Apply any store change that arrived while the initial load was running.
            if self.contactChangeCoalescer.noteInitialLoadComplete() {
                self.scheduleContactRefresh()
            }
        }
    }

    // MARK: - Overlays

    private func setupOverlays() {
        // The map's own "Maps / Legal" attribution sits bottom-left and must stay visible, and
        // the tracking button is bottom-right, so these go at the top.
        emptyCard.translatesAutoresizingMaskIntoConstraints = false
        emptyCard.isHidden = true
        emptyCard.onAction = { [weak self] in
            switch self?.emptyState {
            case .noAddresses(limitedAccess: true):
                self?.showContactAccessPicker()
            case .accessDenied:
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            case .noAddresses(limitedAccess: false), nil:
                break
            }
        }
        view.addSubview(emptyCard)

        unmappedButton.translatesAutoresizingMaskIntoConstraints = false
        unmappedButton.isHidden = true
        unmappedButton.configuration?.baseBackgroundColor = .systemBackground
        unmappedButton.configuration?.baseForegroundColor = .label
        unmappedButton.configuration?.cornerStyle = .capsule
        unmappedButton.configuration?.image = UIImage(systemName: "mappin.slash")
        unmappedButton.configuration?.imagePadding = 6
        unmappedButton.configuration?.imageColorTransformer = UIConfigurationColorTransformer { _ in .systemOrange }
        unmappedButton.layer.shadowColor = UIColor.black.cgColor
        unmappedButton.layer.shadowOpacity = 0.15
        unmappedButton.layer.shadowRadius = 6
        unmappedButton.layer.shadowOffset = CGSize(width: 0, height: 2)
        unmappedButton.accessibilityHint = "Lists contacts whose address couldn't be placed on the map."
        unmappedButton.addAction(UIAction { [weak self] _ in self?.showUnmappedContacts() }, for: .primaryActionTriggered)
        view.addSubview(unmappedButton)

        NSLayoutConstraint.activate([
            emptyCard.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            emptyCard.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            emptyCard.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 16),
            emptyCard.widthAnchor.constraint(lessThanOrEqualToConstant: 420),
            {
                // Full width up to the cap, but give way to the 16 pt margins on phones.
                let preferred = emptyCard.widthAnchor.constraint(equalToConstant: 420)
                preferred.priority = .defaultHigh
                return preferred
            }(),
            unmappedButton.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            unmappedButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
        ])

        let gestures: [UIGestureRecognizer] = [UIPanGestureRecognizer(), UIPinchGestureRecognizer(), UIRotationGestureRecognizer()]
        for gesture in gestures {
            // Only listens: the map's own recognizers still do the panning and zooming.
            gesture.addTarget(self, action: #selector(mapGesture(_:)))
            gesture.cancelsTouchesInView = false
            gesture.delegate = self
            mapView.addGestureRecognizer(gesture)
        }
    }

    @objc private func mapGesture(_ gesture: UIGestureRecognizer) {
        if gesture.state == .began {
            userDidMoveMap()
        }
    }

    private func updateEmptyCard() {
        guard let emptyState else {
            emptyCard.isHidden = true
            return
        }
        switch emptyState {
        case .noAddresses(limitedAccess: true):
            emptyCard.configure(
                title: "No addresses in the contacts you shared",
                message: "Map My Friends can only see the contacts you chose to share, and none of them have an address.",
                actionTitle: "Share More Contacts"
            )
        case .noAddresses(limitedAccess: false):
            emptyCard.configure(
                title: "None of your contacts have an address yet",
                message: "Add an address to a contact in the Contacts app and they'll appear on the map.",
                actionTitle: nil
            )
        case .accessDenied:
            emptyCard.configure(
                title: "Contacts access is off",
                message: "Map My Friends needs access to your contacts to show them on the map.",
                actionTitle: "Open Settings"
            )
        }
        emptyCard.isHidden = false
    }

    private func updateUnmappedButton() {
        let count = unmappedByKey.count
        unmappedButton.isHidden = count == 0
        unmappedButton.configuration?.title = "\(count) not on the map"
    }

    private func showContactAccessPicker() {
        var host: UIHostingController<ContactAccessPickerHost>?
        let picker = ContactAccessPickerHost { [weak self] in
            // Called on pick or cancel; only dismiss our own transparent host once.
            guard let presented = host, presented.presentingViewController != nil else { return }
            host = nil
            self?.dismiss(animated: false)
            // Sharing more contacts doesn't post CNContactStoreDidChange, so reload explicitly.
            self?.scheduleContactRefresh()
        }
        let controller = UIHostingController(rootView: picker)
        controller.view.backgroundColor = .clear
        controller.modalPresentationStyle = .overFullScreen
        host = controller
        present(controller, animated: false)
    }

    private func showUnmappedContacts() {
        let list = UnmappedContactsView(
            contacts: unmappedContacts,
            onSelect: { [weak self] contact in
                self?.dismiss(animated: true) {
                    self?.openInContacts(contactID: contact.contactID, allowsEditing: true)
                }
            },
            onDone: { [weak self] in self?.dismiss(animated: true) }
        )
        let host = UIHostingController(rootView: list)
        host.sheetPresentationController?.detents = [.medium(), .large()]
        host.sheetPresentationController?.prefersGrabberVisible = true
        present(host, animated: true)
    }

    // MARK: - Progress Banner

    private func showProgressBanner() {
        guard progressBanner == nil else { return }

        let banner = UIView()
        banner.backgroundColor = UIColor.systemBackground.withAlphaComponent(0.95)
        banner.layer.cornerRadius = 12
        banner.layer.shadowColor = UIColor.black.cgColor
        banner.layer.shadowOpacity = 0.15
        banner.layer.shadowRadius = 8
        banner.layer.shadowOffset = CGSize(width: 0, height: 2)
        banner.translatesAutoresizingMaskIntoConstraints = false
        banner.alpha = 0

        let label = UILabel()
        label.font = .systemFont(ofSize: 14, weight: .medium)
        label.textColor = .label
        label.textAlignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false

        banner.addSubview(label)
        view.addSubview(banner)

        NSLayoutConstraint.activate([
            banner.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -16),
            banner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            banner.heightAnchor.constraint(equalToConstant: 44),
            label.leadingAnchor.constraint(equalTo: banner.leadingAnchor, constant: 20),
            label.trailingAnchor.constraint(equalTo: banner.trailingAnchor, constant: -20),
            label.centerYAnchor.constraint(equalTo: banner.centerYAnchor),
        ])

        progressBanner = banner
        progressLabel = label

        UIView.animate(withDuration: 0.25) {
            banner.alpha = 1
        }
    }

    private func updateProgressBanner(completed: Int, total: Int) {
        if progressBanner == nil {
            showProgressBanner()
        }
        progressLabel?.text = "Mapping \(completed) of \(total) contacts…"
    }

    private func hideProgressBanner() {
        guard let banner = progressBanner else { return }
        // Let go now, not after the fade: progress from a run starting meanwhile would otherwise
        // update this fading banner and then vanish with it.
        progressBanner = nil
        progressLabel = nil
        UIView.animate(withDuration: 0.25, animations: {
            banner.alpha = 0
        }, completion: { _ in
            banner.removeFromSuperview()
        })
    }

    // MARK: - Failure Banner

    private func showGeocodingFailureBanner(count: Int) {
        let noun = count == 1 ? "address" : "addresses"
        let label = UILabel()
        label.text = "\(count) \(noun) could not be mapped"
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .white
        label.textAlignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false

        // A UILabel ignores layoutMargins, so the padding comes from a container.
        let banner = UIView()
        banner.backgroundColor = UIColor.systemOrange
        banner.layer.cornerRadius = 10
        banner.translatesAutoresizingMaskIntoConstraints = false
        banner.alpha = 0
        banner.addSubview(label)
        view.addSubview(banner)

        NSLayoutConstraint.activate([
            banner.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -16),
            banner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            banner.heightAnchor.constraint(equalToConstant: 36),
            label.leadingAnchor.constraint(equalTo: banner.leadingAnchor, constant: 16),
            label.trailingAnchor.constraint(equalTo: banner.trailingAnchor, constant: -16),
            label.centerYAnchor.constraint(equalTo: banner.centerYAnchor),
        ])

        UIView.animate(withDuration: 0.25) { banner.alpha = 1 }

        // Auto-dismiss after 4 seconds
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            UIView.animate(withDuration: 0.25, animations: { banner.alpha = 0 }) { _ in
                banner.removeFromSuperview()
            }
        }
    }

    // MARK: - Map Centering

    private func centerOnAnnotationsIfNeeded() {
        let annotations = mapView.annotations.filter { !($0 is MKUserLocation) }
        guard !annotations.isEmpty, camera.shouldFrameContacts() else { return }

        let rect = annotations.reduce(MKMapRect.null) { rect, annotation in
            let point = MKMapPoint(annotation.coordinate)
            let annotationRect = MKMapRect(x: point.x - 1000, y: point.y - 1000, width: 2000, height: 2000)
            return rect.union(annotationRect)
        }

        mapView.setVisibleMapRect(rect, edgePadding: UIEdgeInsets(top: 60, left: 40, bottom: 60, right: 40), animated: true)
    }

    // MARK: - Alerts

    private func showContactsAccessDeniedAlert() {
        let alert = UIAlertController(
            title: "Contacts Access Required",
            message: "Please enable Contacts access in Settings to use Map My Friends.",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "Open Settings", style: .default) { _ in
            if let url = URL(string: UIApplication.openSettingsURLString) {
                UIApplication.shared.open(url)
            }
        })
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        present(alert, animated: true)
    }

    private func showLocationOffAlert() {
        let alert = UIAlertController(
            title: "Location Is Off",
            message: "To see where you are on the map, allow Location for Map My Friends in Settings.",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "Not Now", style: .cancel))
        alert.addAction(UIAlertAction(title: "Open Settings", style: .default) { _ in
            if let url = URL(string: UIApplication.openSettingsURLString) {
                UIApplication.shared.open(url)
            }
        })
        present(alert, animated: true)
    }
}

// MARK: - MKMapViewDelegate

extension MapViewController: MKMapViewDelegate {

    /// The location button only follows a location the app already has. Without permission it
    /// spins forever, so ask for it, or say where to turn it on.
    func mapView(_ mapView: MKMapView, didChange mode: MKUserTrackingMode, animated: Bool) {
        guard mode != .none else { return }
        switch locationManager.authorizationStatus {
        case .notDetermined:
            requestLocationIfNeeded()
        case .denied, .restricted:
            mapView.setUserTrackingMode(.none, animated: false)
            // Don't stack on top of a contact card or another alert.
            if presentedViewController == nil {
                showLocationOffAlert()
            }
        default:
            break
        }
    }

    func mapView(_ mapView: MKMapView, viewFor annotation: any MKAnnotation) -> MKAnnotationView? {
        ContactPinViews.view(for: annotation, in: mapView)
    }

    func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
        guard let cluster = view.annotation as? MKClusterAnnotation else { return }

        let members = cluster.memberAnnotations
        let action = ClusterTapResolver.action(
            members: members.map(\.coordinate),
            clusterCoordinate: cluster.coordinate,
            visibleSpan: mapView.region.span.latitudeDelta
        )

        switch action {
        case .showList:
            // Zooming won't separate these pins, so list them instead
            mapView.deselectAnnotation(cluster, animated: false)
            let sheet = UIAlertController(
                title: "\(members.count) contacts here",
                message: nil,
                preferredStyle: .actionSheet
            )
            let contacts = ClusterTapResolver.listOrder(members.compactMap { ($0 as? ContactAnnotation)?.mappedContact })
            for contact in contacts {
                sheet.addAction(UIAlertAction(title: contact.fullName, style: .default) { [weak self] _ in
                    // Same behavior as tapping a single pin's info button.
                    if FeatureFlags.openContactOnPinTap {
                        self?.openInContacts(contactID: contact.contactID)
                    } else {
                        self?.showCallMessageSheet(for: contact, from: view)
                    }
                })
            }
            sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            if let popover = sheet.popoverPresentationController {
                popover.sourceView = view
                popover.sourceRect = view.bounds
            }
            present(sheet, animated: true)

        case .zoom(let rect):
            userDidMoveMap()
            let padding = UIEdgeInsets(top: 60, left: 40, bottom: 60, right: 40)
            mapView.setVisibleMapRect(rect, edgePadding: padding, animated: true)
        }

        // Deselect so user can tap the same cluster again after it re-forms
        mapView.deselectAnnotation(cluster, animated: false)
    }

    func mapView(_ mapView: MKMapView, annotationView view: MKAnnotationView, calloutAccessoryControlTapped control: UIControl) {
        guard let annotation = view.annotation as? ContactAnnotation else { return }
        let contact = annotation.mappedContact

        if FeatureFlags.openContactOnPinTap {
            openInContacts(contactID: contact.contactID)
        } else {
            showCallMessageSheet(for: contact, from: control)
        }
    }

    /// - Parameter allowsEditing: `true` from the unmapped list, where the point is fixing
    ///   the address; saving triggers a contact refresh that re-geocodes it.
    private func openInContacts(contactID: String, allowsEditing: Bool = false) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let cnContact = try CNContactStore().unifiedContact(
                    withIdentifier: contactID,
                    keysToFetch: [CNContactViewController.descriptorForRequiredKeys()]
                )
                DispatchQueue.main.async {
                    let contactVC = CNContactViewController(for: cnContact)
                    contactVC.allowsEditing = allowsEditing
                    self?.navigationController?.pushViewController(contactVC, animated: true)
                }
            } catch {
                #if DEBUG
                print("[MapViewController] Failed to fetch contact: \(error)")
                #endif
                // Usually deleted since the pin was drawn (the refresh removing it is
                // debounced). Tapping must not just do nothing.
                DispatchQueue.main.async {
                    let alert = UIAlertController(
                        title: "Couldn't Open Contact",
                        message: "This contact may have been deleted or is no longer shared with Map My Friends.",
                        preferredStyle: .alert
                    )
                    alert.addAction(UIAlertAction(title: "OK", style: .cancel))
                    self?.present(alert, animated: true)
                }
            }
        }
    }

    private func showCallMessageSheet(for contact: MappedContact, from sourceView: UIView) {
        guard let phone = contact.phoneNumber, !phone.isEmpty else {
            let alert = UIAlertController(
                title: contact.fullName,
                message: "No phone number available for this contact.",
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(title: "OK", style: .cancel))
            present(alert, animated: true)
            return
        }

        let sheet = UIAlertController(title: contact.fullName, message: phone, preferredStyle: .actionSheet)

        if let callURL = PhoneDialer.callURL(for: phone) {
            sheet.addAction(UIAlertAction(title: "Call", style: .default) { _ in
                UIApplication.shared.open(callURL)
            })
        }

        if let messageURL = PhoneDialer.messageURL(for: phone) {
            sheet.addAction(UIAlertAction(title: "Message", style: .default) { _ in
                UIApplication.shared.open(messageURL)
            })
        }

        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))

        if let popover = sheet.popoverPresentationController {
            popover.sourceView = sourceView
            popover.sourceRect = sourceView.bounds
        }

        present(sheet, animated: true)
    }
}

// MARK: - CLLocationManagerDelegate

extension MapViewController: CLLocationManagerDelegate {

    /// A fix older than this is iOS's last known location — possibly from another city —
    /// not where the user is now.
    private static let maxLocationAge: TimeInterval = 60

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        // Delivered oldest first; only a fresh, valid fix counts. Keep listening otherwise.
        guard let location = locations.last,
              location.horizontalAccuracy >= 0,
              -location.timestamp.timeIntervalSinceNow < Self.maxLocationAge
        else { return }
        // One fix is all this manager is for: the launch view and sorting nearby contacts
        // first (via `locationManager.location`). The map tracks the blue dot on its own, so leaving
        // GPS running would only drain the battery.
        locationManager.stopUpdatingLocation()
        guard camera.shouldCenterOnUser() else { return }

        let region = MKCoordinateRegion(
            center: location.coordinate,
            span: MKCoordinateSpan(latitudeDelta: 0.1, longitudeDelta: 0.1)
        )
        mapView.setRegion(region, animated: true)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: any Error) {
        // `.locationUnknown` is temporary and updates continue; a denial won't recover.
        if (error as? CLError)?.code == .denied {
            locationManager.stopUpdatingLocation()
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        // The injected manager, not `manager`, so tests can set the status.
        switch locationManager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            locationManager.startUpdatingLocation()
        case .denied, .restricted:
            // Tapped the location button, then Don't Allow: no location is coming, so stop
            // its spinner. They just chose this, so no alert.
            if mapView.userTrackingMode != .none {
                mapView.setUserTrackingMode(.none, animated: false)
            }
        default:
            break
        }
    }
}

// MARK: - UIGestureRecognizerDelegate

extension MapViewController: UIGestureRecognizerDelegate {

    /// The "user moved the map" listeners run alongside MapKit's own gestures.
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }
}
