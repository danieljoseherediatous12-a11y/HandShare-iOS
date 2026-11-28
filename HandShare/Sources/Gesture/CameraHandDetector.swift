import AVFoundation
import Combine
import Foundation
import UIKit
import Vision

@MainActor
final class CameraHandDetector: NSObject, ObservableObject {
    @Published private(set) var gestureState: GestureState = .idle
    @Published private(set) var handVisible: Bool = false
    @Published private(set) var isRunning: Bool = false
    @Published private(set) var authorizationStatus: AVAuthorizationStatus = .notDetermined
    @Published private(set) var cameraPermissionGranted: Bool = false
    @Published private(set) var cameraUnavailableReason: String?

    var hasFrontCamera: Bool {
        AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) != nil
    }

    var isDeniedOrRestricted: Bool {
        authorizationStatus == .denied || authorizationStatus == .restricted
    }

    let grabEvents = PassthroughSubject<Int64, Never>()

    private nonisolated let stateMachine = GrabStateMachine()
    private nonisolated let session = AVCaptureSession()
    private nonisolated let sessionQueue = DispatchQueue(label: "com.handshare.camera.session")
    private nonisolated let outputQueue = DispatchQueue(label: "com.handshare.camera.vision")
    private nonisolated let handPoseRequest: VNDetectHumanHandPoseRequest = {
        let req = VNDetectHumanHandPoseRequest()
        req.maximumHandCount = 1
        return req
    }()

    private nonisolated let syncLock = NSLock()
    private nonisolated(unsafe) var _isProcessingFrame = false
    private nonisolated(unsafe) var _isConfigured = false
    private nonisolated(unsafe) var _strictModeStorage = true
    private nonisolated(unsafe) var _sensitivityStorage = 1
    private nonisolated(unsafe) var _allowOkHaptic = false
    private nonisolated(unsafe) var _sessionGeneration: Int64 = 0
    private nonisolated(unsafe) var _wantRunning = false
    private nonisolated(unsafe) var _videoOrientation: AVCaptureVideoOrientation = .portrait
    private nonisolated(unsafe) var videoOutput: AVCaptureVideoDataOutput?
    private nonisolated(unsafe) var observerTokens: [NSObjectProtocol] = []

    var strictIntentMode: Bool = true {
        didSet {
            syncLock.lock()
            _strictModeStorage = strictIntentMode
            syncLock.unlock()
        }
    }

    var sensitivity: Int = 1 {
        didSet {
            syncLock.lock()
            _sensitivityStorage = sensitivity
            syncLock.unlock()
        }
    }

    var allowOkHaptic: Bool = false {
        didSet {
            syncLock.lock()
            _allowOkHaptic = allowOkHaptic
            syncLock.unlock()
        }
    }

    var previewSession: AVCaptureSession { session }

    override init() {
        super.init()
        refreshPermissionStatus()
        registerSessionObservers()
    }

    deinit {
        for token in observerTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    func refreshInterfaceOrientation() {
        let orientation: AVCaptureVideoOrientation = switch activeInterfaceOrientation() {
        case .landscapeLeft: .landscapeLeft
        case .landscapeRight: .landscapeRight
        case .portraitUpsideDown: .portraitUpsideDown
        default: .portrait
        }
        syncLock.lock()
        _videoOrientation = orientation
        let out = videoOutput
        syncLock.unlock()

        sessionQueue.async {
            if let conn = out?.connection(with: .video), conn.isVideoOrientationSupported {
                conn.videoOrientation = orientation
                if conn.isVideoMirroringSupported {
                    conn.isVideoMirrored = true
                }
            }
        }
    }

    private func activeInterfaceOrientation() -> UIInterfaceOrientation {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first?.interfaceOrientation ?? .portrait
    }

    private func registerSessionObservers() {
        let nc = NotificationCenter.default
        let t1 = nc.addObserver(forName: .AVCaptureSessionWasInterrupted, object: session, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isRunning = false
            }
        }
        let t2 = nc.addObserver(forName: .AVCaptureSessionInterruptionEnded, object: session, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.resumeIfNeeded()
            }
        }
        let t3 = nc.addObserver(forName: .AVCaptureSessionRuntimeError, object: session, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isRunning = false
                self?.resumeIfNeeded()
            }
        }
        observerTokens = [t1, t2, t3]
    }

    func resumeIfNeeded() {
        syncLock.lock()
        let shouldRun = _wantRunning
        syncLock.unlock()
        if shouldRun {
            start()
        }
    }

    func refreshPermissionStatus() {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        authorizationStatus = status
        cameraPermissionGranted = (status == .authorized)
        if cameraPermissionGranted && hasFrontCamera {
            if cameraUnavailableReason?.contains("Ajustes") == true || cameraUnavailableReason?.contains("denegado") == true {
                cameraUnavailableReason = nil
            }
        }
    }

    @discardableResult
    func requestPermissionAndStart() async -> Bool {
        refreshPermissionStatus()
        if authorizationStatus == .authorized {
            start()
            return hasFrontCamera
        }
        if authorizationStatus == .notDetermined {
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            refreshPermissionStatus()
            if granted {
                start()
            } else {
                cameraUnavailableReason = "Activa el permiso de Cámara en Ajustes de iOS"
            }
            return granted
        }
        cameraUnavailableReason = "Activa el permiso de Cámara en Ajustes de iOS"
        return false
    }

    @discardableResult
    func requestPermissionOrOpenSettings() async -> Bool {
        refreshPermissionStatus()
        switch authorizationStatus {
        case .authorized:
            start()
            return hasFrontCamera
        case .notDetermined:
            return await requestPermissionAndStart()
        case .denied, .restricted:
            openSystemAppSettings()
            return false
        @unknown default:
            openSystemAppSettings()
            return false
        }
    }

    func start() {
        refreshPermissionStatus()
        guard authorizationStatus == .authorized else {
            syncLock.lock()
            _wantRunning = false
            syncLock.unlock()
            isRunning = false
            cameraUnavailableReason = "Permiso de cámara requerido"
            return
        }
        guard hasFrontCamera else {
            syncLock.lock()
            _wantRunning = false
            syncLock.unlock()
            isRunning = false
            cameraUnavailableReason = "Este equipo no dispone de cámara frontal física"
            return
        }
        cameraUnavailableReason = nil
        refreshInterfaceOrientation()

        syncLock.lock()
        _wantRunning = true
        _sessionGeneration &+= 1
        let targetGen = _sessionGeneration
        syncLock.unlock()
        isRunning = true

        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.syncLock.lock()
            let stillWanted = self._wantRunning && self._sessionGeneration == targetGen
            let alreadyConfigured = self._isConfigured
            self.syncLock.unlock()
            guard stillWanted else { return }

            if !alreadyConfigured {
                self.configureSession()
            }
            self.syncLock.lock()
            let okConfig = self._isConfigured
            let activeNow = self._wantRunning && self._sessionGeneration == targetGen
            self.syncLock.unlock()

            if okConfig && activeNow {
                if !self.session.isRunning {
                    self.session.startRunning()
                }
            } else {
                Task { @MainActor [weak self] in
                    guard let self, self.isCurrentGeneration(targetGen) else { return }
                    self.isRunning = false
                }
            }
        }
    }

    func stop() {
        syncLock.lock()
        _wantRunning = false
        _sessionGeneration &+= 1
        syncLock.unlock()
        isRunning = false
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.session.isRunning {
                self.session.stopRunning()
            }
        }
        resetGrabStateMachine(preserveSustainedFistGuard: false)
        handVisible = false
    }

    func resetGrabStateMachine(preserveSustainedFistGuard: Bool = true) {
        let next = stateMachine.reset(preserveSustainedFistGuard: preserveSustainedFistGuard)
        gestureState = next
    }

    func rearmIfStillCompleted(_ seqId: Int64) {
        if let next = stateMachine.rearmIfStillCompleted(grabSequenceId: seqId) {
            gestureState = next
        }
    }

    private nonisolated func isCurrentGeneration(_ gen: Int64) -> Bool {
        syncLock.lock()
        let valid = _wantRunning && _sessionGeneration == gen
        syncLock.unlock()
        return valid
    }

    // MARK: - Private Camera Setup

    private nonisolated func configureSession() {
        session.beginConfiguration()
        session.sessionPreset = .vga640x480

        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            session.commitConfiguration()
            syncLock.lock()
            _isConfigured = false
            _wantRunning = false
            syncLock.unlock()
            Task { @MainActor [weak self] in
                self?.isRunning = false
                self?.cameraUnavailableReason = "Cámara frontal no disponible"
            }
            return
        }
        session.addInput(input)

        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)
        ]
        output.setSampleBufferDelegate(self, queue: outputQueue)
        guard session.canAddOutput(output) else {
            session.commitConfiguration()
            syncLock.lock()
            _isConfigured = false
            _wantRunning = false
            syncLock.unlock()
            Task { @MainActor [weak self] in
                self?.isRunning = false
                self?.cameraUnavailableReason = "No se pudo iniciar la captura de video"
            }
            return
        }
        session.addOutput(output)
        syncLock.lock()
        let desiredOrientation = _videoOrientation
        videoOutput = output
        _isConfigured = true
        syncLock.unlock()

        if let conn = output.connection(with: .video), conn.isVideoOrientationSupported {
            conn.videoOrientation = desiredOrientation
            if conn.isVideoMirroringSupported {
                conn.isVideoMirrored = true
            }
        }

        session.commitConfiguration()
    }

    private nonisolated func processGeometry(
        isOpenPalm: Bool,
        isFist: Bool,
        isOkSign: Bool,
        nowMs: Int64,
        generation: Int64,
        strict: Bool,
        sensitivity: Int,
        allowOkHaptic: Bool
    ) -> GrabStateMachine.FrameDecision {
        let decision = stateMachine.onFrame(
            isOpenPalm: isOpenPalm,
            isFist: isFist,
            isOkSign: isOkSign,
            strictIntentMode: strict,
            sensitivity: sensitivity,
            nowMs: nowMs
        )
        Task { @MainActor [weak self] in
            guard let self, self.isCurrentGeneration(generation) else { return }
            self.gestureState = decision.state
            if let haptic = decision.haptic {
                switch haptic {
                case .handDetected: HapticEngine.shared.handDetected()
                case .grabSuccess: HapticEngine.shared.grabSuccess()
                case .teleportSuccess:
                    if allowOkHaptic {
                        HapticEngine.shared.teleportSuccess()
                    }
                }
            }
            if decision.grabTriggered {
                self.grabEvents.send(decision.grabSequenceId)
            }
        }
        return decision
    }

    private nonisolated static func uptimeMs() -> Int64 {
        Int64(ProcessInfo.processInfo.systemUptime * 1000.0)
    }

    nonisolated static func evaluateStrictIntent(
        wrist: CGPoint,
        middleMCP: CGPoint,
        palmScale: CGFloat,
        sensitivity: Int
    ) -> Bool {
        let minScale: CGFloat = switch sensitivity {
        case 0: 0.06
        case 2: 0.095
        default: 0.075
        }
        guard palmScale >= minScale && palmScale <= 0.78 else { return false }
        let cx = (wrist.x + middleMCP.x) * 0.5
        let cy = (wrist.y + middleMCP.y) * 0.5
        let centeredX = cx >= 0.12 && cx <= 0.88
        let centeredY = cy >= 0.08 && cy <= 0.94
        return centeredX && centeredY
    }

    private nonisolated static func analyzeObservation(
        _ obs: VNHumanHandPoseObservation,
        strictIntent: Bool,
        sensitivity: Int
    ) -> (openPalm: Bool, fist: Bool, okSign: Bool)? {
        guard let pts = try? obs.recognizedPoints(.all) else { return nil }
        func p(_ name: VNHumanHandPoseObservation.JointName) -> CGPoint? {
            guard let pt = pts[name], pt.confidence >= 0.30 else { return nil }
            return pt.location
        }
        guard let wrist = p(.wrist),
              let indexMCP = p(.indexMCP), let indexPIP = p(.indexPIP), let indexTip = p(.indexTip),
              let middleMCP = p(.middleMCP), let middlePIP = p(.middlePIP), let middleTip = p(.middleTip),
              let ringMCP = p(.ringMCP), let ringPIP = p(.ringPIP), let ringTip = p(.ringTip),
              let littleMCP = p(.littleMCP), let littlePIP = p(.littlePIP), let littleTip = p(.littleTip) else {
            return nil
        }

        func dist(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
            hypot(a.x - b.x, a.y - b.y)
        }

        let palmScale = max(dist(wrist, middleMCP), 0.01)
        if strictIntent {
            guard evaluateStrictIntent(wrist: wrist, middleMCP: middleMCP, palmScale: palmScale, sensitivity: sensitivity) else {
                return (false, false, false)
            }
        } else {
            guard palmScale >= 0.055 && palmScale <= 0.78 else { return nil }
        }

        func isCurled(mcp: CGPoint, pip: CGPoint, tip: CGPoint) -> Bool {
            let tipToWrist = dist(tip, wrist)
            let pipToWrist = dist(pip, wrist)
            let tipToMcp = dist(tip, mcp)
            let mcpToPip = dist(mcp, pip)
            return (tipToWrist < pipToWrist * 1.08) ||
                (tipToMcp < mcpToPip * 1.25) ||
                (tipToWrist < palmScale * 1.15)
        }

        let indexCurled = isCurled(mcp: indexMCP, pip: indexPIP, tip: indexTip)
        let middleCurled = isCurled(mcp: middleMCP, pip: middlePIP, tip: middleTip)
        let ringCurled = isCurled(mcp: ringMCP, pip: ringPIP, tip: ringTip)
        let littleCurled = isCurled(mcp: littleMCP, pip: littlePIP, tip: littleTip)
        let curledCount = [indexCurled, middleCurled, ringCurled, littleCurled].filter { $0 }.count

        let isFist = curledCount >= 3
        let uprightPalm = !strictIntent || (middleMCP.y > wrist.y - palmScale * 0.15)
        let isOpenPalm = uprightPalm && (
            (curledCount <= 1 &&
                dist(indexTip, wrist) > palmScale * 1.15 &&
                dist(middleTip, wrist) > palmScale * 1.18) || (curledCount == 0)
        )

        var isOkSign = false
        if let thumbTip = p(.thumbTip) {
            let pinching = dist(thumbTip, indexTip) < palmScale * 0.40
            let middleExt = !middleCurled && dist(middleTip, wrist) > palmScale * 1.15
            let ringExt = !ringCurled && dist(ringTip, wrist) > palmScale * 1.10
            let littleExt = !littleCurled && dist(littleTip, wrist) > palmScale * 1.05
            let otherExt = [middleExt, ringExt, littleExt].filter { $0 }.count
            let middleHigher = dist(middleTip, wrist) > dist(indexTip, wrist) * 1.05
            isOkSign = pinching && otherExt >= 2 && middleHigher && !isFist
        }

        return (isOpenPalm, isFist, isOkSign)
    }
}

