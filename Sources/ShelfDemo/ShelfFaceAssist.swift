import AppKit
import SwiftUI
import AVFoundation
import Vision
import CoreImage
import LocalAuthentication
import Security
import QuartzCore

// Experimental, app-local image similarity. Never a substitute for device-owner authentication.
private struct ShelfFaceProfile: Codable, Sendable {
    let date: Date
    let prints: [Data]
    var multiAngle: Bool? = nil
}
private enum ShelfFaceVault {
    private static var key: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.boski.dropshelf.face-profile.v1", kSecAttrAccount as String: "local-profile", kSecAttrSynchronizable as String: false]
    }
    static func load() throws -> ShelfFaceProfile? {
        var query = key; query[kSecReturnData as String] = true; query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        guard data.count <= 2_000_000 else { throw NSError(domain: "DropShelf.FaceProfile", code: 2) }
        let profile = try PropertyListDecoder().decode(ShelfFaceProfile.self, from: data)
        guard profile.prints.count == 8 else { throw NSError(domain: "DropShelf.FaceProfile", code: 3) }
        return profile
    }
    static func save(_ profile: ShelfFaceProfile) throws {
        let data = try PropertyListEncoder().encode(profile)
        var status = SecItemUpdate(key as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound { var item = key; item[kSecValueData as String] = data; status = SecItemAdd(item as CFDictionary, nil) }
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }
    static func delete() throws {
        let status = SecItemDelete(key as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }
}

@MainActor final class ShelfFaceAssist: ObservableObject {
    static let shared = ShelfFaceAssist()
    enum Phase: Equatable { case idle, intro, loadingProfile, authenticating, scanning, success, failure }
    @Published private(set) var busy = false
    @Published private(set) var status = "Ready"
    @Published private(set) var phase = Phase.idle
    @Published private(set) var previewSession: AVCaptureSession?
    @Published private(set) var multiAngleProfile = false
    @Published private(set) var cameraCheckRequested = false
    @Published private(set) var progress = 0.0
    @Published private(set) var configuredDate: Date?
    @Published private(set) var profileStatus = "Check profile"
    @Published private(set) var presenting = false
    @Published private(set) var usesIsland = false
    private var worker: ShelfFaceWorker?
    private var context: LAContext?
    private var attempt: UUID?
    private var completion: ((Bool) -> Void)?
    private var introAction: (() -> Void)?
    private var cancelled = false
    private var presentationID = UUID()
    private var observers: [NSObjectProtocol] = []
    // Profile data is cached only in memory and never substitutes for system authentication.
    private var cachedProfile: ShelfFaceProfile?
    private var profileLoadedAt: Date?
    private let profileDateKey = "shelf.faceID.profileDate"
    private let profileAngleKey = "shelf.faceID.profileMultiAngle"
    var hasProfileHint: Bool { configuredDate != nil || UserDefaults.standard.bool(forKey: "shelf.faceID.enabled") }
    private func rememberProfile(_ profile: ShelfFaceProfile) {
        cachedProfile = profile; let loaded = Date(); profileLoadedAt = loaded
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            if self?.profileLoadedAt == loaded { self?.clearCachedProfile() }
        }
        UserDefaults.standard.set(profile.date, forKey: profileDateKey)
        UserDefaults.standard.set(profile.multiAngle == true, forKey: profileAngleKey)
        refreshProfile()
    }
    private func clearCachedProfile() { cachedProfile = nil; profileLoadedAt = nil }
    private func loadProfile(_ id: UUID, next: @escaping (ShelfFaceProfile) -> Void) {
        if let profile = cachedProfile, let loaded = profileLoadedAt, Date().timeIntervalSince(loaded) < 60 { next(profile); return }
        phase = .loadingProfile; status = "Access your local face profile if macOS asks…"; updateIsland()
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try ShelfFaceVault.load() }
            Task { @MainActor in
                guard self.attempt == id, !self.cancelled else { return }
                switch result {
                case .success(let profile):
                    guard let profile else { self.finish(id, false, "No local face profile. Set up Face ID first."); return }
                    self.rememberProfile(profile); next(profile)
                case .failure: self.finish(id, false, "Face profile unavailable or access denied. No verification performed.")
                }
            }
        }
    }
    private init() {
        for name in [NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.willSleepNotification] {
            observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in Task { @MainActor in self?.suspendForSessionChange() } })
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in Task { @MainActor in
                guard let self, !self.busy else { return }; self.refreshProfile()
            } })
        }
    }
    private func suspendForSessionChange() {
        clearCachedProfile(); presenting = false; cancel(); updateIsland()
    }
    func refreshProfile() {
        // Settings appearance and wake events must never read secret data or prompt for a password.
        // Metadata is for display only; explicit testing always loads the actual Keychain profile.
        let defaults = UserDefaults.standard
        configuredDate = defaults.object(forKey: profileDateKey) as? Date
        multiAngleProfile = defaults.bool(forKey: profileAngleKey)
        profileStatus = configuredDate != nil ? (multiAngleProfile ? "Configured" : "Reconfigure recommended") : (hasProfileHint ? "Existing profile · check access" : "Not configured")
    }
    private func begin(_ callback: ((Bool) -> Void)? = nil) -> UUID? {
        guard !busy else { callback?(false); return nil }
        if #available(macOS 15.0, *), ShelfScreenRecorder.existing?.cameraVerificationConflict == true { status = "Finish Capture Studio first."; callback?(false); return nil }
        guard KeyboardCleaningController.shared.remaining == 0 else { status = "Finish keyboard cleaning first."; callback?(false); return nil }
        let id = UUID(); presentationID = id; attempt = id; completion = callback; cancelled = false; cameraCheckRequested = false; busy = true; progress = 0; previewSession = nil; presenting = true
        usesIsland = NotchIsland.shared.enabled
        return id
    }
    private func updateIsland() { if usesIsland { NotchIsland.shared.refreshFacePresentation() } }
    private func finish(_ id: UUID, _ ok: Bool, _ message: String) {
        guard attempt == id else { return }
        attempt = nil; worker = nil; context = nil; introAction = nil; previewSession = nil; busy = false
        phase = ok ? .success : .failure; status = message; progress = ok ? 1 : 0
        let callback = completion; completion = nil
        updateIsland(); callback?(ok)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if self.presentationID == id, self.attempt == nil, !self.busy { self.dismiss() }
        }
    }
    func dismiss() { guard !busy else { cancel(); return }; presenting = false; phase = .idle; updateIsland(); usesIsland = false }
    func cancel() {
        guard let id = attempt else { dismiss(); return }
        cancelled = true; introAction = nil; context?.invalidate()
        if let worker { status = "Stopping camera…"; worker.cancel() }
        else { finish(id, false, "Cancelled.") }
    }
    func continueSetup() { let action = introAction; introAction = nil; action?() }
    private func nativeAuth(_ id: UUID, reason: String, next: @escaping () -> Void) {
        guard attempt == id, !cancelled else { return }
        phase = .authenticating; status = "Confirm with macOS authentication…"; updateIsland()
        let ctx = LAContext(); context = ctx
        var error: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else { finish(id, false, error?.localizedDescription ?? "Authentication unavailable."); return }
        ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, _ in
            Task { @MainActor in
                guard self.attempt == id, !self.cancelled else { return }
                self.context = nil
                if success { next() } else { self.finish(id, false, "Authentication cancelled or denied.") }
            }
        }
    }
    func enroll() {
        guard #available(macOS 14.0, *) else { status = "Camera profiles require macOS 14 or later."; return }
        guard let id = begin() else { return }
        cameraCheckRequested = true; phase = .intro; status = "Follow the camera prompts: center, both sides, then center again. Only derived image features are saved locally."
        introAction = { [weak self] in
            guard let self else { return }
            self.nativeAuth(id, reason: "Set up DropShelf Face ID") {
                self.scan(id, mode: .enroll) { result in
                    guard case let .success(prints) = result else { self.finish(id, false, "Setup stopped: " + self.status); return }
                    do { let profile = ShelfFaceProfile(date: Date(), prints: prints, multiAngle: true); try ShelfFaceVault.save(profile); UserDefaults.standard.set(true, forKey: "shelf.faceID.enabled"); self.rememberProfile(profile); self.finish(id, true, "Multi-angle profile saved. Face ID is ready for DropShelf.") }
                    catch { self.finish(id, false, "Could not save the profile in Keychain.") }
                }
            }
        }; updateIsland()
    }
    func removeProfile() {
        guard let id = begin() else { return }
        nativeAuth(id, reason: "Delete your DropShelf face profile") {
            do { try ShelfFaceVault.delete(); UserDefaults.standard.set(false, forKey: "shelf.faceID.enabled"); UserDefaults.standard.removeObject(forKey: self.profileDateKey); UserDefaults.standard.removeObject(forKey: self.profileAngleKey); self.clearCachedProfile(); self.refreshProfile(); self.finish(id, true, "Face profile deleted.") }
            catch { self.finish(id, false, "Could not delete the Keychain profile.") }
        }
    }
    func authorize(reason: String, camera: Bool, completion: @escaping (Bool) -> Void) {
        guard let id = begin(completion) else { return }
        cameraCheckRequested = camera
        let authenticate = { self.nativeAuth(id, reason: reason) { self.finish(id, true, camera ? "Camera similarity check and system authentication passed." : "System authentication only. No face check performed.") } }
        guard camera else { authenticate(); return }
        guard usesIsland else { finish(id, false, "Enable Dynamic Island to use the camera scan, or choose system authentication only."); return }
        guard #available(macOS 14.0, *) else { finish(id, false, "Camera profiles require macOS 14 or later."); return }
        loadProfile(id) { profile in
            guard profile.multiAngle == true else { self.finish(id, false, "Reconfigure Face ID to create a multi-angle profile first."); return }
            self.scan(id, mode: .verify(profile.prints)) { result in
                if case .success = result { authenticate() }
                else { self.finish(id, false, "Camera similarity check did not pass. No action authorized.") }
            }
        }
    }
    // Diagnostic only: no protected action, no authorization callback, no LA success claim.
    func testFaceScan() {
        guard #available(macOS 14.0, *), let id = begin() else { return }
        cameraCheckRequested = true
        guard usesIsland else { finish(id, false, "Enable Dynamic Island to test the face scan."); return }
        loadProfile(id) { profile in
            guard profile.multiAngle == true else { self.finish(id, false, "Reconfigure Face ID before testing."); return }
            self.scan(id, mode: .verify(profile.prints)) { result in
                if case .success = result { self.finish(id, true, "Camera similarity test passed. No system authentication or unlock performed.") }
                else { self.finish(id, false, "Camera similarity test did not pass.") }
            }
        }
    }
    @available(macOS 14.0, *) private func scan(_ id: UUID, mode: ShelfFaceWorker.Mode, next: @escaping (Result<[Data], Error>) -> Void) {
        phase = .scanning; status = "Allow camera access…"; updateIsland()
        Task { @MainActor in
            let granted: Bool
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized: granted = true
            case .notDetermined: granted = await AVCaptureDevice.requestAccess(for: .video)
            default: granted = false
            }
            guard self.attempt == id, !self.cancelled else { return }
            guard granted else { self.finish(id, false, "Camera access denied. Open System Settings → Privacy & Security → Camera."); return }
            self.status = "Center your face in the circle."
            let worker = ShelfFaceWorker(mode: mode, ready: { session in
                Task { @MainActor in guard self.attempt == id, !self.cancelled else { return }; self.previewSession = session }
            }, frame: { fraction, instruction in
                Task { @MainActor in guard self.attempt == id, !self.cancelled else { return }; self.progress = fraction; self.status = instruction }
            }, done: { result in
                Task { @MainActor in
                    guard self.attempt == id else { return }; self.worker = nil; self.previewSession = nil
                    if self.cancelled { self.finish(id, false, "Cancelled.") } else { next(result) }
                }
            })
            self.worker = worker; worker.start()
        }
    }
}

