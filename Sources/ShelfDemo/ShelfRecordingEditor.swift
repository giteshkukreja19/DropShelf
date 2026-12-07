import AppKit
import SwiftUI
@preconcurrency import AVFoundation
import CoreMedia
import AudioToolbox

@available(macOS 15, *)
enum ShelfRecordingEditor {
    static func error(_ message: String) -> NSError { NSError(domain: "DropShelf.RecordingEdit", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    struct Part: Sendable { let url: URL; let start: Double; let duration: Double }
    struct Plan: Sendable { let duration: Double; let parts: [Part]; var kept: Double { parts.reduce(0) { $0 + $1.duration } } }
    static func fullParts(_ urls: [URL]) async throws -> [Part] {
        var result: [Part] = []
        for url in urls { let d = try await AVURLAsset(url: url).load(.duration).seconds; guard d.isFinite, d > 0 else { throw error("A recording segment is empty.") }; result.append(Part(url: url, start: 0, duration: d)) }
        return result
    }
    // Scan all audio tracks. A window is considered silent only if none of the
    // tracks exceed the RMS threshold. Keep short padding around speech.
    static func analyze(_ url: URL, threshold: Double, minimum: Double, allowEmpty: Bool = false) async throws -> Plan {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0, duration <= 12*3600 else { throw error("Recording duration is unsupported.") }
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else { throw error("This recording has no audio track.") }
        let step = 0.05, count = Int(ceil(duration/step)); var active = [Bool](repeating: false, count: count)
        guard threshold.isFinite,minimum.isFinite,minimum>0 else{throw error("Invalid silence settings.")}
        for track in tracks {
            try Task.checkCancellation()
            var envelope=ShelfSilenceAnalysis(duration:duration,step:step)
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false])
            guard reader.canAdd(output) else { throw error("Cannot decode recording audio.") }; reader.add(output)
            guard reader.startReading() else { throw reader.error ?? error("Cannot read audio.") }
            defer { if reader.status == .reading { reader.cancelReading() } }
            while let buffer = output.copyNextSampleBuffer() {
                try Task.checkCancellation()
                guard let data = CMSampleBufferGetDataBuffer(buffer), let format = CMSampleBufferGetFormatDescription(buffer), let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee, asbd.mSampleRate > 0 else { throw error("Unsupported audio format.") }
                let len = CMBlockBufferGetDataLength(data), channels = Int(asbd.mChannelsPerFrame)
                guard len > 0, len % 4 == 0, channels > 0 else { continue }
                var samples = [Float](repeating: 0, count: len/4)
                let status = samples.withUnsafeMutableBytes { ptr in CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: len, destination: ptr.baseAddress!) }
                guard status == noErr else { throw error("Cannot read audio samples.") }
                let start = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
                guard start.isFinite else { throw error("Invalid audio timing.") }
                envelope.ingest(samples,channels:channels,sampleRate:asbd.mSampleRate,start:start)
            }
            guard reader.status == .completed else { throw reader.error ?? error("Audio scan did not finish.") }
            let audible=envelope.activity(threshold:threshold)
            for i in active.indices where audible[i] {active[i]=true}
        }
        let kept=ShelfSilenceAnalysis.speechRanges(active:active,step:step,duration:duration,minimum:minimum)
        let parts=kept.map{Part(url:url,start:$0.start,duration:$0.end-$0.start)}
        guard allowEmpty || !parts.isEmpty else { throw error("The whole recording is silent at this threshold. Lower sensitivity or keep the original.") }
        return Plan(duration: duration, parts: parts)
    }
    // Preview and export share exactly the same non-destructive timeline.
    static func composition(_ parts: [Part], muteAudio: Bool = false) async throws -> AVMutableComposition {
        guard !parts.isEmpty else { throw error("Nothing to export.") }
        let composition = AVMutableComposition(); var cursor = CMTime.zero
        // Reuse the asset for cuts of the same recording.
        var cachedURL: URL?; var cachedAsset: AVURLAsset?
        var videoTracks: [AVMutableCompositionTrack] = [], audioTracks: [AVMutableCompositionTrack] = []
        for part in parts {
            try Task.checkCancellation()
            let asset: AVURLAsset
            if cachedURL == part.url, let cachedAsset { asset = cachedAsset }
            else { asset = AVURLAsset(url: part.url); cachedURL = part.url; cachedAsset = asset }
            let duration = try await asset.load(.duration).seconds
            guard ShelfCorePolicy.validRange(start: part.start, end: part.start + part.duration, duration: duration) else { throw error("An invalid video segment was selected.") }
            let range = CMTimeRange(start: CMTime(seconds: part.start, preferredTimescale: 60000), duration: CMTime(seconds: part.duration, preferredTimescale: 60000))
            let sourceVideos = try await asset.loadTracks(withMediaType: .video), sourceAudio = try await asset.loadTracks(withMediaType: .audio)
            guard !sourceVideos.isEmpty else { throw error("Missing video track.") }
            for (index, track) in sourceVideos.enumerated() {
                if index == videoTracks.count { guard let target = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw error("Cannot create video track.") }; target.preferredTransform = try await track.load(.preferredTransform); videoTracks.append(target) }
                let available = CMTimeRangeGetIntersection(range, otherRange: try await track.load(.timeRange))
                if available.duration.seconds > 0 {
                    let target=videoTracks[index], at=cursor+(available.start-range.start)
                    let end=target.timeRange.end
                    if end < at {target.insertEmptyTimeRange(CMTimeRange(start:end,end:at))}
                    try target.insertTimeRange(available, of:track, at:at)
                }
            }
            for (index, track) in sourceAudio.enumerated() where !muteAudio {
                if index == audioTracks.count { guard let target = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw error("Cannot create audio track.") }; audioTracks.append(target) }
                let available = CMTimeRangeGetIntersection(range, otherRange: try await track.load(.timeRange))
                if available.duration.seconds > 0 {
                    let target=audioTracks[index], at=cursor+(available.start-range.start)
                    let end=target.timeRange.end
                    if end < at {target.insertEmptyTimeRange(CMTimeRange(start:end,end:at))}
                    try target.insertTimeRange(available, of:track, at:at)
                }
            }
            cursor = cursor + range.duration
            for target in videoTracks + audioTracks {
                let end=target.timeRange.end
                if end < cursor {target.insertEmptyTimeRange(CMTimeRange(start:end,end:cursor))}
            }
        }
        guard composition.duration.seconds > 0 else { throw error("The edited timeline is empty.") }
        return composition
    }
    /// Passthrough cuts are allowed only at verified video sync samples. The
    /// alternative is frame-accurate re-encoding, never silent keyframe snapping.
    private static func requireKeyframeCuts(_ parts:[Part]) async throws {
        let byURL=Dictionary(grouping:parts,by: \.url)
        for (url,clips) in byURL {
            try Task.checkCancellation()
            let asset=AVURLAsset(url:url)
            let videos=try await asset.loadTracks(withMediaType:.video)
            guard videos.count==1,let track=videos.first else{throw error("Lossless export requires one video track. Choose High quality for this file.")}
            let span=try await track.load(.timeRange)
            let length=try await asset.load(.duration).seconds
            guard let endTick=ShelfRippleTimeline.ticks(length) else{throw error("Invalid source duration.")}
            var required=Set<Int64>()
            for clip in clips {
                guard let a=ShelfRippleTimeline.ticks(clip.start),let b=ShelfRippleTimeline.ticks(clip.start+clip.duration) else{throw error("Invalid lossless cut.")}
                required.insert(a);if abs(b-endTick)>1 {required.insert(b)}
            }
            // No frame decoding: read compressed video samples and inspect sync flags.
            let reader=try AVAssetReader(asset:asset)
            let output=AVAssetReaderTrackOutput(track:track,outputSettings:nil)
            output.alwaysCopiesSampleData=false
            guard reader.canAdd(output) else{throw error("Cannot inspect video keyframes.")}
            reader.add(output)
            guard reader.startReading() else{throw reader.error ?? error("Cannot inspect video keyframes.")}
            defer{if reader.status == .reading {reader.cancelReading()}}
            while let sample=output.copyNextSampleBuffer() {
                try Task.checkCancellation()
                var notSync=false
                if let raw=CMSampleBufferGetSampleAttachmentsArray(sample,createIfNecessary:false) {
                    guard let attachments=raw as? [NSDictionary],let entry=attachments.first else{throw error("Cannot verify sample sync flags.")}
                    notSync=(entry[kCMSampleAttachmentKey_NotSync as String] as? NSNumber)?.boolValue ?? false
                }
                if !notSync,let t=ShelfRippleTimeline.ticks(CMSampleBufferGetPresentationTimeStamp(sample).seconds) {
                    for delta in -1...1 {required.remove(t+Int64(delta))}
                    if required.isEmpty {break}
                }
            }
            // A leading media gap is not a valid keyframe-aligned cut either.
            guard required.isEmpty,abs(span.start.seconds)<0.0001 else{throw error("One or more cuts are between keyframes. Choose High quality for exact cuts; lossless mode will not move your cut points.")}
        }
    }
    /// Prefer passthrough only when every requested cut is verified at a sync
    /// sample AND the composition supports MP4. No silent keyframe snapping.
    static func bestPreset(for parts:[Part],muteAudio:Bool=false) async throws -> String {
        do {
            try await requireKeyframeCuts(parts)
            let composition=try await Self.composition(parts,muteAudio:muteAudio)
            try Task.checkCancellation()
            if let session=AVAssetExportSession(asset:composition,presetName:AVAssetExportPresetPassthrough),session.supportedFileTypes.contains(.mp4){return AVAssetExportPresetPassthrough}
        } catch {try Task.checkCancellation()}
        return AVAssetExportPresetHighestQuality
    }
    static func export(_ parts: [Part], to dest: URL, preset: String = AVAssetExportPresetHighestQuality, muteAudio: Bool = false, voice:URL? = nil, voiceAt:Double = 0, voices:[(URL,Double)] = [], progress: (@Sendable (Double) -> Void)? = nil) async throws {
        if preset == AVAssetExportPresetPassthrough {try await requireKeyframeCuts(parts)}
        let composition = try await Self.composition(parts, muteAudio: muteAudio)
        if let voice {try await ShelfTrimWindow.insertVoice(voice,at:voiceAt,into:composition)}
        for (url,start) in voices {try await ShelfTrimWindow.insertVoice(url,at:start,into:composition)}
        guard let session = AVAssetExportSession(asset: composition, presetName: preset) else { throw error("Cannot prepare video export.") }
        guard !FileManager.default.fileExists(atPath: dest.path) else { throw error("Output already exists.") }
        let partial = dest.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: partial) }
        guard session.supportedFileTypes.contains(.mp4) else { throw error("This export quality does not support MP4.") }
        var monitor: Task<Void,Never>? = nil
        if let callback = progress {
            monitor = Task {
                while !Task.isCancelled {
                    callback(Double(session.progress))
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { break }
                }
            }
        }
        defer { monitor?.cancel() }
        try await withTaskCancellationHandler(operation: {
            try await session.export(to: partial, as: .mp4)
        }, onCancel: { session.cancelExport() })
        monitor?.cancel()
        try Task.checkCancellation()
        let output = AVURLAsset(url: partial)
        let actualDuration = try await output.load(.duration).seconds
        let expectedDuration = composition.duration.seconds
        let outputTracks = try await output.loadTracks(withMediaType: .video)
        guard actualDuration.isFinite, actualDuration > 0, expectedDuration.isFinite, !outputTracks.isEmpty else { throw error("Export validation failed.") }
        let fps = (try? await outputTracks[0].load(.nominalFrameRate)) ?? 30
        let tolerance = max(0.12, 2.0 / max(1, Double(fps)))
        guard abs(actualDuration - expectedDuration) <= tolerance else { throw error("Export duration does not match the edited timeline. Original files preserved.") }
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: partial, to: dest)
        progress?(1)
    }
}

