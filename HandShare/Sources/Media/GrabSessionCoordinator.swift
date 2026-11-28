import AVFoundation
import Combine
import CoreTransferable
import Foundation
import Photos
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

private struct PickedMediaFile: Transferable, Sendable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .item) { received in
            let tempDir = FileManager.default.temporaryDirectory
            let ext = received.file.pathExtension
            let name = "picker_\(UUID().uuidString)\(ext.isEmpty ? "" : ".\(ext)")"
            let dest = tempDir.appendingPathComponent(name)
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.copyItem(at: received.file, to: dest)
            return Self(url: dest)
        }
    }
}

private enum PendingOutgoingPayload {
    case asset(PHAsset)
    case stagedFile(url: URL, metadata: HandShareFileMetadata)
}

@MainActor
final class GrabSessionCoordinator: ObservableObject {
    static let shared = GrabSessionCoordinator()

    @Published private(set) var status: GrabStatus = .idle
    @Published private(set) var transferState: TransferState = .idle
    @Published private(set) var grabbedAssets: [PHAsset] = []
    @Published private(set) var stagedIncoming: [StagedIncomingItem] = []
    @Published private(set) var selectedTargetEndpointId: String?
    @Published private(set) var selectedTargetName: String?

    @Published var isRadarActive: Bool = false
    @Published var isEdgeGlowVisible: Bool = false
    @Published var isHoldingCard: Bool = false {
        didSet {
            detector.allowOkHaptic = isHoldingCard
        }
    }
    @Published var isHeldCardDocked: Bool = false
    @Published var showAlreadySelectedPill: Bool = false
    @Published var floatingPreviewImage: UIImage?
    @Published var activeCatchPreviewItem: StagedIncomingItem?
    @Published var caughtBannerMessage: String?
    @Published var autoOpenedAsset: PHAsset?
    @Published private(set) var fallbackPickedCount: Int = 0

    let lan = LanTransportService.shared
    let photos = PhotoLibraryService.shared
    let history = TransferHistoryStore.shared
    let detector = CameraHandDetector()
    let prefs = AppPreferences.shared

    private var cancellables = Set<AnyCancellable>()
    private var lastCatchTime: Date = .distantPast
    private var lastCatchPeerEndpointId: String?
    private var lastIncomingSenderEndpointId: String?
    private var lastArmedPeerEndpointId: String?
    private var previewTempFileURLs: [URL] = []
    private var lastHandledGrabSeq: Int64 = 0
    private var radarTimeoutWorkItem: DispatchWorkItem?
    private var catchTimeoutWorkItem: DispatchWorkItem?
    private var alreadyPillWorkItem: DispatchWorkItem?
    private var activeViewerAsset: PHAsset?
    private var isViewerOpen = false
    private var sendQueueTask: Task<Void, Never>?
    private var pendingOutgoingPayloads: [PendingOutgoingPayload] = []
    private var isSendingBatch = false
    private var dropConfirmedByReceiver = false

    var heldCardStackCount: Int {
        max(1, grabbedAssets.count + fallbackPickedCount)
    }

    private init() {
        PhotoLibraryService.cleanupTemporaryFiles()
        wireLanCallbacks()
        wireGestureCallbacks()
    }

    func setActiveViewerAsset(_ asset: PHAsset?, isOpen: Bool) {
        isViewerOpen = isOpen
        let changed = activeViewerAsset?.localIdentifier != asset?.localIdentifier
        activeViewerAsset = isOpen ? asset : nil
        if changed || !isOpen {
            detector.resetGrabStateMachine(preserveSustainedFistGuard: true)
            isEdgeGlowVisible = false
        }
        if isOpen, let asset, isHoldingCard && isAlreadyGrabbed(asset) {
            triggerAlreadySelectedPill()
        }
    }

    func startNetworking() {
        lan.start()
    }

    func selectPeer(_ peer: HandSharePeer) {
        selectedTargetEndpointId = peer.endpointId
        selectedTargetName = peer.name
        lan.connectToPeer(peer)
    }

    func selectedPeer() -> HandSharePeer? {
        if let sel = selectedTargetEndpointId,
           let found = lan.peers.first(where: { $0.endpointId == sel }) {
            return found
        }
        return lan.peers.first(where: { $0.isConnected }) ?? lan.peers.first
    }