private final class ShelfFaceWorker: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    enum Mode { case enroll, verify([Data]) }
    private let mode: Mode
    private let ready: (AVCaptureSession) -> Void
    private let frame: (Double, String) -> Void
    private var done: ((Result<[Data], Error>) -> Void)?
    private let queue = DispatchQueue(label: "DropShelf.faceProfile")
    private let session = AVCaptureSession()
    private let ci = CIContext()
    private var lastFrame = Date.distantPast
    private var samples: [Data] = []
    private var poses = IslandFacePoseSequence()
    private var hits = 0
    private var references: [VNFeaturePrintObservation] = []
    private let failed = NSError(domain: "DropShelf.FaceProfile", code: 1)
    init(mode: Mode, ready: @escaping (AVCaptureSession) -> Void, frame: @escaping (Double, String) -> Void, done: @escaping (Result<[Data], Error>) -> Void) { self.mode = mode; self.ready = ready; self.frame = frame; self.done = done; super.init() }
    func start() {
        queue.async { [self] in
            if case let .verify(data) = mode {
                references = data.compactMap { try? NSKeyedUnarchiver.unarchivedObject(ofClass: VNFeaturePrintObservation.self, from: $0) }
                guard !references.isEmpty else { finish(.failure(failed)); return }
            }
            guard let camera = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: camera) else { finish(.failure(failed)); return }
            let output = AVCaptureVideoDataOutput(); output.alwaysDiscardsLateVideoFrames = true
            session.beginConfiguration(); if session.canSetSessionPreset(.medium) { session.sessionPreset = .medium }
            guard session.canAddInput(input), session.canAddOutput(output) else { session.commitConfiguration(); finish(.failure(failed)); return }
            session.addInput(input); session.addOutput(output); output.setSampleBufferDelegate(self, queue: queue); session.commitConfiguration(); session.startRunning()
            guard session.isRunning else { finish(.failure(failed)); return }
            ready(session)
            let timeout: Double
            switch mode { case .enroll: timeout = 90; case .verify: timeout = 20 }
            queue.asyncAfter(deadline: .now() + timeout) { [weak self] in guard let self else { return }; self.finish(.failure(self.failed)) }
        }
    }
    func cancel() { queue.async { [self] in finish(.failure(failed)) } }
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard done != nil, Date().timeIntervalSince(lastFrame) >= 0.25, let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }; lastFrame = Date()
        let image = CIImage(cvPixelBuffer: buffer)
        let detect = VNDetectFaceLandmarksRequest()
        do {
            try VNImageRequestHandler(cvPixelBuffer: buffer, options: [:]).perform([detect]); let faces = detect.results ?? []
            let fraction = { () -> Double in
                if case .enroll = self.mode { return self.poses.progress }; return Double(self.hits)/3
            }
            guard !faces.isEmpty else { hits = 0; frame(fraction(), "No face detected. Look toward the camera in even light."); return }
            guard faces.count == 1, let face = faces.first else { hits = 0; frame(fraction(), "Only one face should be visible."); return }
            guard face.boundingBox.width >= 0.10, face.boundingBox.height >= 0.16 else { hits = 0; frame(fraction(), "Move a little closer to the camera."); return }
            guard abs(face.boundingBox.midX - 0.5) < 0.30, abs(face.boundingBox.midY - 0.5) < 0.32 else { hits = 0; frame(fraction(), "Move your face toward the center of the circle."); return }
            var nextPose = poses
            if case .enroll = mode {
                func meanX(_ region: VNFaceLandmarkRegion2D?) -> Double? {
                    guard let points = region?.normalizedPoints, !points.isEmpty else { return nil }
                    return points.reduce(0.0) { $0 + Double($1.x) } / Double(points.count)
                }
                var yaw = face.yaw?.doubleValue
                if yaw == nil, let landmarks = face.landmarks, let left = meanX(landmarks.leftEye), let right = meanX(landmarks.rightEye), let nose = meanX(landmarks.nose) {
                    yaw = IslandFacePoseSequence.landmarkYaw(leftEye: left, rightEye: right, nose: nose)
                }
                guard let yaw else { frame(poses.progress, "Face detected. Keep both eyes visible and improve lighting."); return }
                guard nextPose.accept(yaw: yaw, pitch: face.pitch?.doubleValue) else {
                    frame(poses.progress, poses.instruction + " (Face detected)"); return
                }
            }
            let box = face.boundingBox, extent = image.extent
            let crop = CGRect(x: extent.minX + box.minX*extent.width, y: extent.minY + box.minY*extent.height, width: box.width*extent.width, height: box.height*extent.height).integral.intersection(extent)
            guard let cropped = ci.createCGImage(image, from: crop) else { frame(fraction(), "Could not sample the face. Recenter and hold still."); return }
            let request = VNGenerateImageFeaturePrintRequest(); request.revision = 2
            try VNImageRequestHandler(cgImage: cropped, options: [:]).perform([request])
            guard let print = request.results?.first as? VNFeaturePrintObservation else { frame(fraction(), "Face sample unavailable. Hold still in good lighting."); return }
            switch mode {
            case .enroll:
                samples.append(try NSKeyedArchiver.archivedData(withRootObject: print, requiringSecureCoding: true)); poses = nextPose; frame(poses.progress, poses.instruction)
                if samples.count >= 8 { finish(.success(samples)) }
            case .verify:
                // Image-similarity heuristic, not a validated biometric/liveness threshold.
                let similar = references.contains { reference in var distance: Float = .infinity; do { try print.computeDistance(&distance, to: reference); return distance.isFinite && distance <= 0.45 } catch { return false } }
                hits = similar ? hits + 1 : 0; frame(Double(hits)/3, similar ? "Hold still for the camera check." : "Center your face; try even lighting.")
                if hits >= 3 { finish(.success([])) }
            }
        } catch { finish(.failure(error)) }
    }
    private func finish(_ result: Result<[Data], Error>) {
        guard let callback = done else { return }; done = nil
        queue.async { [self] in
            for output in session.outputs { (output as? AVCaptureVideoDataOutput)?.setSampleBufferDelegate(nil, queue: nil) }
            if session.isRunning { session.stopRunning() }; samples.removeAll(); references.removeAll(); callback(result)
        }
    }
}