@available(macOS 15, *)
@MainActor final class ShelfSilenceEditor: ObservableObject {
    @Published var threshold = -40.0
    @Published var minimum = 0.8
    @Published var message = "Analyze to see how much time can be saved."
    @Published var busy = false
    @Published private var plan: ShelfRecordingEditor.Plan?
    @Published private var preview: URL?
    private var task: Task<Void,Never>?
    private var worker: Task<ShelfRecordingEditor.Plan,Error>?
    private var exportWorker: Task<Void,Error>?
    private var panel: NSPanel?
    private var embeddedClose: (() -> Void)?
    private var embeddedShelfID: UUID?
    private let source: URL
    private let completion: (URL) -> Void
    private init(_ source: URL, completion: @escaping (URL) -> Void) { self.source = source; self.completion = completion }
    static func open(_ source: URL, shelfID: UUID? = nil, completion: @escaping (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }) {
        guard ShelfReleasePolicy.videoEditor else { return }
        if let shelfID {
            ShelfToolRouter.openEmbedded(shelfID: shelfID, urls: [source]) { close in
                let editor = ShelfSilenceEditor(source, completion: completion)
                editor.embeddedClose = close; editor.embeddedShelfID = shelfID
                return AnyView(ShelfSilenceEditorView(editor: editor))
            }
            return
        }
        let editor = ShelfSilenceEditor(source, completion: completion)
        let panel = ActionPanelWindow.make(title: "Remove Silent Parts", width: 460, height: 350, near: NSApp.keyWindow, back: { [weak editor] in editor?.requestBack() }) {
            ShelfSilenceEditorView(editor: editor)
        }
        editor.panel = panel; panel.makeKeyAndOrderFront(nil)
    }
    fileprivate func resizeToFit(_ sizes: [String: CGFloat]) {
        if let panel { ActionPanelWindow.fit(panel, sizes: sizes) }
    }
    fileprivate func requestBack() {
        if busy { worker?.cancel(); exportWorker?.cancel() }
        else { close(save: false) }
    }
    fileprivate var view: some View {
        VStack(alignment: .leading, spacing: 12) {
            ActionPanelHeader(title: "Remove Silent Parts", subtitle: source.lastPathComponent, symbol: "waveform")
                .fixedSize(horizontal: false, vertical: true).layoutPriority(1).measureToolHeight("header")
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ActionPanelGroup {
                        HStack { Text("Silence threshold"); Spacer(); Text("\(Int(threshold)) dBFS") }
                        Slider(value: Binding(get: { self.threshold }, set: { self.threshold = $0; self.plan = nil }), in: -60 ... -20, step: 1)
                        Divider()
                        HStack { Text("Minimum silence"); Spacer(); Text(String(format: "%.1f s", minimum)) }
                        Slider(value: Binding(get: { self.minimum }, set: { self.minimum = $0; self.plan = nil }), in: 0.4 ... 3, step: 0.1)
                    }.disabled(busy || preview != nil)
                    ActionPanelGroup {
                        Text(message).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Divider()
                        ActionPanelSafety()
                    }
                }.padding(1).fixedSize(horizontal: false, vertical: true).measureToolHeight("body")
            }
            Divider()
            HStack(spacing: 8) {
                if busy { ProgressView().controlSize(.small) }
                Spacer(minLength: 0)
                Button(action: requestBack) { Label(busy ? "Cancel" : "Back", systemImage: "chevron.left") }.buttonStyle(ShelfGlassButton())
                if preview != nil {
                    Button("Play Preview") { if let preview = self.preview { NSWorkspace.shared.open(preview) } }.buttonStyle(ShelfGlassButton()).disabled(busy)
                    Button("Save Copy") { self.close(save: true) }.buttonStyle(ShelfGlassButton(prominent: true)).keyboardShortcut(.defaultAction).disabled(busy)
                } else {
                    Button("Analyze") { self.analyze() }.buttonStyle(ShelfGlassButton()).disabled(busy)
                    Button("Create Preview") { self.create() }.buttonStyle(ShelfGlassButton(prominent: true)).disabled(busy || plan == nil)
                }
            }.fixedSize(horizontal: false, vertical: true).layoutPriority(1).measureToolHeight("footer")
        }.padding(16).frame(maxWidth: .infinity, maxHeight: .infinity)
        .onReceive(NotificationCenter.default.publisher(for: .shelfToolBackRequested)) { event in
            if let id = self.embeddedShelfID, event.object as? UUID == id { self.requestBack() }
        }
    }
    private func analyze() {
        let url = source, t = threshold, m = minimum; busy = true; message = "Analyzing all audio tracks…"; plan = nil
        let job = Task.detached(priority: .userInitiated) { try await ShelfRecordingEditor.analyze(url, threshold: t, minimum: m) }; worker = job
        task = Task { do { let p = try await job.value; try Task.checkCancellation(); guard !job.isCancelled else { throw CancellationError() }; plan = p; message = String(format: "Original %.1fs · Edited %.1fs · Saved %.1fs", p.duration,p.kept,p.duration-p.kept) } catch { message = error.localizedDescription }; busy = false; worker = nil; task = nil }
    }
    private func create() {
        guard let plan else { return }; busy = true; message = "Rendering preview…"
        do {
            let folder = try ShelfWritableStorage.newFolder("Output"), dest = folder.appendingPathComponent(source.deletingPathExtension().lastPathComponent + "-trimmed.mp4")
            let job = Task.detached(priority: .userInitiated) { try await ShelfRecordingEditor.export(plan.parts, to: dest) }; exportWorker = job
            task = Task { do { try await job.value; guard !job.isCancelled else { throw CancellationError() }; preview = dest; message = "Preview ready. Play it before saving." } catch { try? FileManager.default.removeItem(at: folder); message = error.localizedDescription }; busy = false; exportWorker = nil; task = nil }
        } catch { busy = false; message = error.localizedDescription }
    }
    private func close(save: Bool) {
        if let preview { if save { completion(preview) } else { try? FileManager.default.removeItem(at: preview) } }
        panel?.orderOut(nil); panel?.contentView = nil; panel = nil
        let callback = embeddedClose; embeddedClose = nil; callback?()
    }
}

@available(macOS 15, *) private struct ShelfSilenceEditorView: View {
    @ObservedObject var editor: ShelfSilenceEditor
    var body: some View {
        editor.view.onPreferenceChange(ToolHeightPreference.self) { sizes in
            Task { @MainActor in editor.resizeToFit(sizes) }
        }
    }
}