extension CameraHandDetector: AVCaptureVideoDataOutputSampleBufferDelegate {
    nonisolated func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        syncLock.lock()
        if _isProcessingFrame || !_wantRunning {
            syncLock.unlock()
            return
        }
        _isProcessingFrame = true
        let generation = _sessionGeneration
        let strict = _strictModeStorage
        let sensitivity = _sensitivityStorage
        let allowOkHaptic = _allowOkHaptic
        syncLock.unlock()

        defer {
            syncLock.lock()
            _isProcessingFrame = false
            syncLock.unlock()
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
        do {
            try handler.perform([handPoseRequest])
            guard isCurrentGeneration(generation) else { return }
            let obs = handPoseRequest.results?.first
            if let obs, let result = Self.analyzeObservation(obs, strictIntent: strict, sensitivity: sensitivity) {
                Task { @MainActor [weak self] in
                    guard let self, self.isCurrentGeneration(generation) else { return }
                    self.handVisible = true
                }
                _ = processGeometry(
                    isOpenPalm: result.openPalm,
                    isFist: result.fist,
                    isOkSign: result.okSign,
                    nowMs: Self.uptimeMs(),
                    generation: generation,
                    strict: strict,
                    sensitivity: sensitivity,
                    allowOkHaptic: allowOkHaptic
                )
            } else {
                let lostState = stateMachine.onTrackingLost(
                    strictIntentMode: strict,
                    nowMs: Self.uptimeMs()
                )
                Task { @MainActor [weak self] in
                    guard let self, self.isCurrentGeneration(generation) else { return }
                    self.handVisible = false
                    self.gestureState = lostState
                }
            }
        } catch {
            // Skip malformed frame silently
        }
    }
}