@MainActor private final class ShelfFacePreviewNSView: NSView {
    private let video = AVCaptureVideoPreviewLayer()
    override init(frame frameRect: NSRect) { super.init(frame: frameRect); wantsLayer = true; video.videoGravity = .resizeAspectFill; layer?.addSublayer(video) }
    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }
    override func layout() { super.layout(); CATransaction.begin(); CATransaction.setDisableActions(true); video.frame = bounds; CATransaction.commit() }
    func attach(_ session: AVCaptureSession?) { if video.session !== session { video.session = session } }
}
@MainActor private struct ShelfFaceLivePreview: NSViewRepresentable {
    let session: AVCaptureSession
    func makeNSView(context: Context) -> ShelfFacePreviewNSView { let view = ShelfFacePreviewNSView(frame: .zero); view.attach(session); return view }
    func updateNSView(_ view: ShelfFacePreviewNSView, context: Context) { view.attach(session) }
    static func dismantleNSView(_ view: ShelfFacePreviewNSView, coordinator: ()) { view.attach(nil) }
}
@MainActor struct ShelfFaceIDContent: View {
    @ObservedObject var service: ShelfFaceAssist
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        VStack(spacing: 9) {
            if service.phase == .scanning {
                ZStack {
                    Circle().fill(Color.white.opacity(0.07)).frame(width: 128, height: 128)
                    if let session = service.previewSession { ShelfFaceLivePreview(session: session).frame(width: 128, height: 128).clipShape(Circle()).scaleEffect(x: -1, y: 1) }
                    else { Image(systemName: "camera").font(.largeTitle).foregroundStyle(.secondary) }
                    ForEach(0..<36, id: \.self) { i in Capsule().fill(Double(i)/36 < service.progress ? Color.green : Color.gray.opacity(0.45)).frame(width: 3, height: 9).offset(y: -78).rotationEffect(.degrees(Double(i)*10)) }
                }.frame(width: 170, height: 170).animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: service.progress)
                Text("Face scan · \(Int(service.progress*100))%").font(.caption.monospacedDigit())
            } else {
                Image(systemName: service.phase == .success ? "checkmark.circle.fill" : service.phase == .failure ? "xmark.circle" : "faceid")
                    .font(.system(size: 36)).foregroundStyle(service.phase == .failure ? Color.red : Color.green)
                Text(service.phase == .intro ? "Set Up Face ID" : service.phase == .success ? (service.cameraCheckRequested ? "Face ID" : "System authentication") : service.phase == .failure ? "Verification stopped" : service.phase == .loadingProfile ? "Access face profile" : "Verify with macOS").font(.headline)
            }
            Text(service.status).font(.caption).foregroundStyle(.white.opacity(0.78)).multilineTextAlignment(.center).lineLimit(3)
            HStack {
                Button(service.busy ? "Exit" : "Done") { service.dismiss() }.buttonStyle(ShelfGlassButton())
                if service.phase == .intro { Button("Continue") { service.continueSetup() }.buttonStyle(ShelfGlassButton(prominent: true)) }
            }
        }.frame(maxWidth: .infinity).foregroundStyle(.white).padding(6)
    }
}