    func isAlreadyGrabbed(_ asset: PHAsset) -> Bool {
        grabbedAssets.contains(where: { $0.localIdentifier == asset.localIdentifier })
    }

    func toggleRadar(for asset: PHAsset?) {
        if isRadarActive && status.isSenderHolding {
            extendRadarTimeout()
            HapticEngine.shared.handDetected()
            return
        }
        setRadarActive(!isRadarActive)
    }

    func setRadarActive(_ active: Bool) {
        guard isRadarActive != active else { return }
        isRadarActive = active
        radarTimeoutWorkItem?.cancel()
        radarTimeoutWorkItem = nil

        if active {
            lastHandledGrabSeq = 0
            HapticEngine.shared.handDetected()
            detector.strictIntentMode = (status != .waitingToCatch)
            detector.sensitivity = prefs.gestureSensitivity
            detector.resetGrabStateMachine(preserveSustainedFistGuard: false)
            Task { await detector.requestPermissionAndStart() }
            extendRadarTimeout()
        } else {
            isEdgeGlowVisible = false
            if !isHoldingCard && status != .waitingToCatch {
                detector.stop()
            }
        }
    }

    func extendRadarTimeout() {
        radarTimeoutWorkItem?.cancel()
        guard isRadarActive else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isRadarActive else { return }
            if self.isHoldingCard || self.status.isSenderHolding {
                self.extendRadarTimeout()
                return
            }
            self.setRadarActive(false)
        }
        radarTimeoutWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 7.0, execute: work)
    }

    func grabAsset(_ asset: PHAsset, fromViewer: Bool = true) {
        if status == .waitingToCatch || isInPostCatchCooldown() { return }
        if isAlreadyGrabbed(asset) {
            triggerAlreadySelectedPill()
            return
        }
        if let topAsset = asset as PHAsset? {
            if !grabbedAssets.contains(where: { $0.localIdentifier == topAsset.localIdentifier }) {
                grabbedAssets.append(topAsset)
            }
        }
        isEdgeGlowVisible = false
        isHoldingCard = true
        isHeldCardDocked = !fromViewer
        status = .photoGrabbed
        dropConfirmedByReceiver = false
        HapticEngine.shared.grabSuccess()

        Task {
            await loadFloatingPreview(for: asset)
        }

        queueAndSendAsset(asset)
    }

    func grabMultipleAssets(_ assets: [PHAsset]) {
        guard !assets.isEmpty else { return }
        if status == .waitingToCatch || isInPostCatchCooldown() { return }
        let newAssets = assets.filter { !isAlreadyGrabbed($0) }
        guard !newAssets.isEmpty else {
            triggerAlreadySelectedPill()
            return
        }
        grabbedAssets.append(contentsOf: newAssets)
        guard let last = newAssets.last else { return }
        isHoldingCard = true
        isHeldCardDocked = false
        status = .photoGrabbed
        dropConfirmedByReceiver = false
        HapticEngine.shared.grabSuccess()
        Task {
            await loadFloatingPreview(for: last)
        }
        for asset in newAssets {
            queueAndSendAsset(asset)
        }
    }

    private func loadFloatingPreview(for asset: PHAsset) async {
        if let thumb = await requestThumbnailAsync(for: asset, size: CGSize(width: 600, height: 600)) {
            floatingPreviewImage = thumb
        } else if let full = await photos.requestFullImage(for: asset) {
            floatingPreviewImage = full
        }
    }

    func handlePhotosPickerSelection(_ items: [PhotosPickerItem]) async {
        guard !items.isEmpty else { return }
        if status == .waitingToCatch || isInPostCatchCooldown() { return }

        var fetchedById: [String: PHAsset] = [:]
        let ids = items.compactMap { $0.itemIdentifier }
        if !ids.isEmpty {
            let result = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
            result.enumerateObjects { asset, _, _ in
                fetchedById[asset.localIdentifier] = asset
            }
        }

        var matchedAssets: [PHAsset] = []
        var fallbackItems: [PhotosPickerItem] = []
        for item in items {
            if let id = item.itemIdentifier, let asset = fetchedById[id] {
                matchedAssets.append(asset)
            } else {
                fallbackItems.append(item)
            }
        }

        if matchedAssets.count == 1 && fallbackItems.isEmpty {
            grabAsset(matchedAssets[0], fromViewer: false)
        } else if !matchedAssets.isEmpty {
            grabMultipleAssets(matchedAssets)
        }

        guard !fallbackItems.isEmpty else { return }
        var stagedPayloads: [(URL, HandShareFileMetadata, UIImage?)] = []
        for item in fallbackItems {
            guard let staged = await stagePickerItemToTempFile(item) else { continue }
            stagedPayloads.append(staged)
        }
        guard !stagedPayloads.isEmpty else { return }

        fallbackPickedCount += stagedPayloads.count
        isHoldingCard = true
        isHeldCardDocked = false
        status = .photoGrabbed
        dropConfirmedByReceiver = false
        HapticEngine.shared.grabSuccess()
        if let lastPreview = stagedPayloads.last(where: { $0.2 != nil })?.2, floatingPreviewImage == nil {
            floatingPreviewImage = lastPreview
        }
        for (url, meta, _) in stagedPayloads {
            pendingOutgoingPayloads.append(.stagedFile(url: url, metadata: meta))
        }
        if !isSendingBatch {
            processSendQueue()
        }
    }

    private func stagePickerItemToTempFile(_ item: PhotosPickerItem) async -> (URL, HandShareFileMetadata, UIImage?)? {
        guard let picked = try? await item.loadTransferable(type: PickedMediaFile.self) else {
            return nil
        }
        let url = picked.url
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let sizeBytes = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        guard sizeBytes > 0 else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }

        let rawMime = item.supportedContentTypes.first?.preferredMIMEType ?? "application/octet-stream"
        let rawMeta = HandShareFileMetadata(
            fileName: url.lastPathComponent,
            mimeType: rawMime,
            sizeBytes: sizeBytes,
            payloadId: 0
        )
        let meta = HandShareFileMetadata.corrected(forFileAt: url, metadata: rawMeta)
        let preview = meta.isVideo ? generateVideoThumbnail(url: url) : UIImage(contentsOfFile: url.path)
        return (url, meta, preview)
    }

    private func generateVideoThumbnail(url: URL) -> UIImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 480)
        guard let cg = try? generator.copyCGImage(at: .zero, actualTime: nil) else { return nil }
        return UIImage(cgImage: cg)
    }

    func cancelHeldGrab() {
        sendQueueTask?.cancel()
        sendQueueTask = nil
        clearPendingPayloads()
        isSendingBatch = false
        grabbedAssets.removeAll()
        fallbackPickedCount = 0
        floatingPreviewImage = nil
        isHoldingCard = false
        isHeldCardDocked = false
        isEdgeGlowVisible = false
        showAlreadySelectedPill = false
        lastArmedPeerEndpointId = nil
        status = .idle
        transferState = .idle
        lastHandledGrabSeq = 0
        detector.resetGrabStateMachine(preserveSustainedFistGuard: true)
        setRadarActive(false)

        if let peer = selectedPeer() {
            lan.sendControlMessage(endpointId: peer.endpointId, command: "CANCEL_ARMED")
        }
    }

    func commitCatchNow() {
        guard !stagedIncoming.isEmpty else { return }
        let items = stagedIncoming
        let senderEp = lastIncomingSenderEndpointId ?? selectedPeer()?.endpointId
        stagedIncoming.removeAll()
        catchTimeoutWorkItem?.cancel()
        catchTimeoutWorkItem = nil
        isEdgeGlowVisible = false
        lastCatchTime = Date()
        lastCatchPeerEndpointId = senderEp
        status = .photoCaught
        HapticEngine.shared.teleportSuccess()

        if let senderEp {
            lan.sendControlMessage(endpointId: senderEp, command: "DROP_CONFIRMED")
        }

        Task {
            var savedCount = 0
            var firstSavedAssetId: String?
            var lastSavedItem: StagedIncomingItem?

            for item in items {
                let assetId = await photos.saveMediaToPhotosLibrary(fileURL: item.fileURL, metadata: item.metadata)
                let savedOk = (assetId != nil)
                history.recordTransfer(
                    fileName: item.metadata.fileName,
                    mimeType: item.metadata.mimeType,
                    sizeBytes: item.metadata.sizeBytes,
                    remoteName: item.senderName,
                    isSender: false,
                    success: savedOk,
                    localAssetIdentifier: assetId,
                    cachedRelativePath: nil
                )
                if savedOk {
                    savedCount += 1
                    if firstSavedAssetId == nil { firstSavedAssetId = assetId }
                    lastSavedItem = item
                    prefs.receivedCount += 1
                    previewTempFileURLs.append(item.fileURL)
                } else {
                    try? FileManager.default.removeItem(at: item.fileURL)
                }
            }

            if savedCount > 0, let last = lastSavedItem {
                if prefs.autoOpenReceivedMedia,
                   let id = firstSavedAssetId,
                   let savedAsset = photos.asset(forIdentifier: id) {
                    cleanupPreviewTempFiles()
                    autoOpenedAsset = savedAsset
                    activeCatchPreviewItem = nil
                    caughtBannerMessage = nil
                } else {
                    activeCatchPreviewItem = last
                    caughtBannerMessage = savedCount > 1
                        ? "\(savedCount) archivos guardados en Fotos"
                        : "\(last.metadata.fileName) guardado"
                }
            } else {
                transferState = .failed("No se pudo guardar en Fototeca (revisa permisos o formato)")
                status = .failed("No se pudo guardar en Fototeca")
                activeCatchPreviewItem = nil
                caughtBannerMessage = nil
            }

            try? await Task.sleep(nanoseconds: 2_400_000_000)
            if status == .photoCaught || (status != .waitingToCatch && !isHoldingCard) {
                if case .failed = status {
                    status = .idle
                } else if status == .photoCaught {
                    status = .idle
                }
                if !isHoldingCard {
                    detector.stop()
                }
            }
        }
    }

    func dismissCatchPreview() {
        activeCatchPreviewItem = nil
        caughtBannerMessage = nil
        cleanupPreviewTempFiles()
    }

    private func cleanupPreviewTempFiles() {
        for url in previewTempFileURLs {
            try? FileManager.default.removeItem(at: url)
        }
        previewTempFileURLs.removeAll()
    }

    func triggerAlreadySelectedPill() {
        alreadyPillWorkItem?.cancel()
        showAlreadySelectedPill = true
        let work = DispatchWorkItem { [weak self] in
            self?.showAlreadySelectedPill = false
        }
        alreadyPillWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.35, execute: work)
    }

    private func isInPostCatchCooldown() -> Bool {
        Date().timeIntervalSince(lastCatchTime) < 8.0
    }

    private func requestThumbnailAsync(for asset: PHAsset, size: CGSize = CGSize(width: 480, height: 480)) async -> UIImage? {
        await withCheckedContinuation { cont in
            photos.requestThumbnail(for: asset, targetSize: size) { img in
                cont.resume(returning: img)
            }
        }
    }

    private func wireLanCallbacks() {
        lan.onPeerConnected = { [weak self] peer in
            guard let self else { return }
            if self.selectedTargetEndpointId == nil {
                self.selectedTargetEndpointId = peer.endpointId
                self.selectedTargetName = peer.name
            }
            if self.isHoldingCard && !self.pendingOutgoingPayloads.isEmpty && !self.isSendingBatch {
                self.processSendQueue()
            }
        }

        lan.onControlMessage = { [weak self] senderEp, cmd in
            guard let self else { return }
            switch cmd {
            case "PHOTO_ARMED_IN_HAND":
                if self.isHoldingCard || self.status.isSenderHolding {
                    return
                }
                self.lastIncomingSenderEndpointId = senderEp
                self.enterWaitingToCatchMode()
            case "CANCEL_ARMED":
                if self.status == .waitingToCatch {
                    self.clearStagedIncoming()
                    self.status = .idle
                    self.isEdgeGlowVisible = false
                    if self.isRadarActive && !self.isHoldingCard {
                        self.setRadarActive(false)
                    }
                }
            case "DROP_CONFIRMED":
                self.dropConfirmedByReceiver = true
                HapticEngine.shared.teleportSuccess()
                if !self.isSendingBatch && self.pendingOutgoingPayloads.isEmpty {
                    self.completeHeldDelivery()
                }
            default:
                break
            }
        }

        lan.onIncomingProgress = { [weak self] _, _, transferred, total in
            self?.transferState = .receiving(fileName: "Recibiendo...", bytesTransferred: transferred, totalBytes: total)
        }

        lan.onIncomingFileReady = { [weak self] senderEp, item in
            guard let self else { return }
            self.lastIncomingSenderEndpointId = senderEp
            let withinBatchFollowUp = self.lastCatchPeerEndpointId == senderEp &&
                Date().timeIntervalSince(self.lastCatchTime) < 14.0 &&
                self.status != .waitingToCatch
            if withinBatchFollowUp {
                Task {
                    let assetId = await self.photos.saveMediaToPhotosLibrary(fileURL: item.fileURL, metadata: item.metadata)
                    let savedOk = (assetId != nil)
                    self.history.recordTransfer(
                        fileName: item.metadata.fileName,
                        mimeType: item.metadata.mimeType,
                        sizeBytes: item.metadata.sizeBytes,
                        remoteName: item.senderName,
                        isSender: false,
                        success: savedOk,
                        localAssetIdentifier: assetId,
                        cachedRelativePath: nil
                    )
                    if savedOk {
                        self.prefs.receivedCount += 1
                        self.lan.sendControlMessage(endpointId: senderEp, command: "DROP_CONFIRMED")
                        self.transferState = .completed(fileName: item.metadata.fileName, isSender: false)
                    } else {
                        self.transferState = .failed("No se pudo guardar \(item.metadata.fileName)")
                    }
                    try? FileManager.default.removeItem(at: item.fileURL)
                }
                return
            }

            let wasOpenHand = self.detector.handVisible &&
                (self.detector.gestureState == .handOpen || self.detector.gestureState == .released)
            self.stagedIncoming.append(item)
            self.transferState = .completed(fileName: item.metadata.fileName, isSender: false)
            if self.status != .waitingToCatch {
                self.enterWaitingToCatchMode()
            }
            if wasOpenHand {
                self.commitCatchNow()
            }
        }
    }

    private func enterWaitingToCatchMode() {
        status = .waitingToCatch
        detector.strictIntentMode = false
        detector.sensitivity = prefs.gestureSensitivity
        detector.resetGrabStateMachine(preserveSustainedFistGuard: false)
        Task { await detector.requestPermissionAndStart() }

        catchTimeoutWorkItem?.cancel()
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.status == .waitingToCatch else { return }
            self.clearStagedIncoming()
            self.status = .idle
            self.isEdgeGlowVisible = false
            self.detector.stop()
        }
        catchTimeoutWorkItem = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 45.0, execute: timeout)
    }

    private func clearStagedIncoming() {
        for item in stagedIncoming {
            try? FileManager.default.removeItem(at: item.fileURL)
        }
        stagedIncoming.removeAll()
    }

    private func wireGestureCallbacks() {
        detector.grabEvents
            .receive(on: DispatchQueue.main)
            .sink { [weak self] grabSeq in
                guard let self else { return }
                guard grabSeq > self.lastHandledGrabSeq else { return }
                self.lastHandledGrabSeq = grabSeq
                self.handleFistGrab(seq: grabSeq)
            }
            .store(in: &cancellables)

        detector.$gestureState
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                guard let self else { return }
                if self.status == .waitingToCatch {
                    switch state {
                    case .grabbed:
                        self.isEdgeGlowVisible = self.prefs.edgeGlowEnabled
                    case .handOpen, .released:
                        if !self.stagedIncoming.isEmpty && self.detector.handVisible {
                            self.commitCatchNow()
                        }
                    case .idle:
                        if !self.detector.handVisible {
                            self.isEdgeGlowVisible = false
                        }
                    default:
                        break
                    }
                    return
                }

                guard self.isRadarActive || self.isHoldingCard else { return }
                switch state {
                case .handOpen:
                    self.extendRadarTimeout()
                    if let current = self.activeViewerAsset, self.isAlreadyGrabbed(current) {
                        self.isEdgeGlowVisible = false
                        self.triggerAlreadySelectedPill()
                    } else if self.isViewerOpen, self.activeViewerAsset != nil {
                        self.isEdgeGlowVisible = self.prefs.edgeGlowEnabled
                    }
                case .okSign:
                    if self.isHoldingCard {
                        self.isHeldCardDocked = false
                    }
                case .idle:
                    self.isEdgeGlowVisible = false
                default:
                    break
                }
            }
            .store(in: &cancellables)
    }

    private func handleFistGrab(seq: Int64) {
        if status == .waitingToCatch || isInPostCatchCooldown() {
            detector.rearmIfStillCompleted(seq)
            return
        }
        guard isViewerOpen, let asset = activeViewerAsset else {
            detector.rearmIfStillCompleted(seq)
            return
        }
        if isAlreadyGrabbed(asset) {
            triggerAlreadySelectedPill()
            detector.rearmIfStillCompleted(seq)
            return
        }
        grabAsset(asset, fromViewer: true)
    }

    private func clearPendingPayloads() {
        for payload in pendingOutgoingPayloads {
            if case let .stagedFile(url, _) = payload {
                try? FileManager.default.removeItem(at: url)
            }
        }
        pendingOutgoingPayloads.removeAll()
    }

    private func queueAndSendAsset(_ asset: PHAsset) {
        pendingOutgoingPayloads.append(.asset(asset))
        if !isSendingBatch {
            processSendQueue()
        }
    }

    private func processSendQueue() {
        guard !isSendingBatch else { return }
        isSendingBatch = true
        sendQueueTask = Task {
            defer { isSendingBatch = false }
            while !Task.isCancelled && !pendingOutgoingPayloads.isEmpty {
                guard let peer = selectedPeer() else {
                    // Wait while held card floats until user connects a PC/Android or taps Cancelar
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    continue
                }
                let payload = pendingOutgoingPayloads.removeFirst()
                status = .teleporting
                transferState = .preparing("Preparando archivo...")

                let tempURL: URL
                let meta: HandShareFileMetadata
                let assetId: String?

                switch payload {
                case let .asset(asset):
                    guard let exported = await photos.exportAssetToTemporaryFile(asset) else {
                        transferState = .failed("No se pudo exportar desde Fotos")
                        continue
                    }
                    tempURL = exported.fileURL
                    meta = HandShareFileMetadata(
                        fileName: exported.fileName,
                        mimeType: exported.mimeType,
                        sizeBytes: exported.sizeBytes,
                        payloadId: 0
                    )
                    assetId = asset.localIdentifier
                case let .stagedFile(url, stagedMeta):
                    tempURL = url
                    meta = stagedMeta
                    assetId = nil
                }
                defer { try? FileManager.default.removeItem(at: tempURL) }

                if lastArmedPeerEndpointId != peer.endpointId {
                    lastArmedPeerEndpointId = peer.endpointId
                    lan.sendControlMessage(endpointId: peer.endpointId, command: "PHOTO_ARMED_IN_HAND")
                }
                let ok = await lan.sendFileBlocking(
                    endpointId: peer.endpointId,
                    fileURL: tempURL,
                    metadata: meta
                ) { [weak self] sent, total in
                    Task { @MainActor in
                        self?.transferState = .sending(
                            fileName: meta.fileName,
                            bytesTransferred: sent,
                            totalBytes: total
                        )
                    }
                }
                if ok {
                    history.recordTransfer(
                        fileName: meta.fileName,
                        mimeType: meta.mimeType,
                        sizeBytes: meta.sizeBytes,
                        remoteName: peer.name,
                        isSender: true,
                        success: true,
                        localAssetIdentifier: assetId,
                        cachedRelativePath: nil
                    )
                    prefs.sentCount += 1
                    transferState = .completed(fileName: meta.fileName, isSender: true)
                } else {
                    history.recordTransfer(
                        fileName: meta.fileName,
                        mimeType: meta.mimeType,
                        sizeBytes: meta.sizeBytes,
                        remoteName: peer.name,
                        isSender: true,
                        success: false,
                        localAssetIdentifier: assetId,
                        cachedRelativePath: nil
                    )
                    transferState = .failed("Error enviando \(meta.fileName)")
                }
            }
            isSendingBatch = false
            if isHoldingCard {
                if dropConfirmedByReceiver {
                    completeHeldDelivery()
                } else {
                    status = .photoGrabbed
                }
            }
        }
    }

    private func completeHeldDelivery() {
        isHoldingCard = false
        isHeldCardDocked = false
        isEdgeGlowVisible = false
        grabbedAssets.removeAll()
        fallbackPickedCount = 0
        lastArmedPeerEndpointId = nil
        floatingPreviewImage = nil
        clearPendingPayloads()
        status = .completed
        setRadarActive(false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            if self?.status == .completed {
                self?.status = .idle
            }
        }
    }
}