@MainActor struct ShelfFaceAssistSettings: View {
    @ObservedObject private var service = ShelfFaceAssist.shared
    @AppStorage("shelf.faceID.enabled") private var camera = false
    @AppStorage("shelf.faceID.compactResult") private var compact = false
    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Toggle("Use Face ID", isOn: $camera).disabled(service.busy || (!camera && !service.hasProfileHint))
            Text("Experimental local face comparison. Camera testing does not authorize actions or unlock your Mac. System authentication is separate. Image exports are independent.").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack {
                VStack(alignment: .leading, spacing: 3) { Text("Face ID \(service.profileStatus)"); if let date = service.configuredDate { Text("Configured: \(date.formatted(date: .abbreviated, time: .shortened)) · Keychain").font(.caption).foregroundStyle(.secondary) } }
                Spacer()
                if !service.hasProfileHint { Button("Add Face") { service.enroll() }.disabled(service.busy) }
                else { Menu("Configured") { Button("Reconfigure Face ID") { service.enroll() }; Button("Delete Face ID", role: .destructive) { service.removeProfile() } }.fixedSize().disabled(service.busy) }
            }
            if service.configuredDate != nil && !service.multiAngleProfile { Text("Reconfigure your previous profile to capture multiple angles before testing.").font(.caption).foregroundStyle(.secondary) }
            if !service.hasProfileHint { Button("Check existing face profile…") { service.testFaceScan() }.disabled(service.busy) }
            Button("Test system authentication only…") { service.authorize(reason: "Test macOS authentication", camera: false) { _ in } }.disabled(service.busy)
            Divider()
            Text("Face ID appearance").fontWeight(.semibold)
            HStack(spacing: 8) {
                faceStyle("Expanded", selected: !compact, mini: false) { compact = false }
                faceStyle("Compact result", selected: compact, mini: true) { compact = true }
            }
            HStack { Text(service.status).font(.caption).fixedSize(horizontal: false, vertical: true); Spacer(); Button("Test Face ID…") { service.testFaceScan() }.disabled(service.busy || !camera) }
            if AVCaptureDevice.authorizationStatus(for: .video) == .denied { Button("Open Camera Settings") { if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") { NSWorkspace.shared.open(url) } } }
            if service.presenting && !service.usesIsland { ShelfFaceIDContent(service: service).padding(8).background(Color.black, in: RoundedRectangle(cornerRadius: 18)) }
        }.onAppear { service.refreshProfile() }
    }
    private func faceStyle(_ title: String, selected: Bool, mini: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                HStack { if mini { Image(systemName: "lock.fill").foregroundStyle(.white); Spacer() }; Image(systemName: "faceid").font(.system(size: mini ? 18 : 32)).foregroundStyle(.green) }.padding(10).frame(width: mini ? 110 : 62, height: 56).background(.black, in: RoundedRectangle(cornerRadius: mini ? 25 : 15))
                Text(title).font(.caption)
            }.frame(maxWidth: .infinity).padding(8).background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10)).overlay { RoundedRectangle(cornerRadius: 10).stroke(selected ? Color.accentColor : Color.secondary.opacity(0.25), lineWidth: selected ? 2 : 1) }
        }.buttonStyle(.plain)
    }
}
