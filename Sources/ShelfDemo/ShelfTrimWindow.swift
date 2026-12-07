import AppKit
import SwiftUI
import AVKit
@preconcurrency import AVFoundation
import UniformTypeIdentifiers
import Speech
import CoreVideo
import CoreImage
import QuartzCore

@available(macOS 15.0, *)
@MainActor final class ShelfTrimWindow: NSObject, ObservableObject, NSWindowDelegate {
    private static var active: [UUID:ShelfTrimWindow] = [:]
    private let id=UUID()
    private let workspace: ShelfVideoWorkspace
    let source:URL
    let player=AVPlayer()
    private let completion:(URL)->Void
    private var panel:NSWindow?
    private var importPicker:NSOpenPanel?
    private var initialURLs:[URL]=[]
    private var task:Task<Void,Never>?
    private var previewTask:Task<Void,Never>?
    private var previewOperations: [UUID: Task<Void,Never>] = [:]
    let timelineThumbnails = ShelfTimelineThumbnailStore()
    private var timeObserver:Any?
    private var keyMonitor:Any?
    private var endObserver:NSObjectProtocol?
    private var revision=UUID()
    private var seekRevision=UUID()
    private var seeking=false
    private var scrubTask: Task<Void,Never>?
    private var pendingScrub: Double?
    private var isScrubbing = false
    private var hoverClipID: UUID?
    private var hoverLastSeek: Double = 0
    private var hoverLastTarget: Double = -1
    // Skim the existing player; do not alter the committed playhead or edit state.
    func skimClip(_ id: UUID, at time: Double) {
        guard canSave, hoverPreviewAllowed, !playing, !seeking, !isScrubbing, time.isFinite else { return }
        let target = min(max(0, outputDuration - 0.5 / max(1, fps)), max(0, time))
        let now = ProcessInfo.processInfo.systemUptime
        if now - hoverLastSeek < (ProcessInfo.processInfo.isLowPowerModeEnabled ? 0.20 : 0.10) { return }
        if hoverClipID == id && abs(target - hoverLastTarget) < 0.5 / max(1, fps) { return }
        hoverClipID = id; hoverLastSeek = now; hoverLastTarget = target
        let tolerance = CMTime(seconds: 0.08, preferredTimescale: 60000)
        player.currentItem?.cancelPendingSeeks()
        player.seek(to: CMTime(seconds: target, preferredTimescale: 60000), toleranceBefore: tolerance, toleranceAfter: tolerance, completionHandler: { _ in })
    }
    func endClipSkim(_ id: UUID) {
        guard hoverClipID == id else { return }
        hoverClipID = nil; hoverLastTarget = -1
        guard ready, !loading, !busy, !playing, !voiceRecording, !isScrubbing else { return }
        seek(current)
    }
    private func cancelClipSkim() {
        if hoverClipID != nil { hoverClipID = nil; hoverLastTarget = -1; player.currentItem?.cancelPendingSeeks() }
    }
    @Published private(set) var session=ShelfClipSequence()
    @Published private(set) var media:[ShelfClipSequence.Clip]=[]
    private var geometry: CGRect?
    private var preparedFiles = Set<URL>()
    @Published private(set) var mediaNames: [URL:String] = [:]
    private var importedOrigins: [URL:URL] = [:]
    @Published var imageDuration = 3.0
    @Published var canvasRatio = "Original"
    @Published var canvasColor = "Black"
    @Published var canvasFill = false
    @Published var customCanvasWidth = 1920
    @Published var customCanvasHeight = 1080
    var effectiveCanvasRatio: String {
        canvasRatio == "Custom" ? "\(customCanvasWidth)x\(customCanvasHeight)" : canvasRatio
    }
    let waveformStore = ShelfWaveformStore()
    var validCanvas: Bool {
        guard canvasRatio == "Custom" else{return true}
        return (2...3840).contains(customCanvasWidth) && (2...3840).contains(customCanvasHeight) && customCanvasWidth % 2 == 0 && customCanvasHeight % 2 == 0 && customCanvasWidth * customCanvasHeight <= 8_294_400
    }
    struct VisualOverlay: Codable, Identifiable, Sendable {
        var id=UUID(); var url:URL; var start:Double; var sourceStart:Double; var duration:Double
        var audioVolume:Double?=nil; var maxSourceDuration:Double?=nil; var x:Double=0.72; var y:Double=0.28; var scale:Double=0.30; var opacity:Double=1
    }
    @Published private(set) var visualOverlays:[VisualOverlay]=[]
    @Published var selectedOverlay:UUID?
    func chooseOverlay(_ id:UUID) {
        guard visualOverlays.contains(where:{$0.id==id}) else{return};selectedOverlay=id;selectedClip=nil;selectedVoice=nil;selectedCaptionStart=nil
    }
    func addVisualOverlay(_ clip:ShelfClipSequence.Clip, at requested:Double?=nil) {
        let current=max(0,requested ?? self.current)
        guard canEdit,current<outputDuration,visualOverlays.count<16 else {message="Move before the end; up to 16 overlays per project.";return}
        let item=VisualOverlay(url:clip.url,start:current,sourceStart:ShelfClipSequence.seconds(clip.start),duration:min(outputDuration-current,ShelfClipSequence.seconds(clip.length)))
        var newItem=item;newItem.maxSourceDuration=ShelfClipSequence.seconds(clip.length);visualOverlays.append(newItem);chooseOverlay(item.id);rebuildPreview(at:self.current)
    }
    func updateVisualOverlay(_ item:VisualOverlay) {
        guard canEdit,let index=visualOverlays.firstIndex(where:{$0.id==item.id}),item.start.isFinite,item.duration.isFinite,item.x.isFinite,item.y.isFinite,item.scale.isFinite,item.opacity.isFinite,item.start>=0,item.start<outputDuration,item.duration>0,(0...1).contains(item.x),(0...1).contains(item.y),(0.05...1).contains(item.scale),(0...1).contains(item.opacity) else{return}
        var next=item;next.audioVolume=min(1,max(0,item.audioVolume ?? 0));next.duration=min(next.duration,visualOverlays[index].maxSourceDuration ?? visualOverlays[index].duration,outputDuration-next.start)
        visualOverlays[index]=next;rebuildPreview(at:current)
    }
    func reorderVisualOverlay(_ direction:Int) {
        guard canEdit,let id=selectedOverlay,let i=visualOverlays.firstIndex(where:{$0.id==id}),visualOverlays.indices.contains(i+direction) else{return}
        visualOverlays.swapAt(i,i+direction);rebuildPreview(at:current)
    }
    func removeVisualOverlay() {
        guard canEdit,let id=selectedOverlay else{return};visualOverlays.removeAll{$0.id==id};selectedOverlay=nil;rebuildPreview(at:current)
    }
    // Optional volume preserves compatibility with projects saved before layer audio.
    private func insertOverlayAudio(_ asset:AVMutableComposition) async throws -> AVMutableAudioMix? {
        let total=asset.duration.seconds
        var inputs:[AVAudioMixInputParameters]=[]
        for overlay in visualOverlays {
            try Task.checkCancellation()
            let gain=overlay.audioVolume ?? 0
            guard gain.isFinite,gain>0,overlay.start>=0,overlay.start<total else {continue}
            let source=AVURLAsset(url:overlay.url)
            guard let track=try await source.loadTracks(withMediaType:.audio).first else {continue}
            let range=try await track.load(.timeRange)
            let a=max(overlay.sourceStart,range.start.seconds)
            let b=min(overlay.sourceStart+overlay.duration,range.end.seconds,overlay.sourceStart+total-overlay.start)
            guard b>a else {continue}
            let start=CMTime(seconds:overlay.start+a-overlay.sourceStart,preferredTimescale:60000)
            guard let target=asset.addMutableTrack(withMediaType:.audio,preferredTrackID:kCMPersistentTrackID_Invalid) else {throw ShelfRecordingEditor.error("Cannot add layer audio.")}
            try target.insertTimeRange(CMTimeRange(start:CMTime(seconds:a,preferredTimescale:60000),duration:CMTime(seconds:b-a,preferredTimescale:60000)),of:track,at:start)
            let input=AVMutableAudioMixInputParameters(track:target)
            input.setVolume(Float(min(1,gain)),at:start)
            inputs.append(input)
        }
        guard !inputs.isEmpty else {return nil}
        let mix=AVMutableAudioMix();mix.inputParameters=inputs;return mix
    }
    // Each overlay uses an independent composition track; instructions cover the full project.
    private func layeredComposition(_ asset:AVMutableComposition,ratio:String,color:String,fill:Bool) async throws -> AVMutableVideoComposition? {
        let overlays=visualOverlays.filter{$0.start<asset.duration.seconds}
        guard !overlays.isEmpty else{return try await canvasComposition(asset,ratio:ratio,color:color,fill:fill)}
        guard let base=try await canvasComposition(asset,ratio:ratio,color:color,fill:fill,force:true),let instruction=base.instructions.first as? AVMutableVideoCompositionInstruction,let baseLayer=instruction.layerInstructions.first else{throw ShelfRecordingEditor.error("Cannot configure overlay canvas.")}
        let total=asset.duration;let size=base.renderSize
        var layers:[(CMTimeRange,AVMutableVideoCompositionLayerInstruction)]=[]
        for overlay in overlays {
            let sourceAsset=AVURLAsset(url:overlay.url)
            guard let track=try await sourceAsset.loadTracks(withMediaType:.video).first else{throw ShelfRecordingEditor.error("Overlay video missing.")}
            let natural=try await track.load(.naturalSize), transform=try await track.load(.preferredTransform)
            let bounds=CGRect(origin:.zero,size:natural).applying(transform).standardized
            let available=try await track.load(.timeRange)
            let start=CMTime(seconds:overlay.start,preferredTimescale:60000), sourceStart=CMTime(seconds:overlay.sourceStart,preferredTimescale:60000)
            let length=min(overlay.duration,total.seconds-overlay.start,available.end.seconds-overlay.sourceStart)
            guard length>0,bounds.width>0,bounds.height>0,sourceStart>=available.start,let target=asset.addMutableTrack(withMediaType:.video,preferredTrackID:kCMPersistentTrackID_Invalid) else{throw ShelfRecordingEditor.error("Invalid overlay range.")}
            let span=CMTime(seconds:length,preferredTimescale:60000)
            try target.insertTimeRange(CMTimeRange(start:sourceStart,duration:span),of:track,at:start)
            let factor=min(size.width*overlay.scale/bounds.width,size.height*overlay.scale/bounds.height)
            let placement=transform.concatenating(.init(translationX:-bounds.minX,y:-bounds.minY)).concatenating(.init(scaleX:factor,y:factor)).concatenating(.init(translationX:size.width*overlay.x-bounds.width*factor/2,y:size.height*overlay.y-bounds.height*factor/2))
            let layer=AVMutableVideoCompositionLayerInstruction(assetTrack:target)
            layer.setTransform(placement,at:start);layer.setOpacity(Float(overlay.opacity),at:start)
            layers.append((CMTimeRange(start:start,duration:span),layer))
        }
        let points=Array(Set(([CMTime.zero,total]+layers.flatMap{[$0.0.start,$0.0.end]}).map{$0.convertScale(60000,method:.default).value})).sorted()
        var instructions:[AVMutableVideoCompositionInstruction]=[]
        for (a,b) in zip(points,points.dropFirst()) where b>a {
            let start=CMTime(value:a,timescale:60000),end=CMTime(value:b,timescale:60000)
            let item=AVMutableVideoCompositionInstruction();item.timeRange=CMTimeRange(start:start,end:end);item.backgroundColor=instruction.backgroundColor
            item.layerInstructions=layers.reversed().filter{$0.0.start<=start && start<$0.0.end}.map{$0.1}+[baseLayer]
            instructions.append(item)
        }
        base.instructions=instructions;return base
    }
    func applyCanvas() { guard canEdit else{return};guard validCanvas else{message="Enter valid even canvas dimensions.";return};rebuildPreview(at:current) }
    static func canvasBackground(_ name:String)->NSColor {
        switch name {case "White":return .white;case "Gray":return .darkGray;case "Blue":return .systemBlue;case "Red":return .systemRed;case "Green":return .systemGreen;case "Purple":return .systemPurple;case "Orange":return .systemOrange;default:return .black}
    }
    private func canvasComposition(_ asset:AVAsset, ratio:String, color:String, fill:Bool,force:Bool=false) async throws -> AVMutableVideoComposition? {
        guard force || ratio != "Original" || color != "Black" || fill else{return nil}
        guard let track=try await asset.loadTracks(withMediaType:.video).first else{throw ShelfRecordingEditor.error("No video track.")}
        let natural=try await track.load(.naturalSize), transform=try await track.load(.preferredTransform)
        let bounds=CGRect(origin:.zero,size:natural).applying(transform).standardized
        guard bounds.width>0,bounds.height>0 else{throw ShelfRecordingEditor.error("Invalid video size.")}
        let ratios:[String:Double]=["16:9":16.0/9,"9:16":9.0/16,"1:1":1,"4:3":4.0/3]
        let r=ratios[ratio] ?? Double(bounds.width/bounds.height)
        let h=min(2160, min(Double(bounds.height),3840/r))
        let canvas: CGSize
        if ratio.contains("x") {
            let dims=ratio.split(separator:"x").compactMap{Int($0)}
            guard dims.count==2, dims.allSatisfy({ $0 >= 2 && $0 <= 3840 && $0 % 2 == 0 }), dims[0]*dims[1] <= 8_294_400 else {
                throw ShelfRecordingEditor.error("Custom canvas requires even dimensions from 2 to 3840, up to 8.3 megapixels.")
            }
            canvas=CGSize(width:dims[0],height:dims[1])
        } else if force && ratio == "Original" {canvas=CGSize(width:max(2,Int(bounds.width/2)*2),height:max(2,Int(bounds.height/2)*2))} else { canvas=CGSize(width:max(2,Int(h*r/2)*2),height:max(2,Int(h/2)*2)) }
        let scale=fill ? max(canvas.width/bounds.width,canvas.height/bounds.height):min(canvas.width/bounds.width,canvas.height/bounds.height)
        let placement=transform.concatenating(.init(translationX:-bounds.minX,y:-bounds.minY)).concatenating(.init(scaleX:scale,y:scale)).concatenating(.init(translationX:(canvas.width-bounds.width*scale)/2,y:(canvas.height-bounds.height*scale)/2))
        let layer=AVMutableVideoCompositionLayerInstruction(assetTrack:track);layer.setTransform(placement,at:.zero)
        let instruction=AVMutableVideoCompositionInstruction();instruction.timeRange=CMTimeRange(start:.zero,duration:try await asset.load(.duration));instruction.layerInstructions=[layer]
        instruction.backgroundColor = Self.canvasBackground(color).cgColor
        let video=AVMutableVideoComposition();video.renderSize=canvas;video.frameDuration=CMTime(value:1,timescale:30);video.instructions=[instruction];return video
    }
    var canDissolve:Bool {canEdit && (session.index(selectedClip).map{$0+1<session.clips.count} ?? false)}
    func dissolveNext(seconds:Double,dipToBlack:Bool=false) {
        guard canDissolve,let index=session.index(selectedClip),seconds.isFinite,seconds>0 else{return}
        let first=session.clips[index],second=session.clips[index+1],position=ShelfClipSequence.seconds(session.starts[index])
        let a=ShelfClipSequence.seconds(first.length),b=ShelfClipSequence.seconds(second.length),span=min(seconds,a/2,b/2)
        guard span>=max(1/first.fps,1/second.fps) else{message="Clips are too short for a dissolve.";return}
        pause();busy=true;message="Rendering cross dissolve…"
        task=Task { [weak self] in
            guard let self else{return};let out=self.workspace.output("mp4")
            defer{self.busy=false;self.task=nil}
            do {
                let composition=AVMutableComposition()
                let t=CMTime(seconds:span,preferredTimescale:60000),firstEnd=CMTime(seconds:a,preferredTimescale:60000),join=firstEnd-t,total=join+CMTime(seconds:b,preferredTimescale:60000)
                var videoLayers:[AVMutableVideoCompositionLayerInstruction]=[],mixInputs:[AVMutableAudioMixInputParameters]=[]
                var renderSize:CGSize?
                for (offset,clip) in [first,second].enumerated() {
                    let asset=AVURLAsset(url:clip.url)
                    guard let sourceTrack=try await asset.loadTracks(withMediaType:.video).first,let target=composition.addMutableTrack(withMediaType:.video,preferredTrackID:kCMPersistentTrackID_Invalid) else{throw ShelfRecordingEditor.error("Missing transition video track.")}
                    let size=try await sourceTrack.load(.naturalSize),transform=try await sourceTrack.load(.preferredTransform)
                    let bounds=CGRect(origin:.zero,size:size).applying(transform).standardized
                    guard bounds.width>0,bounds.height>0 else{throw ShelfRecordingEditor.error("Invalid transition dimensions.")}
                    if renderSize==nil {renderSize=CGSize(width:max(2,Int(bounds.width/2)*2),height:max(2,Int(bounds.height/2)*2))}
                    guard let canvas=renderSize else{return}
                    let scale=min(canvas.width/bounds.width,canvas.height/bounds.height)
                    let placement=transform.concatenating(.init(translationX:-bounds.minX,y:-bounds.minY)).concatenating(.init(scaleX:scale,y:scale)).concatenating(.init(translationX:(canvas.width-bounds.width*scale)/2,y:(canvas.height-bounds.height*scale)/2))
                    let sourceStart=CMTime(seconds:ShelfClipSequence.seconds(clip.start),preferredTimescale:60000),length=CMTime(seconds:ShelfClipSequence.seconds(clip.length),preferredTimescale:60000),at=offset==0 ? CMTime.zero:join
                    let range=CMTimeRange(start:sourceStart,duration:length)
                    try target.insertTimeRange(range,of:sourceTrack,at:at)
                    let layer=AVMutableVideoCompositionLayerInstruction(assetTrack:target);layer.setTransform(placement,at:at)
                    if dipToBlack {
                        let half=CMTimeMultiplyByFloat64(t,multiplier:0.5)
                        if offset==0 {layer.setOpacityRamp(fromStartOpacity:1,toEndOpacity:0,timeRange:CMTimeRange(start:join,duration:half))}
                        else {layer.setOpacity(0,at:join);layer.setOpacityRamp(fromStartOpacity:0,toEndOpacity:1,timeRange:CMTimeRange(start:join+half,duration:t-half))}
                    } else if offset==1 {layer.setOpacityRamp(fromStartOpacity:0,toEndOpacity:1,timeRange:CMTimeRange(start:join,duration:t))}
                    videoLayers.append(layer)
                    for audio in try await asset.loadTracks(withMediaType:.audio) {
                        let available=try await audio.load(.timeRange),common=CMTimeRangeGetIntersection(range, otherRange: available)
                        guard common.duration.seconds>0 else{continue}
                        guard let dest=composition.addMutableTrack(withMediaType:.audio,preferredTrackID:kCMPersistentTrackID_Invalid) else{throw ShelfRecordingEditor.error("Cannot create transition audio.")}
                        try dest.insertTimeRange(common,of:audio,at:at+common.start-sourceStart)
                        let param=AVMutableAudioMixInputParameters(track:dest);param.setVolumeRamp(fromStartVolume:offset==0 ? 1:0,toEndVolume:offset==0 ? 0:1,timeRange:CMTimeRange(start:join,duration:t));mixInputs.append(param)
                    }
                }
                guard let renderSize,videoLayers.count==2 else{throw ShelfRecordingEditor.error("Transition setup failed.")}
                func instruction(_ start:CMTime,_ end:CMTime,_ layers:[AVMutableVideoCompositionLayerInstruction])->AVMutableVideoCompositionInstruction {
                    let item=AVMutableVideoCompositionInstruction();item.timeRange=CMTimeRange(start:start,end:end);item.layerInstructions=layers;item.backgroundColor=CGColor(gray:0,alpha:1);return item
                }
                let video=AVMutableVideoComposition();video.renderSize=renderSize;video.frameDuration=CMTime(seconds:1/max(first.fps,second.fps),preferredTimescale:60000)
                video.instructions=[instruction(.zero,join,[videoLayers[0]]),instruction(join,firstEnd,[videoLayers[1],videoLayers[0]]),instruction(firstEnd,total,[videoLayers[1]])]
                let mix=AVMutableAudioMix();mix.inputParameters=mixInputs
                guard let exporter=AVAssetExportSession(asset:composition,presetName:AVAssetExportPresetHighestQuality) else{throw ShelfRecordingEditor.error("Cannot render transition.")};exporter.videoComposition=video;exporter.audioMix=mix
                try await withTaskCancellationHandler(operation:{try await exporter.export(to:out,as:.mp4)},onCancel:{exporter.cancelExport()});try Task.checkCancellation()
                let actual=try await AVURLAsset(url:out).load(.duration).seconds
                guard actual.isFinite,abs(actual-total.seconds)<max(0.08,2/first.fps) else{throw ShelfRecordingEditor.error("Unexpected transition duration.")}
                var next=self.session.clips;next.replaceSubrange(index...index+1,with:[ShelfClipSequence.Clip(id:first.id,url:out,start:0,end:ShelfClipSequence.ticks(actual),fps:max(first.fps,second.fps))])
                guard self.session.commit(next) else{throw ShelfRecordingEditor.error("Cannot replace transition clips.")}
                self.preparedFiles.insert(out);self.mediaNames[out]=dipToBlack ? "Dip to black":"Cross dissolve";self.selectedClip=first.id;self.rebuildPreview(at:position+join.seconds)
            }catch{try? FileManager.default.removeItem(at:out);self.message=Task.isCancelled ? "Transition cancelled.":error.localizedDescription}
        }
    }
    func animateClip(entrance:String,exit:String,seconds:Double,staticTransform:String?=nil) {
        guard canEdit,let index=session.index(selectedClip),entrance != "None" || exit != "None" || staticTransform != nil else{return}
        let clip=session.clips[index], position=ShelfClipSequence.seconds(session.starts[index])
        let part=ShelfRecordingEditor.Part(url:clip.url,start:ShelfClipSequence.seconds(clip.start),duration:ShelfClipSequence.seconds(clip.length))
        pause();busy=true;message="Rendering clip animation…"
        task=Task { [weak self] in
            guard let self else{return}
            let out=self.workspace.output("mp4")
            defer{self.busy=false;self.task=nil}
            do {
                let asset=try await ShelfRecordingEditor.composition([part])
                guard let track=try await asset.loadTracks(withMediaType:.video).first else{throw ShelfRecordingEditor.error("Missing video track.")}
                let size=try await track.load(.naturalSize), transform=try await track.load(.preferredTransform)
                guard transform.isIdentity,size.width>=2,size.height>=2 else{throw ShelfRecordingEditor.error("Animations currently require upright clips.")}
                let total=asset.duration, length=total.seconds
                let span=min(seconds,length/2)
                guard staticTransform != nil || span>=1/clip.fps else{throw ShelfRecordingEditor.error("Clip is too short for this animation.")}
                let t=CMTime(seconds:span,preferredTimescale:60000)
                let layer=AVMutableVideoCompositionLayerInstruction(assetTrack:track)
                func effect(_ name:String)->CGAffineTransform {
                    switch name {
                    case "Zoom In":return .init(scaleX:0.8,y:0.8).concatenating(.init(translationX:size.width*0.1,y:size.height*0.1))
                    case "Zoom Out":return .init(scaleX:1.2,y:1.2).concatenating(.init(translationX:-size.width*0.1,y:-size.height*0.1))
                    case "Slide Fade":return .init(translationX:-size.width*0.25,y:0)
                    default:return .identity
                    }
                }
                layer.setTransform(.identity,at:.zero);layer.setOpacity(1,at:.zero)
                if let mode=staticTransform {
                    let center=CGAffineTransform(translationX:-size.width/2,y:-size.height/2)
                    let back=CGAffineTransform(translationX:size.width/2,y:size.height/2)
                    let factor=min(size.width/size.height,size.height/size.width)
                    let change:CGAffineTransform
                    switch mode {
                    case "Rotate Left":change=CGAffineTransform(rotationAngle:-.pi/2).concatenating(.init(scaleX:factor,y:factor))
                    case "Rotate Right":change=CGAffineTransform(rotationAngle:.pi/2).concatenating(.init(scaleX:factor,y:factor))
                    case "Flip Horizontal":change = .init(scaleX:-1,y:1)
                    case "Flip Vertical":change = .init(scaleX:1,y:-1)
                    default:change = .init(scaleX:1.2,y:1.2)
                    }
                    layer.setTransform(center.concatenating(change).concatenating(back),at:.zero)
                }
                if entrance != "None" {
                    let range=CMTimeRange(start:.zero,duration:t)
                    layer.setTransformRamp(fromStart:effect(entrance),toEnd:.identity,timeRange:range)
                    if entrance == "Soft Reveal" {layer.setCropRectangleRamp(fromStartCropRectangle:CGRect(x:0,y:0,width:1,height:size.height),toEndCropRectangle:CGRect(origin:.zero,size:size),timeRange:range)}
                    if entrance == "Fade" || entrance == "Slide Fade" {layer.setOpacityRamp(fromStartOpacity:0,toEndOpacity:1,timeRange:range)}
                }
                if exit != "None" {
                    let range=CMTimeRange(start:total-t,duration:t)
                    layer.setTransformRamp(fromStart:.identity,toEnd:effect(exit),timeRange:range)
                    if exit == "Soft Reveal" {layer.setCropRectangleRamp(fromStartCropRectangle:CGRect(origin:.zero,size:size),toEndCropRectangle:CGRect(x:0,y:0,width:1,height:size.height),timeRange:range)}
                    if exit == "Fade" || exit == "Slide Fade" {layer.setOpacityRamp(fromStartOpacity:1,toEndOpacity:0,timeRange:range)}
                }
                let instruction=AVMutableVideoCompositionInstruction();instruction.timeRange=CMTimeRange(start:.zero,duration:total);instruction.layerInstructions=[layer];instruction.backgroundColor=CGColor(gray:0,alpha:1)
                let video=AVMutableVideoComposition();video.renderSize=size;video.frameDuration=CMTime(seconds:1/clip.fps,preferredTimescale:60000);video.instructions=[instruction]
                guard let exporter=AVAssetExportSession(asset:asset,presetName:AVAssetExportPresetHighestQuality) else{throw ShelfRecordingEditor.error("Cannot render animation.")}
                if [entrance,exit].contains(where:{$0=="Blur" || $0=="Circle"}) {
                    // CI path handles all animation choices when either end needs a pixel effect.
                    let filtered=AVVideoComposition(asset:asset,applyingCIFiltersWithHandler:{ request in
                        let source=request.sourceImage
                        let extent=source.extent
                        let now=request.compositionTime.seconds
                        let incoming=now<span
                        let outgoing=now>length-span
                        let amount=max(0,min(1,incoming ? 1-now/span : (outgoing ? (now-(length-span))/span:0)))
                        let name=incoming ? entrance:(outgoing ? exit:"None")
                        let black=CIImage(color:CIColor(red:0,green:0,blue:0,alpha:1)).cropped(to:extent)
                        var result=source
                        let k=CGFloat(amount)
                        switch name {
                        case "Blur":result=source.clampedToExtent().applyingFilter("CIGaussianBlur",parameters:[kCIInputRadiusKey:24*k]).cropped(to:extent)
                        case "Circle":
                            if k>0.0001 {
                                let radius=CGFloat(hypot(Double(extent.width),Double(extent.height)))/2*(1-k)
                                let mask=CIFilter(name:"CIRadialGradient",parameters:["inputCenter":CIVector(x:extent.midX,y:extent.midY),"inputRadius0":max(0,radius-2),"inputRadius1":max(0.1,radius),"inputColor0":CIColor(red:1,green:1,blue:1,alpha:1),"inputColor1":CIColor(red:0,green:0,blue:0,alpha:1)])?.outputImage?.cropped(to:extent)
                                if let mask {result=source.applyingFilter("CIBlendWithMask",parameters:[kCIInputBackgroundImageKey:black,kCIInputMaskImageKey:mask])}
                            }
                        case "Zoom In","Zoom Out":
                            let scale=1+(name=="Zoom In" ? -0.2:0.2)*k
                            result=source.transformed(by:CGAffineTransform(translationX:-extent.midX,y:-extent.midY).concatenating(.init(scaleX:scale,y:scale)).concatenating(.init(translationX:extent.midX,y:extent.midY)))
                        case "Slide Fade":result=source.transformed(by:.init(translationX:-extent.width*0.25*k,y:0))
                        case "Soft Reveal":result=source.cropped(to:CGRect(x:extent.minX,y:extent.minY,width:max(1,extent.width*(1-k)),height:extent.height))
                        default:break
                        }
                        if name=="Fade" || name=="Slide Fade" {result=result.applyingFilter("CIColorMatrix",parameters:["inputAVector":CIVector(x:0,y:0,z:0,w:1-k)])}
                        request.finish(with:result.composited(over:black).cropped(to:extent),context:nil)
                    })
                    exporter.videoComposition=filtered
                } else {exporter.videoComposition=video}
                try await withTaskCancellationHandler(operation:{try await exporter.export(to:out,as:.mp4)},onCancel:{exporter.cancelExport()})
                try Task.checkCancellation()
                let actual=try await AVURLAsset(url:out).load(.duration).seconds
                guard actual.isFinite,actual>0,abs(actual-length)<max(0.06,2/clip.fps) else{throw ShelfRecordingEditor.error("Animation changed clip duration unexpectedly.")}
                var next=self.session.clips;next[index] = .init(id:clip.id,url:out,start:0,end:ShelfClipSequence.ticks(actual),fps:clip.fps)
                guard self.session.commit(next) else{throw ShelfRecordingEditor.error("Cannot replace animated clip.")}
                self.preparedFiles.insert(out);self.mediaNames[out]=self.mediaName(clip.url)+(staticTransform.map{" (\($0))"} ?? " (animated)");self.rebuildPreview(at:position)
            }catch{try? FileManager.default.removeItem(at:out);self.message=Task.isCancelled ? "Animation cancelled.":error.localizedDescription}
        }
    }
    func mediaName(_ url:URL)->String {mediaNames[url] ?? url.lastPathComponent}
    private func sourceKey(_ url:URL)->URL {url.standardizedFileURL.resolvingSymlinksInPath()}
    private func registerMedia(_ clips:[ShelfClipSequence.Clip]) {
        for clip in clips where !media.contains(where:{$0.url == clip.url}) {media.append(clip)}
        refreshThumbnails()
    }
    private var transform: CGAffineTransform?
    @Published var selectedClip: UUID?
    @Published private(set) var duration=0.0
    @Published private(set) var current=0.0
    @Published private(set) var ready=false
    @Published private(set) var loading=false
    @Published private(set) var playing=false
    @Published private(set) var hoverPreviewAllowed = true
    @Published private(set) var thumbnails:[URL:[NSImage?]]=[:]
    private var thumbnailTask:Task<Void,Never>?
    @Published var busy=false
    @Published var captions:[CaptureSpeech.Cue]=[]
    @Published var captionStyle=CaptureSpeech.EditorStyle()
    var activeCaptionStyle:CaptureSpeech.EditorStyle { activeCue?.style ?? captionStyle }
    var editingCaptionStyle:CaptureSpeech.EditorStyle {
        get { captions.first(where:{$0.start==selectedCaptionStart})?.style ?? captionStyle }
        set { if let start=selectedCaptionStart,let i=captions.firstIndex(where:{$0.start==start}) { captions[i].style=newValue } else { captionStyle=newValue } }
    }
    func addElement(_ glyph:String) {
        let start=current,end=min(outputDuration,start+imageDuration)
        guard updateCaption(original:nil,text:glyph,start:start,end:end) else{return}
        var style=captionStyle;style.background=false;style.scale=0.09;style.colorName="White";editingCaptionStyle=style
    }
    @Published var selectedVoice:UUID?
    @Published var selectedCaptionStart:Double?
    var activeCue:CaptureSpeech.Cue? { captions.first(where:{$0.start <= current && current < $0.end}) }
    func chooseVoice(_ id:UUID){guard canSave else{return};selectedVoice=id;selectedClip=nil;selectedCaptionStart=nil;selectedOverlay=nil}
    func chooseCaption(_ start:Double){guard canSave else{return};selectedCaptionStart=start;selectedClip=nil;selectedVoice=nil;selectedOverlay=nil}
    func deleteSelection(){
        guard canSave else{return}
        if selectedOverlay != nil {removeVisualOverlay()}else if let id=selectedVoice,let i=voiceSegments.firstIndex(where:{$0.id==id}) {
            let v=voiceSegments.remove(at:i);selectedVoice=nil;retiredVoiceFiles.append(v.url);rebuildPreview(at:current)
        }else if let start=selectedCaptionStart { captions.removeAll{$0.start==start};selectedCaptionStart=nil }
        else {deleteActive()}
    }
    // Recovery snapshots keep generated media independent of the editor's temporary files.
    private struct RecoveryClip: Codable, Sendable {
        let id: UUID; let url: URL; let start: Int64; let end: Int64; let fps: Double
    }
    private struct RecoveryVoice: Codable, Sendable {
        let id: UUID; let url: URL; let start: Double; let duration: Double
    }
    private struct RecoveryCue: Codable, Sendable { let start: Double; let end: Double; let text: String; var style:CaptureSpeech.EditorStyle? = nil }
    private struct RecoveryProject: Codable, Sendable {
        let source: URL; let clips: [RecoveryClip]; let media: [RecoveryClip]; let voices: [RecoveryVoice]; let captions: [RecoveryCue]
        let ratio: String; let color: String; let fill: Bool; let width: Int; let height: Int
        let scale: Double; let textColor: String; let bold: Bool; let background: Bool; let mute: Bool
        var overlays:[VisualOverlay]? = nil
    }
    private var recoveryTask: Task<Void,Never>?
    private var lastRecovery: Data?
    private var recoveryCopies = Set<URL>()
    private var recoveryFailed = false
    private var recoveryFolder: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/DropShelf/Video Projects",isDirectory:true).appendingPathComponent(id.uuidString,isDirectory:true)
    }
    private func recoverySnapshot() -> RecoveryProject {
        func record(_ c:ShelfClipSequence.Clip)->RecoveryClip { .init(id:c.id,url:c.url,start:c.start,end:c.end,fps:c.fps) }
        return .init(source:source,clips:session.clips.map(record),media:media.map(record),voices:voiceSegments.map{.init(id:$0.id,url:$0.url,start:$0.start,duration:$0.duration)},captions:captions.map{.init(start:$0.start,end:$0.end,text:$0.text,style:$0.style)},ratio:canvasRatio,color:canvasColor,fill:canvasFill,width:customCanvasWidth,height:customCanvasHeight,scale:captionStyle.scale,textColor:captionStyle.colorName,bold:captionStyle.bold,background:captionStyle.background,mute:mute,overlays:visualOverlays)
    }
    private func recoveryReferences(_ project: RecoveryProject) -> Set<URL> {
        var urls: Set<URL> = [project.source]
        urls.formUnion(project.clips.map(\.url)); urls.formUnion(project.media.map(\.url))
        urls.formUnion(project.voices.map(\.url)); urls.formUnion((project.overlays ?? []).map(\.url))
        return urls
    }
    // Do not retire a saved copy while another editor may be using it. Also
    // respect every readable project manifest; corruption makes cleanup fail closed.
    private func pruneRecoveryCopies(saved: RecoveryProject) {
        guard Self.active.count == 1, !recoveryCopies.isEmpty else { return }
        let fm = FileManager.default
        var protected = recoveryReferences(saved)
        protected.formUnion(session.referencedURLs)
        guard !ShelfVideoRecoveryCleanup.unused(owned: recoveryCopies, referenced: protected, folder: recoveryFolder).isEmpty else { return }
        // Older Beta builds share the recovery root but do not know about this policy.
        guard !NSWorkspace.shared.runningApplications.contains(where: { app in
            app.processIdentifier != ProcessInfo.processInfo.processIdentifier &&
            (app.bundleIdentifier?.lowercased().contains("dropshelf") == true || app.localizedName?.lowercased().contains("dropshelf") == true)
        }) else { return }
        let root = recoveryFolder.deletingLastPathComponent()
        guard let dirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return }
        for dir in dirs where dir.standardizedFileURL != recoveryFolder.standardizedFileURL {
            guard let values = try? dir.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return }
            guard values.isDirectory == true, values.isSymbolicLink != true else { continue }
            let manifest = dir.appendingPathComponent("Project.json")
            guard fm.fileExists(atPath: manifest.path) else { continue }
            guard let data = try? Data(contentsOf: manifest), let other = try? JSONDecoder().decode(RecoveryProject.self, from: data) else { return }
            protected.formUnion(recoveryReferences(other))
        }
        // Protect undo/redo and the live source, even if a recovered project
        // happens to reference a copy in this editor’s folder.
        protected.formUnion(session.referencedURLs)
        for url in ShelfVideoRecoveryCleanup.unused(owned: recoveryCopies, referenced: protected, folder: recoveryFolder) {
            do { try fm.removeItem(at: url); recoveryCopies.remove(url) } catch { /* retry on a later checkpoint */ }
        }
    }
    private func recoveryData(_ project:RecoveryProject) throws -> Data { let encoder=JSONEncoder();encoder.outputFormatting=[.sortedKeys];return try encoder.encode(project) }
    private func checkpoint(force:Bool=false) {
        guard ready,!busy,!loading,!voiceRecording,!session.clips.isEmpty,force || !playing else{return}
        do {
            let snapshot=recoverySnapshot(), fingerprint=try recoveryData(snapshot)
            guard fingerprint != lastRecovery else { if force { message="Project already saved." }; return }
            let folder=recoveryFolder;try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
            // Copy only temporary assets. Existing original media are referenced, never modified.
            let generated=preparedFiles.union(Set(voiceSegments.map(\.url)))
            var copies:[URL:URL]=[:]
            for url in Set(snapshot.clips.map(\.url)+snapshot.media.map(\.url)+snapshot.voices.map(\.url)+(snapshot.overlays ?? []).map(\.url)) where generated.contains(url) {
                guard workspace.owns(url) else { throw ShelfRecordingEditor.error("Generated project media is missing or outside its workspace.") }
                let dest=folder.appendingPathComponent(url.lastPathComponent)
                if !FileManager.default.fileExists(atPath:dest.path) {
                    let staging=folder.appendingPathComponent(UUID().uuidString+".partial")
                    do {try FileManager.default.copyItem(at:url,to:staging);try FileManager.default.moveItem(at:staging,to:dest);recoveryCopies.insert(dest)} catch {try? FileManager.default.removeItem(at:staging);throw error}
                }
                copies[url]=dest
            }
            func mapped(_ c:RecoveryClip)->RecoveryClip { .init(id:c.id,url:copies[c.url] ?? c.url,start:c.start,end:c.end,fps:c.fps) }
            let saved=RecoveryProject(source:snapshot.source,clips:snapshot.clips.map(mapped),media:snapshot.media.map(mapped),voices:snapshot.voices.map{.init(id:$0.id,url:copies[$0.url] ?? $0.url,start:$0.start,duration:$0.duration)},captions:snapshot.captions,ratio:snapshot.ratio,color:snapshot.color,fill:snapshot.fill,width:snapshot.width,height:snapshot.height,scale:snapshot.scale,textColor:snapshot.textColor,bold:snapshot.bold,background:snapshot.background,mute:snapshot.mute,overlays:snapshot.overlays?.map { item in var copy=item;copy.url=copies[item.url] ?? item.url;return copy })
            try ShelfWritableStorage.writePrivate(recoveryData(saved),to:folder.appendingPathComponent("Project.json"))
            lastRecovery=fingerprint;recoveryFailed=false
            pruneRecoveryCopies(saved: saved)
            if force {message="Project saved. Use Recover Project to reopen it."}
        } catch {recoveryFailed=true;message="Project recovery save failed: \(error.localizedDescription)"}
    }
    func saveProject(){checkpoint(force:true)}
    func recoverProject(){
        guard canSave else{return}
        let picker=NSOpenPanel();picker.allowedContentTypes=[.json];picker.allowsMultipleSelection=false;picker.directoryURL=recoveryFolder.deletingLastPathComponent();picker.message="Choose Project.json from a saved project for this original video."
        guard picker.runModal() == .OK,let url=picker.url else{return}
        let alert=NSAlert();alert.messageText="Replace the current edit with this saved project?";alert.addButton(withTitle:"Recover");alert.addButton(withTitle:"Cancel");guard alert.runModal() == .alertFirstButtonReturn else{return}
        checkpoint();pause();busy=true
        task=Task { [weak self] in
            guard let self else{return};var staged:[URL]=[];var accepted=false
            defer{if !accepted {for file in staged {try? FileManager.default.removeItem(at:file)}};self.busy=false;self.task=nil}
            do {
                let saved=try JSONDecoder().decode(RecoveryProject.self,from:Data(contentsOf:url))
                guard self.sourceKey(saved.source)==self.sourceKey(self.source),!saved.clips.isEmpty,saved.clips.count<=10000,Set(saved.clips.map(\.id)).count==saved.clips.count else{throw ShelfRecordingEditor.error("Open the original video for this project first.")}
                var durations:[URL:Double]=[:]
                for c in saved.clips+saved.media {
                    guard c.url.isFileURL,c.start>=0,c.end>c.start,c.fps.isFinite,c.fps>=1,c.fps<=240 else{throw ShelfRecordingEditor.error("Invalid saved clip.")}
                    if durations[c.url]==nil {let asset=AVURLAsset(url:c.url);guard try await asset.load(.isPlayable) else{throw ShelfRecordingEditor.error("Missing or unreadable project media.")};durations[c.url]=try await asset.load(.duration).seconds}
                    guard let duration=durations[c.url],duration.isFinite,ShelfClipSequence.seconds(c.end)<=duration+0.001 else{throw ShelfRecordingEditor.error("Saved clip exceeds source duration.")}
                }
                let clips=saved.clips.map{ShelfClipSequence.Clip(id:$0.id,url:$0.url,start:$0.start,end:$0.end,fps:$0.fps)}
                let parts=clips.map{ShelfRecordingEditor.Part(url:$0.url,start:ShelfClipSequence.seconds($0.start),duration:ShelfClipSequence.seconds($0.length))}
                _ = try await ShelfRecordingEditor.composition(parts)
                var restored:[VoiceSegment]=[]
                for v in saved.voices {
                    guard v.url.isFileURL,v.start.isFinite,v.duration.isFinite,v.start>=0,v.duration>0 else{throw ShelfRecordingEditor.error("Invalid saved voiceover.")}
                    let copy=self.workspace.output(v.url.pathExtension)
                    try FileManager.default.copyItem(at:v.url,to:copy);staged.append(copy)
                    restored.append(.init(id:v.id,url:copy,start:v.start,duration:v.duration))
                }
                try Task.checkCancellation()
                var next=ShelfClipSequence();next.initialize(clips[0]);if clips.count>1 {guard next.commit(clips) else{throw ShelfRecordingEditor.error("Invalid saved sequence.")}}
                self.retiredVoiceFiles += self.voiceSegments.map(\.url);self.voiceSegments=restored;accepted=true
                self.visualOverlays=(saved.overlays ?? []).filter{$0.url.isFileURL && FileManager.default.fileExists(atPath:$0.url.path) && $0.start.isFinite && $0.sourceStart.isFinite && $0.duration.isFinite && $0.start>=0 && $0.sourceStart>=0 && $0.duration>0 && (0...1).contains($0.x) && (0...1).contains($0.y) && (0.05...1).contains($0.scale) && (0...1).contains($0.opacity)}
                self.selectedOverlay=nil;self.session=next;self.media=saved.media.map{.init(id:$0.id,url:$0.url,start:$0.start,end:$0.end,fps:$0.fps)}
                self.captions=saved.captions.filter{$0.start.isFinite && $0.end.isFinite && $0.start>=0 && $0.end>$0.start}.map{.init(start:$0.start,end:$0.end,text:$0.text,style:$0.style)}
                self.canvasRatio=saved.ratio;self.canvasColor=saved.color;self.canvasFill=saved.fill;self.customCanvasWidth=saved.width;self.customCanvasHeight=saved.height
                self.captionStyle.scale=min(0.1,max(0.02,saved.scale));self.captionStyle.colorName=saved.textColor;self.captionStyle.bold=saved.bold;self.captionStyle.background=saved.background;self.mute=saved.mute
                self.selectedClip=nil;self.selectedVoice=nil;self.selectedCaptionStart=nil;self.rebuildPreview(at:0)
            } catch {self.message=error.localizedDescription}
        }
    }
    private var retiredVoiceFiles:[URL]=[]
    @discardableResult func updateCaption(original:Double?,text:String,start:Double,end:Double)->Bool{
        guard canSave,start.isFinite,end.isFinite,start>=0,end>start,end<=outputDuration+0.000001,!text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else{message="Choose valid caption text and times.";return false}
        guard !captions.contains(where:{$0.start != original && $0.start<end && start<$0.end}) else{message="Caption overlaps another caption.";return false}
        let priorStyle=captions.first(where:{$0.start==original})?.style
        if let original {captions.removeAll{$0.start==original}}
        captions.append(.init(start:start,end:min(end,outputDuration),text:text,style:priorStyle));captions.sort{$0.start<$1.start};chooseCaption(start);message="Caption saved.";return true
    }
    func moveVoice(_ id:UUID,to start:Double){
        guard canSave,start.isFinite,let i=voiceSegments.firstIndex(where:{$0.id==id}),start>=0,start<outputDuration else{return}
        let old=voiceSegments[i];let next=min(start,max(0,outputDuration-0.001));voiceSegments[i]=VoiceSegment(id:old.id,url:old.url,start:next,duration:old.duration);rebuildPreview(at:current)
    }
    @Published var voiceRecording=false
    @Published var voiceCountdownSeconds=3
    @Published private(set) var voiceCountdownRemaining=0
    @Published var voiceURL:URL?
    @Published private(set) var voiceSegments:[VoiceSegment]=[]
    struct VoiceSegment: Identifiable {var id=UUID();let url:URL;let start:Double;let duration:Double}
    private var voiceRecorder:AVAudioRecorder?
    private var voiceStart=0.0
    var liveVoiceStart:Double {voiceStart}
    var liveVoiceDuration:Double {voiceRecording ? min(max(0,outputDuration-voiceStart),max(0,current-voiceStart)) : 0}
    var hasAnnotations:Bool { !captions.isEmpty || !voiceSegments.isEmpty || voiceRecording }
    var canEdit:Bool {canSave}
    var activeCaption:String {captions.first(where:{$0.start <= current && current < $0.end})?.text ?? ""}
    @Published var progress:Double?=nil
    @Published var message="Opening video…"
    @Published var mute=false
    @Published var quality="Best available"
    @Published var silenceThreshold = -40.0
    @Published var silenceMinimum = 0.8
    var outputDuration:Double {session.duration}
    var canSave:Bool {ready && !busy && !loading && !voiceRecording && outputDuration>0}
    var canRemove:Bool {canEdit && selectedClip != nil && session.clips.count>1}
    @Published var silenceProposal: [ShelfClipSequence.Clip]? = nil
    @Published private(set) var analyzingSilence = false
    func cancelSilenceAnalysis() { if analyzingSilence { task?.cancel() } }
    var parts:[ShelfRecordingEditor.Part] {session.clips.map{.init(url:$0.url,start:ShelfClipSequence.seconds($0.start),duration:ShelfClipSequence.seconds($0.length))}}
    var fps:Double {session.index(at:current).map{session.clips[$0].fps} ?? session.clips.last?.fps ?? 30}
    var exportPreset:String {
        switch quality {
        case "Lossless (keyframes)":return Set(parts.map(\.url)).count>1 ? AVAssetExportPresetHighestQuality : AVAssetExportPresetPassthrough
        case "Fast":return AVAssetExportPresetMediumQuality
        case "720p":return AVAssetExportPreset1280x720
        case "1080p":return AVAssetExportPreset1920x1080
        default:return AVAssetExportPresetHighestQuality
        }
    }
    private init(_ url:URL,workspace:ShelfVideoWorkspace,completion:@escaping(URL)->Void){source=url;self.workspace=workspace;self.completion=completion;super.init()}
    static func supports(_ url: URL) -> Bool {
        guard ShelfReleasePolicy.videoEditor else { return false }
        let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType
        return type?.conforms(to: .movie) == true
    }
    static func open(_ url: URL, completion: @escaping (URL) -> Void) { open([url], completion: completion) }
    @Published private(set) var captionPanelRequest = UUID()
    private(set) var opensCaptions = false
    static func open(_ urls: [URL], captions: Bool = false, completion: @escaping (URL) -> Void) {
        guard ShelfReleasePolicy.videoEditor else { return }
        guard let url=urls.first(where:{supports($0)}) else{ShelfDataLocation.alert("Edit Video", "Select at least one video to establish the project canvas.");return}
        guard url.isFileURL, FileManager.default.isReadableFile(atPath: url.path) else {
            ShelfDataLocation.alert("Edit Video", "The video is missing or cannot be read."); return
        }
        if urls.count == 1, let existing = active.values.first(where: { $0.source.standardizedFileURL == url.standardizedFileURL }) {
            if captions { existing.captionPanelRequest = UUID() }; NSApp.activate(ignoringOtherApps: true); existing.panel?.makeKeyAndOrderFront(nil); return
        }
        let workspace: ShelfVideoWorkspace
        do { workspace = try ShelfVideoWorkspace() } catch { ShelfDataLocation.alert("Edit Video", "Cannot create temporary video workspace: \(error.localizedDescription)"); return }
        let editor = ShelfTrimWindow(url, workspace: workspace, completion: completion)
        editor.opensCaptions = captions
        var additional=urls;if let index=additional.firstIndex(of:url){additional.remove(at:index)};editor.initialURLs=additional
        let safe = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 900, height: 700)
        let size = NSSize(width: min(860, safe.width-32), height: min(750, safe.height-54))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Edit Video"; window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: min(560, size.width), height: min(500, size.height))
        editor.panel = window; active[editor.id] = editor; window.delegate = editor
        editor.keyMonitor=NSEvent.addLocalMonitorForEvents(matching:.keyDown){[weak editor] event in
            MainActor.assumeIsolated {
                guard let editor,let window=editor.panel,event.window === window,!(window.firstResponder is NSTextView),!editor.busy,!editor.voiceRecording else{return event}
                let mods=event.modifierFlags.intersection([.command,.shift,.option,.control])
                if mods.isEmpty {
                    switch event.keyCode {
                    case 51,117: editor.deleteSelection();return nil
                    case 49: editor.playPause();return nil
                    case 123: editor.step(-1);return nil
                    case 124: editor.step(1);return nil
                    default:break
                    }
                }else if mods == .command {
                    switch event.charactersIgnoringModifiers?.lowercased(){case "b":editor.split();return nil;case "d":editor.duplicate();return nil;case "z":editor.undoCut();return nil;default:break}
                }else if mods == [.command,.shift],event.charactersIgnoringModifiers?.lowercased()=="z"{editor.redoCut();return nil}
                return event
            }
        }
        window.contentViewController = NSHostingController(rootView: ShelfTrimView(editor: editor))
        window.setContentSize(size)
        window.center(); NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil)
        editor.task = Task { [weak editor] in guard let editor else { return }; await editor.load() }
    }
    private func load() async {
        do {
            let asset=AVURLAsset(url:source)
            let d=try await asset.load(.duration).seconds
            let tracks=try await asset.loadTracks(withMediaType:.video)
            guard try await asset.load(.isPlayable),d.isFinite,d>0,let track=tracks.first else {throw ShelfRecordingEditor.error("This video cannot be played.")}
            let fps=Double(try await track.load(.nominalFrameRate))
            guard !Task.isCancelled,panel != nil else{return}
            duration=d
            guard tracks.count==1 else{throw ShelfRecordingEditor.error("This editor requires a single video track.")}
            let size=try await track.load(.naturalSize), tr=try await track.load(.preferredTransform)
            geometry=CGRect(origin:.zero,size:size);transform=tr
            let clip=ShelfClipSequence.Clip(url:source,start:0,end:ShelfClipSequence.ticks(d),fps:fps)
            session.initialize(clip);media=[clip];importedOrigins[sourceKey(source)]=source
            if !initialURLs.isEmpty {
                let extra=await validatedClips(initialURLs)
                guard !Task.isCancelled,panel != nil else{return}
                if session.append(extra) { registerMedia(extra) }
                initialURLs=[]
            }
            timeObserver=player.addPeriodicTimeObserver(forInterval:CMTime(seconds:0.05,preferredTimescale:60000),queue:.main){[weak self] time in
                MainActor.assumeIsolated {
                    guard let self,self.ready,!self.loading,!self.seeking,!self.isScrubbing,self.playing else{return}
                    let actual=self.player.currentTime().seconds
                    guard actual.isFinite else{return}
                    let next=min(self.outputDuration,max(0,actual));if abs(next-self.current)>0.049 {self.current=next}
                }
            }
            endObserver=NotificationCenter.default.addObserver(forName:.AVPlayerItemDidPlayToEndTime,object:nil,queue:.main){[weak self] note in
                Task{@MainActor in guard let self,let item=note.object as? AVPlayerItem,item === self.player.currentItem else{return};self.playing=false;self.current=self.outputDuration;if self.voiceRecording {self.stopVoice()}}
            }
            recoveryTask=Task { [weak self] in
                while !Task.isCancelled {do{try await Task.sleep(for:.seconds(20))}catch{return};self?.checkpoint()}
            }
            rebuildPreview(at:0)
        } catch {if !Task.isCancelled {message=error.localizedDescription}}
    }
    private func rebuildPreview(at requested:Double) {
        silenceProposal=nil
        scrubTask?.cancel();scrubTask=nil;pendingScrub=nil;isScrubbing=false
        pause();if session.index(selectedClip)==nil {selectedClip=nil}else{selectedOverlay=nil};seekRevision=UUID();seeking=false
        revision=UUID();let token=revision
        previewTask?.cancel()
        player.currentItem?.cancelPendingSeeks()
        ready=false;loading = outputDuration>0;current=min(requested,outputDuration)
        let parts=self.parts
        guard !parts.isEmpty else {player.replaceCurrentItem(with:nil);loading=false;message="All footage removed. Undo Cut restores it.";return}
        message="Updating edited video…"
        previewTask=Task{[weak self] in
            defer { self?.previewOperations.removeValue(forKey: token) }
            do {
                let composition=try await ShelfRecordingEditor.composition(parts)
                if let self {for voice in self.voiceSegments where voice.start < composition.duration.seconds {try await Self.insertVoice(voice.url,at:voice.start,into:composition)}}
                try Task.checkCancellation()
                guard let self,self.revision==token,self.panel != nil else{return}
                let actual=composition.duration.seconds
                guard abs(actual-self.outputDuration)<max(0.01,1/self.fps) else{throw ShelfRecordingEditor.error("Preview duration differs from edit. Undo the last cut.")}
                let video = try await self.layeredComposition(composition,ratio:self.validCanvas ? self.effectiveCanvasRatio : "Original",color:self.canvasColor,fill:self.canvasFill)
                let audio = try await self.insertOverlayAudio(composition)
                let item=AVPlayerItem(asset:composition)
                item.videoComposition=video;item.audioMix=audio
                guard self.revision==token,self.panel != nil else{return}
                self.player.replaceCurrentItem(with:item);self.player.isMuted=self.mute
                self.ready=true;self.loading=false;self.seek(min(requested,self.outputDuration))
                self.message="Select a clip. Drag the ruler to seek."
                self.refreshThumbnails()

            } catch {
                guard let self,self.revision==token else{return};self.loading=false;self.ready=false;self.message=error.localizedDescription
            }
        }
        previewOperations[token] = previewTask
    }
    private func refreshThumbnails(){
        // Media cards only need one image. Timeline tiles request their own source times.
        guard thumbnailTask == nil else{return}
        thumbnailTask=Task{[weak self] in
            guard let self else{return}
            defer{self.thumbnailTask=nil}
            while !Task.isCancelled, let clip=self.media.first(where:{self.thumbnails[$0.url]==nil}) {
                let tick=clip.start+clip.length/2
                let image=await self.timelineThumbnails.frame(url:clip.url,tick:tick,fps:clip.fps)
                guard !Task.isCancelled else{return}
                self.thumbnails[clip.url]=[image]
            }
        }
    }
    func pause(){cancelClipSkim();seekRevision=UUID();seeking=false;player.pause();playing=false}
    func seek(_ t:Double,play:Bool=false){
        guard ready,!loading,t.isFinite else{return}
        pause();current=min(outputDuration,max(0,t));seeking=true
        let token=UUID();seekRevision=token
        player.currentItem?.cancelPendingSeeks()
        player.seek(to:CMTime(seconds:current,preferredTimescale:60000),toleranceBefore:.zero,toleranceAfter:.zero){[weak self] finished in
            Task{@MainActor in
                guard let self,self.seekRevision==token else{return};self.seeking=false
                if finished && play {self.player.play();self.playing=true}
            }
        }
    }
    func playPause(){guard canSave else{return};if playing{pause()}else{seek(current>=outputDuration-0.5/fps ? 0:current,play:true)}}
    func step(_ delta:Double){seek(current+delta/fps)}
    func chooseClip(_ id:UUID){guard session.index(id) != nil else{return};if selectedClip == id && selectedOverlay == nil && selectedVoice == nil && selectedCaptionStart == nil {return};selectedClip=id;selectedVoice=nil;selectedCaptionStart=nil;selectedOverlay=nil}
    func deleteActive(){guard canRemove,let id=selectedClip,let i=session.index(id) else{return};let t=ShelfClipSequence.seconds(session.starts[i]);if session.delete(id){selectedClip=nil;rebuildPreview(at:t)}}
    func trimClip(_ id:UUID,leading:Bool,to t:Double){guard canEdit else{return};if session.trim(id,leading:leading,to:t){rebuildPreview(at:current)}}
    func scrub(_ t:Double){
        guard ready,!loading,!voiceRecording,t.isFinite else{return}
        if !isScrubbing {pause();isScrubbing=true}
        let next=min(outputDuration,max(0,t));if abs(next-current)>0.0005 {current=next};pendingScrub=next
        guard scrubTask == nil else{return}
        scrubTask=Task{[weak self] in
            while !Task.isCancelled {
                guard let self,let target=self.pendingScrub else{break}
                self.pendingScrub=nil
                let tolerance=CMTime(seconds:0.12,preferredTimescale:60000)
                await self.player.seek(to:CMTime(seconds:target,preferredTimescale:60000),toleranceBefore:tolerance,toleranceAfter:tolerance)
                do{try await Task.sleep(for:.milliseconds(40))}catch{break}
            }
            if !Task.isCancelled {self?.scrubTask=nil}
        }
    }
    func finishScrub(_ t:Double){
        guard !voiceRecording else{return}
        scrubTask?.cancel();scrubTask=nil;pendingScrub=nil;isScrubbing=false;seek(t)
    }
    func reorder(_ offset:Int){guard canSave,let id=selectedClip,let i=session.index(id),session.clips.indices.contains(i+offset) else{return};move(id,to:session.clips[i+offset].id)}
    func move(_ id:UUID,to target:UUID){guard canEdit else{return};if session.move(id,to:target){selectedClip=id;rebuildPreview(at:current)}}
    func duplicate(){guard canEdit,let id=selectedClip else{return};if session.duplicate(id){rebuildPreview(at:current)}}
    func undoCut(){guard !busy,!loading,!voiceRecording else{return};if session.undo(){rebuildPreview(at:current)}}
    func redoCut(){guard !busy,!loading,!voiceRecording else{return};if session.redo(){rebuildPreview(at:current)}}
    func split(){
        guard canEdit,!isScrubbing else{return}
        let requested=current;pause()
        guard let i=session.index(at:requested) else{return}
        let clip=session.clips[i]
        let cut=session.localTick(i,requested)
        let t=ShelfClipSequence.seconds(session.starts[i]+cut-clip.start)
        if session.split(at:requested){selectedClip=session.clips[i+1].id;rebuildPreview(at:t)}
        else{message="Move the playhead at least one frame inside a clip to split."}
    }
    private func validatedClips(_ urls:[URL]) async -> [ShelfClipSequence.Clip] {
        var result:[ShelfClipSequence.Clip]=[], rejected:[String]=[]
        for url in urls {
            if Task.isCancelled {return []}
            do {
                let key=sourceKey(url)
                if let known=importedOrigins[key],let existing=media.first(where:{$0.url==known}) {
                    result.append(existing.slice(existing.start,existing.end));continue
                }
                if let existing=result.first(where:{$0.url==url || $0.url==importedOrigins[key]}) {
                    result.append(existing.slice(existing.start,existing.end));continue
                }
                let type=try? url.resourceValues(forKeys:[.contentTypeKey]).contentType
                if type?.conforms(to:.image)==true {
                    guard let geometry,let transform,transform == .identity else {throw ShelfRecordingEditor.error("Still images currently require an upright project video.")}
                    let rendered=try await Self.makeStillMovie(url,size:geometry.size,duration:imageDuration,out:workspace.output("mp4"))
                    preparedFiles.insert(rendered);mediaNames[rendered]=url.lastPathComponent;importedOrigins[key]=rendered
                    let length=try await AVURLAsset(url:rendered).load(.duration).seconds
                    result.append(.init(url:rendered,start:0,end:ShelfClipSequence.ticks(length),fps:30));continue
                }
                let asset=AVURLAsset(url:url),d=try await asset.load(.duration).seconds
                let tracks=try await asset.loadTracks(withMediaType:.video)
                guard try await asset.load(.isPlayable),d.isFinite,d>0,tracks.count==1,let track=tracks.first else {throw ShelfRecordingEditor.error("Unsupported video")}
                let size=try await track.load(.naturalSize),tr=try await track.load(.preferredTransform)
                let fps=Double(try await track.load(.nominalFrameRate))
                var actualURL=url, actualDuration=d, actualFPS=fps
                if geometry != CGRect(origin:.zero,size:size) || transform != tr {
                    guard let geometry,transform == .identity else {throw ShelfRecordingEditor.error("Mixed orientations require an upright first video in this version.")}
                    message="Preparing \(url.lastPathComponent) for the project canvas…"
                    actualURL=try await Self.normalizeMovie(asset:asset,track:track,size:size,transform:tr,canvas:geometry.size,out:workspace.output("mp4"))
                    preparedFiles.insert(actualURL);mediaNames[actualURL]=url.lastPathComponent
                    let normalized=AVURLAsset(url:actualURL)
                    actualDuration=try await normalized.load(.duration).seconds
                    guard let normalizedTrack=try await normalized.loadTracks(withMediaType:.video).first,try await normalizedTrack.load(.naturalSize)==geometry.size,try await normalizedTrack.load(.preferredTransform) == .identity else{throw ShelfRecordingEditor.error("Prepared video does not match project canvas.")}
                    actualFPS=Double(try await normalizedTrack.load(.nominalFrameRate))
                }
                importedOrigins[key]=actualURL
                result.append(.init(url:actualURL,start:0,end:ShelfClipSequence.ticks(actualDuration),fps:actualFPS))
            } catch { rejected.append(url.lastPathComponent + ": " + error.localizedDescription) }
        }
        if !rejected.isEmpty, !Task.isCancelled {ShelfDataLocation.alert("Some media files were skipped",rejected.joined(separator:"\n"))}
        return result
    }
    func importVideos(libraryOnly:Bool=false){
        if let importPicker {importPicker.makeKeyAndOrderFront(nil);return}
        guard canEdit else{message="Finish the current operation before importing more video.";return};pause()
        let picker=NSOpenPanel();picker.allowedContentTypes=[.movie,.image];picker.allowsMultipleSelection=true;picker.canChooseDirectories=false;picker.canChooseFiles=true
        importPicker=picker
        picker.begin { [weak self] response in
            Task { @MainActor in
                guard let self,let chooser=self.importPicker else{return}
                self.importPicker=nil
                guard response == .OK else{return}
                self.importURLs(chooser.urls,libraryOnly:libraryOnly)
            }
        }
    }
    func importURLs(_ urls:[URL],libraryOnly:Bool=false) {
        guard canEdit,!urls.isEmpty else{return};pause();busy=true;message="Checking imported media…"
        task=Task{[weak self] in
            guard let self else{return}
            defer{self.busy=false;self.task=nil}
            let imported=await self.validatedClips(urls)
            guard !Task.isCancelled,self.panel != nil else{return}
            if libraryOnly {self.registerMedia(imported);self.message=imported.isEmpty ? "No compatible media added.":"Media added to library.";return}
            let t=self.outputDuration
            if self.session.append(imported){self.registerMedia(imported);self.selectedClip=imported.first?.id;self.rebuildPreview(at:t)}
            else {self.message="No compatible media added."}
        }
    }
    // Import original files without overwriting them. Prepared files are session-owned.
    private static func normalizeMovie(asset:AVURLAsset,track:AVAssetTrack,size:CGSize,transform:CGAffineTransform,canvas:CGSize,out:URL) async throws -> URL {
        let bounds=CGRect(origin:.zero,size:size).applying(transform).standardized
        guard bounds.width>0,bounds.height>0,canvas.width>0,canvas.height>0 else{throw ShelfRecordingEditor.error("Invalid canvas dimensions.")}
        let factor=min(canvas.width/bounds.width,canvas.height/bounds.height)
        let placement=transform.concatenating(CGAffineTransform(translationX:-bounds.minX,y:-bounds.minY)).concatenating(CGAffineTransform(scaleX:factor,y:factor)).concatenating(CGAffineTransform(translationX:(canvas.width-bounds.width*factor)/2,y:(canvas.height-bounds.height*factor)/2))
        let layer=AVMutableVideoCompositionLayerInstruction(assetTrack:track);layer.setTransform(placement,at:.zero)
        let instruction=AVMutableVideoCompositionInstruction();instruction.timeRange=CMTimeRange(start:.zero,duration:try await asset.load(.duration));instruction.layerInstructions=[layer];instruction.backgroundColor=CGColor(gray:0,alpha:1)
        let video=AVMutableVideoComposition();video.renderSize=canvas;video.frameDuration=CMTime(value:1,timescale:30);video.instructions=[instruction]
        guard let export=AVAssetExportSession(asset:asset,presetName:AVAssetExportPresetHighestQuality) else{throw ShelfRecordingEditor.error("Cannot prepare imported video.")}
        export.videoComposition=video
        do {try await withTaskCancellationHandler(operation:{try await export.export(to:out,as:.mp4)},onCancel:{export.cancelExport()});try Task.checkCancellation();return out}
        catch {try? FileManager.default.removeItem(at:out);throw error}
    }
    private static func makeStillMovie(_ url:URL,size:CGSize,duration:Double,out:URL) async throws -> URL {
        guard let image=NSImage(contentsOf:url),let cg=image.cgImage(forProposedRect:nil,context:nil,hints:nil),size.width>=2,size.height>=2,size.width<=7680,size.height<=4320,Int(size.width)%2==0,Int(size.height)%2==0 else{throw ShelfRecordingEditor.error("Image or canvas cannot be encoded.")}
        let w=Int(size.width),h=Int(size.height),frames=max(1,Int((min(30,max(1,duration))*30).rounded()))
        let writer=try AVAssetWriter(outputURL:out,fileType:.mp4)
        let input=AVAssetWriterInput(mediaType:.video,outputSettings:[AVVideoCodecKey:AVVideoCodecType.h264,AVVideoWidthKey:w,AVVideoHeightKey:h]);input.expectsMediaDataInRealTime=false
        let adaptor=AVAssetWriterInputPixelBufferAdaptor(assetWriterInput:input,sourcePixelBufferAttributes:[kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32ARGB,kCVPixelBufferWidthKey as String:w,kCVPixelBufferHeightKey as String:h,kCVPixelBufferCGImageCompatibilityKey as String:true,kCVPixelBufferCGBitmapContextCompatibilityKey as String:true])
        do {
            guard writer.canAdd(input) else{throw ShelfRecordingEditor.error("Cannot encode image clip.")};writer.add(input)
            guard writer.startWriting() else{throw writer.error ?? ShelfRecordingEditor.error("Cannot start image clip.")};writer.startSession(atSourceTime:.zero)
            guard let pool=adaptor.pixelBufferPool else{throw ShelfRecordingEditor.error("No image buffer pool.")}
            var buffer:CVPixelBuffer?;guard CVPixelBufferPoolCreatePixelBuffer(nil,pool,&buffer)==kCVReturnSuccess,let buffer else{throw ShelfRecordingEditor.error("Cannot allocate image frame.")}
            CVPixelBufferLockBaseAddress(buffer,[])
            let context=CGContext(data:CVPixelBufferGetBaseAddress(buffer),width:w,height:h,bitsPerComponent:8,bytesPerRow:CVPixelBufferGetBytesPerRow(buffer),space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipFirst.rawValue)
            if let context {context.setFillColor(CGColor(gray:0,alpha:1));context.fill(CGRect(origin:.zero,size:size));let scale=min(size.width/CGFloat(cg.width),size.height/CGFloat(cg.height));let iw=CGFloat(cg.width)*scale,ih=CGFloat(cg.height)*scale;context.interpolationQuality = .high;context.draw(cg,in:CGRect(x:(size.width-iw)/2,y:(size.height-ih)/2,width:iw,height:ih))}
            CVPixelBufferUnlockBaseAddress(buffer,[])
            guard context != nil else{throw ShelfRecordingEditor.error("Cannot render image frame.")}
            for frame in 0..<frames {
                while !input.isReadyForMoreMediaData {try Task.checkCancellation();guard writer.status == .writing else{throw writer.error ?? ShelfRecordingEditor.error("Image encoding stopped.")};try await Task.sleep(for:.milliseconds(10))}
                try Task.checkCancellation()
                guard adaptor.append(buffer,withPresentationTime:CMTime(value:Int64(frame),timescale:30)) else{throw writer.error ?? ShelfRecordingEditor.error("Cannot append image frame.")}
            }
            input.markAsFinished();writer.endSession(atSourceTime:CMTime(value:Int64(frames),timescale:30));await writer.finishWriting()
            guard writer.status == .completed else{throw writer.error ?? ShelfRecordingEditor.error("Image encoding failed.")};try Task.checkCancellation();return out
        } catch {writer.cancelWriting();try? FileManager.default.removeItem(at:out);throw error}
    }
    func changeSpeed(_ factor: Double) {
        guard canEdit, [0.25,0.5,0.75,1.5,2.0,3.0].contains(factor), let index=session.index(selectedClip) else{return}
        let clip=session.clips[index], position=ShelfClipSequence.seconds(session.starts[index])
        let part=ShelfRecordingEditor.Part(url:clip.url,start:ShelfClipSequence.seconds(clip.start),duration:ShelfClipSequence.seconds(clip.length))
        pause();busy=true;message="Preparing speed-adjusted clip…"
        task=Task { [weak self] in
            guard let self else{return}
            let out=self.workspace.output("mp4")
            defer{self.busy=false;self.task=nil}
            do {
                let composition=try await ShelfRecordingEditor.composition([part])
                let duration=composition.duration
                let target=CMTime(seconds:duration.seconds/factor,preferredTimescale:60000)
                guard target.seconds>=1/240 else{throw ShelfRecordingEditor.error("Result is shorter than one frame.")}
                composition.scaleTimeRange(CMTimeRange(start:.zero,duration:duration),toDuration:target)
                guard let exporter=AVAssetExportSession(asset:composition,presetName:AVAssetExportPresetHighestQuality) else{throw ShelfRecordingEditor.error("Cannot prepare speed change.")}
                exporter.audioTimePitchAlgorithm = .spectral
                try await withTaskCancellationHandler(operation:{try await exporter.export(to:out,as:.mp4)},onCancel:{exporter.cancelExport()})
                try Task.checkCancellation()
                let asset=AVURLAsset(url:out), actual=try await asset.load(.duration).seconds
                guard actual.isFinite,actual>0,abs(actual-target.seconds)<max(0.1,2/clip.fps),let track=try await asset.loadTracks(withMediaType:.video).first else{throw ShelfRecordingEditor.error("Speed export has unexpected timing.")}
                let rate=Double(try await track.load(.nominalFrameRate))
                let replacement=ShelfClipSequence.Clip(id:clip.id,url:out,start:0,end:ShelfClipSequence.ticks(actual),fps:rate)
                var next=self.session.clips;next[index]=replacement
                guard self.session.commit(next) else{throw ShelfRecordingEditor.error("Could not replace clip.")}
                self.preparedFiles.insert(out);self.mediaNames[out]=self.mediaName(clip.url)+" (\(factor)×)";self.rebuildPreview(at:position)
            }catch{try? FileManager.default.removeItem(at:out);self.message=Task.isCancelled ? "Speed change cancelled.":error.localizedDescription}
        }
    }
    func synthesizeVoice(_ text:String,rate:Int) {
        let clean=text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard canSave,current<outputDuration,!clean.isEmpty,clean.count<=4000 else{message="Enter up to 4000 characters and move the playhead before the end.";return}
        let at=current;pause();busy=true;message="Generating narration…"
        task=Task{[weak self] in
            guard let self else{return}
            let out=self.workspace.output("aiff")
            defer{self.busy=false;self.task=nil}
            do {
                // Use the installed system voice; no shell interpretation or network request.
                try await Task.detached(priority:.userInitiated){
                    let process=Process();process.executableURL=URL(fileURLWithPath:"/usr/bin/say")
                    process.arguments=["-r",String(min(250,max(80,rate))),"-o",out.path,"--",clean]
                    try process.run();process.waitUntilExit()
                    guard process.terminationStatus==0 else{throw NSError(domain:"DropShelfSpeech",code:Int(process.terminationStatus),userInfo:[NSLocalizedDescriptionKey:"System speech synthesis failed."])}
                }.value
                try Task.checkCancellation()
                let length=try await AVURLAsset(url:out).load(.duration).seconds
                guard length.isFinite,length>0 else{throw ShelfRecordingEditor.error("No narration generated.")}
                self.voiceSegments.append(.init(url:out,start:at,duration:min(length,self.outputDuration-at)));self.mediaNames[out]="Generated narration";self.rebuildPreview(at:at)
            }catch{try? FileManager.default.removeItem(at:out);self.message=Task.isCancelled ? "Narration cancelled.":error.localizedDescription}
        }
    }
    func importAudio(){
        guard canSave else{return};pause();let picker=NSOpenPanel();picker.allowedContentTypes=[.audio];picker.allowsMultipleSelection=true
        guard picker.runModal() == .OK else{return};let urls=picker.urls,at=current
        busy=true;message="Importing audio…"
        task=Task{[weak self] in guard let self else{return};defer{self.busy=false;self.task=nil};var added=0;var errors:[String]=[]
            for url in urls {do {try Task.checkCancellation();let asset=AVURLAsset(url:url);let length=try await asset.load(.duration).seconds;guard length.isFinite,length>0,!(try await asset.loadTracks(withMediaType:.audio)).isEmpty,at<self.outputDuration else{throw ShelfRecordingEditor.error("No usable audio at this position.")}
                let copy=self.workspace.output(url.pathExtension);try FileManager.default.copyItem(at:url,to:copy);self.voiceSegments.append(.init(url:copy,start:at,duration:min(length,self.outputDuration-at)));self.mediaNames[copy]=url.lastPathComponent;added+=1
            }catch{errors.append(url.lastPathComponent+": "+error.localizedDescription)}}
            if added>0{self.rebuildPreview(at:at)};if !errors.isEmpty{ShelfDataLocation.alert("Audio import",errors.joined(separator:"\n"))}
        }
    }
    func importSubtitles(){
        guard canSave else{return};pause();let picker=NSOpenPanel();picker.allowedContentTypes=[UTType(filenameExtension:"srt") ?? .plainText];guard picker.runModal() == .OK,let url=picker.url else{return}
        do{let data=try String(contentsOf:url,encoding:.utf8);let parsed=try ShelfSRT.parse(data,duration:outputDuration);guard !parsed.isEmpty else{throw ShelfRecordingEditor.error("No subtitles within the project duration.")};guard captions.isEmpty else{throw ShelfRecordingEditor.error("Clear existing captions before importing an SRT file.")};captions=parsed.map{.init(start:$0.start,end:$0.end,text:$0.text)};message="Imported \(captions.count) subtitles."}catch{message=error.localizedDescription}
    }
    func appendMediaSelection(_ clips:[ShelfClipSequence.Clip]) {guard canEdit else{return};let t=outputDuration;let copies=clips.map{$0.slice($0.start,$0.end)};if session.append(copies){selectedClip=copies.first?.id;rebuildPreview(at:t)}}
    func appendMedia(_ clip:ShelfClipSequence.Clip){guard canEdit else{message="Finish the current operation before adding clips.";return};let t=outputDuration,c=clip.slice(clip.start,clip.end);if session.append([c]){selectedClip=c.id;rebuildPreview(at:t)}}
    func applySilence(){guard let proposal=silenceProposal,canEdit else{return};silenceProposal=nil;if session.commit(proposal){rebuildPreview(at:0)}}
    func analyzeSilence(){
        guard canEdit else{return};silenceProposal=nil;pause();busy=true;analyzingSilence=true;message="Analyzing audio…"
        let clips=session.clips, threshold=silenceThreshold,minimum=silenceMinimum
        task=Task{[weak self] in
            guard let self else{return};defer{self.busy=false;self.analyzingSilence=false;self.task=nil}
            do{
                var plans:[URL:ShelfRecordingEditor.Plan]=[:], kept:[ShelfClipSequence.Clip]=[]
                for (index,c) in clips.enumerated(){
                    try Task.checkCancellation()
                    self.message="Analyzing audio · \(index+1) of \(clips.count)"
                    if try await AVURLAsset(url:c.url).loadTracks(withMediaType:.audio).isEmpty {kept.append(c);continue}
                    if plans[c.url]==nil {plans[c.url]=try await ShelfRecordingEditor.analyze(c.url,threshold:threshold,minimum:minimum,allowEmpty:true)}
                    for part in plans[c.url]?.parts ?? []{
                        let a=max(c.start,ShelfClipSequence.ticks(part.start)),b=min(c.end,ShelfClipSequence.ticks(part.start+part.duration))
                        if b>a{kept.append(c.slice(a,b))}
                    }
                }
                try Task.checkCancellation()
                let remaining=ShelfClipSequence.seconds(kept.reduce(0){$0+$1.length})
                if kept.isEmpty { self.message="All selected footage is silent at this threshold. Lower sensitivity to keep footage." }
                else if remaining < self.outputDuration-0.001 {self.silenceProposal=kept;self.message=String(format:"Remove %.2f seconds of silence?",self.outputDuration-remaining)}else{self.message="No removable silence found; footage unchanged."}
            }catch{self.message=Task.isCancelled ? "Silence analysis cancelled. Timeline unchanged." : error.localizedDescription}
        }
    }
    func save() {
        guard canSave else { return }
        guard validCanvas else{message="Enter valid even canvas dimensions.";return}
        let url = source
        let parts = self.parts
        let requestedPreset = exportPreset, muted = mute, automatic = quality == "Best available"
        let expectedDuration = outputDuration
        let voices=voiceSegments.filter{$0.start < expectedDuration}.map{($0.url,$0.start)}, cues=captions.compactMap { c -> CaptureSpeech.Cue? in
            guard c.start < expectedDuration else{return nil};return .init(start:c.start,end:min(c.end,expectedDuration),text:c.text,style:c.style)
        }
        let style=captionStyle
        let ratio=effectiveCanvasRatio, background=canvasColor, fill=canvasFill
        pause(); busy = true; progress = 0; message = "Exporting video…"
        task = Task {
            var folder: URL?
            do {
                let root = try ShelfWritableStorage.newFolder("Output"); folder = root
                let dest = root.appendingPathComponent(url.deletingPathExtension().lastPathComponent + " (trimmed).mp4")
                var preset=requestedPreset
                if automatic {if Set(parts.map(\.url)).count>1 {preset=AVAssetExportPresetHighestQuality}else{preset=try await ShelfRecordingEditor.bestPreset(for:parts,muteAudio:muted)}}
                message=preset == AVAssetExportPresetPassthrough ? "Exporting without video re-encoding…" : "Exporting with selected quality…"
                if (!voices.isEmpty || parts.count>1 || parts.first?.start != 0 || abs(expectedDuration-duration)>0.0001) && preset == AVAssetExportPresetPassthrough {preset=AVAssetExportPresetHighestQuality}
                try await ShelfRecordingEditor.export(parts,to: dest,preset: preset,muteAudio: muted,voices:muted ? []:voices,progress: { [weak self] value in
                    Task { @MainActor in if self?.busy == true { self?.progress = value } }
                })
                let actualDuration = try await AVURLAsset(url:dest).load(.duration).seconds
                guard actualDuration.isFinite, actualDuration > 0 else { throw ShelfRecordingEditor.error("Export has no playable duration.") }
                // Encoders round at frame boundaries; do not claim success for a substantially different output.
                let sourceTracksForTiming = try await AVURLAsset(url:url).loadTracks(withMediaType:.video)
                let rate: Float
                if let track = sourceTracksForTiming.first {rate = try await track.load(.nominalFrameRate)} else {rate = 30}
                let tolerance = max(0.055,Double(parts.count)/(rate > 0 && rate.isFinite ? Double(rate):30)+0.025)
                guard abs(actualDuration-expectedDuration) <= tolerance else { throw ShelfRecordingEditor.error(String(format:"Export duration %.2fs differs from the requested %.2fs. Original preserved.",actualDuration,expectedDuration)) }
                if preset == AVAssetExportPresetHighestQuality || preset == AVAssetExportPresetPassthrough {
                    let sourceTracks = try await AVURLAsset(url:url).loadTracks(withMediaType:.video)
                    let resultTracks = try await AVURLAsset(url:dest).loadTracks(withMediaType:.video)
                    if let input = sourceTracks.first, let output = resultTracks.first {
                        let originalSize = try await input.load(.naturalSize)
                        let originalTransform = try await input.load(.preferredTransform)
                        let finalSize = try await output.load(.naturalSize)
                        let finalTransform = try await output.load(.preferredTransform)
                        let a = CGRect(origin:.zero,size:originalSize).applying(originalTransform).standardized.size
                        let b = CGRect(origin:.zero,size:finalSize).applying(finalTransform).standardized.size
                        guard b.width >= a.width-2, b.height >= a.height-2 else {throw ShelfRecordingEditor.error("High-quality export unexpectedly reduced resolution. Original preserved.")}
                    }
                }
                if ratio != "Original" || background != "Black" || fill || !visualOverlays.isEmpty {
                let canvasAsset=AVMutableComposition()
                let exportedAsset=AVURLAsset(url:dest)
                try await canvasAsset.insertTimeRange(CMTimeRange(start:.zero,duration:try await exportedAsset.load(.duration)),of:exportedAsset,at:.zero)
                if let originalTrack=try await exportedAsset.loadTracks(withMediaType:.video).first,let target=canvasAsset.tracks(withMediaType:.video).first as? AVMutableCompositionTrack {target.preferredTransform=try await originalTrack.load(.preferredTransform)}
                if let video=try await layeredComposition(canvasAsset,ratio:ratio,color:background,fill:fill) {
                    let canvasURL=root.appendingPathComponent("canvas-"+UUID().uuidString+".mp4")
                    let layerAudio = muted ? nil : try await insertOverlayAudio(canvasAsset)
                    guard let exporter=AVAssetExportSession(asset:canvasAsset,presetName:AVAssetExportPresetHighestQuality) else{throw ShelfRecordingEditor.error("Cannot export canvas.")}
                    exporter.videoComposition=video;exporter.audioMix=layerAudio
                    message="Rendering canvas…";progress=nil
                    try await withTaskCancellationHandler(operation:{try await exporter.export(to:canvasURL,as:.mp4)},onCancel:{exporter.cancelExport()})
                    try Task.checkCancellation()
                    let rendered=try await AVURLAsset(url:canvasURL).load(.duration).seconds
                    guard abs(rendered-expectedDuration)<=max(tolerance,0.08) else{throw ShelfRecordingEditor.error("Canvas export duration mismatch.")}
                    _ = try FileManager.default.replaceItemAt(dest,withItemAt:canvasURL)
                }
                }
                if !cues.isEmpty {
                    let srt=cues.sorted{$0.start<$1.start}.enumerated().map { i,c in "\(i+1)\n\(CaptureSpeech.stamp(c.start)) --> \(CaptureSpeech.stamp(c.end))\n\(c.text)\n" }.joined(separator:"\n")
                    try Data(srt.utf8).write(to:dest.deletingPathExtension().appendingPathExtension("srt"),options:.withoutOverwriting)
                    try await CaptureSpeech.exportEditorCaptions(cues,of:dest,style:style)
                }
                let final=cues.isEmpty ? dest : dest.deletingPathExtension().appendingPathExtension("captioned.mp4")
                try Task.checkCancellation()
                completion(final); busy = false; progress = nil; task = nil
                // Show the actual encoded output, not just the original with a trim overlay.
                Self.open(final, completion: completion); close()
            } catch {
                if let folder { try? FileManager.default.removeItem(at: folder) }
                busy = false; progress = nil; message = Task.isCancelled ? "Export cancelled. Original unchanged." : error.localizedDescription; task = nil
            }
        }
    }
    nonisolated static func insertVoice(_ url:URL,at start:Double,into composition:AVMutableComposition) async throws {
        let asset=AVURLAsset(url:url)
        guard let track=try await asset.loadTracks(withMediaType:.audio).first else{throw ShelfRecordingEditor.error("Voice recording has no audio.")}
        let range=try await track.load(.timeRange)
        let length=min(range.duration.seconds,composition.duration.seconds-start)
        guard length>0,let target=composition.addMutableTrack(withMediaType:.audio,preferredTrackID:kCMPersistentTrackID_Invalid) else{throw ShelfRecordingEditor.error("Voice recording is outside the timeline.")}
        try target.insertTimeRange(CMTimeRange(start:range.start,duration:CMTime(seconds:length,preferredTimescale:60000)),of:track,at:CMTime(seconds:start,preferredTimescale:60000))
    }
    private var recognitionTask:SFSpeechRecognitionTask?
    private var recognitionToken=UUID()
    private var recognitionAudio:URL?
    func generateSubtitles(){
        guard canSave,captions.isEmpty else{message="Remove existing captions before generating automatic subtitles.";return}
        pause();busy=true;message="Preparing audio for speech recognition…"
        let token=UUID();recognitionToken=token
        let parts=self.parts
        task=Task{[weak self] in
            guard let self else{return}
            do {
                let auth=await withCheckedContinuation{ (continuation:CheckedContinuation<SFSpeechRecognizerAuthorizationStatus,Never>) in SFSpeechRecognizer.requestAuthorization{continuation.resume(returning:$0)}}
                guard auth == .authorized else{throw ShelfRecordingEditor.error("Speech recognition permission is required.")}
                try Task.checkCancellation()
                guard let recognizer=SFSpeechRecognizer(),recognizer.isAvailable,recognizer.supportsOnDeviceRecognition else{throw ShelfRecordingEditor.error("On-device speech recognition is unavailable for the system language.")}
                let composition=try await ShelfRecordingEditor.composition(parts)
                guard !composition.tracks(withMediaType:.audio).isEmpty else{throw ShelfRecordingEditor.error("No audio track to transcribe.")}
                let audio=self.workspace.output("m4a")
                self.recognitionAudio=audio
                guard let exporter=AVAssetExportSession(asset:composition,presetName:AVAssetExportPresetAppleM4A) else{throw ShelfRecordingEditor.error("Cannot prepare audio for transcription.")}
                try await exporter.export(to:audio,as:.m4a)
                try Task.checkCancellation()
                let request=SFSpeechURLRecognitionRequest(url:audio);request.requiresOnDeviceRecognition=true;request.shouldReportPartialResults=false
                self.message="Generating subtitles locally…"
                self.recognitionTask=recognizer.recognitionTask(with:request){[weak self] result,error in
                    let failure=error?.localizedDescription
                    let final=result?.isFinal == true
                    let segments=result?.bestTranscription.segments.map{($0.timestamp,$0.duration,$0.substring)} ?? []
                    guard final || failure != nil else{return}
                    Task{@MainActor in
                        guard let self,self.recognitionToken==token else{return}
                        if let failure {self.finishRecognition(message:failure);return}
                        var cues:[CaptureSpeech.Cue]=[]
                        for (start,length,text) in segments where start<self.outputDuration {
                            let end=min(self.outputDuration,start+max(length,0.05))
                            if let last=cues.last,start-last.end<0.5,end-last.start<3.5,last.text.count+text.count<80 {cues[cues.count-1] = .init(start:last.start,end:max(last.end,end),text:last.text+" "+text)}
                            else if end>start {cues.append(.init(start:start,end:end,text:text))}
                        }
                        self.captions=cues;self.finishRecognition(message:cues.isEmpty ? "No speech detected.":"Subtitles generated. Select a caption to edit it.")
                    }
                }
                // Speech callbacks are not guaranteed to arrive; bound the operation.
                try await Task.sleep(for:.seconds(180))
                if self.recognitionToken==token {self.finishRecognition(message:"Speech recognition timed out.")}
            }catch{if self.recognitionToken==token {self.finishRecognition(message:Task.isCancelled ? "Subtitle generation cancelled.":error.localizedDescription)}}
        }
    }
    private func finishRecognition(message:String){
        recognitionToken=UUID();recognitionTask?.cancel();recognitionTask=nil;task?.cancel();task=nil
        if let url=recognitionAudio {try? FileManager.default.removeItem(at:url)};recognitionAudio=nil;busy=false;self.message=message
    }
    func addCaption(_ text:String,length:Double){
        guard canSave,!text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,length>0,current<outputDuration else{message="Move the playhead before the end and enter text.";return};pause()
        let end=min(outputDuration,current+length)
        guard !captions.contains(where:{$0.start<end && current<$0.end}) else{message="Caption overlaps an existing caption.";return}
        silenceProposal=nil;captions.append(.init(start:current,end:end,text:text));captions.sort{$0.start<$1.start};message="Caption added. Overlays stay at their project timestamps when video clips change."
    }
    func clearAnnotations(){
        guard canSave else{return};captions=[];selectedCaptionStart=nil;selectedVoice=nil
        let old=voiceSegments;voiceSegments=[];if !old.isEmpty {retiredVoiceFiles.append(contentsOf:old.map(\.url));rebuildPreview(at:current)}
    }
    func startVoice(){
        guard canSave,voiceURL==nil,current<outputDuration else{return};pause();busy=true
        task=Task{[weak self] in
            guard let self else{return};defer{self.busy=false;self.task=nil;self.voiceCountdownRemaining=0}
            let allowed=await AVCaptureDevice.requestAccess(for:.audio)
            guard allowed,!Task.isCancelled,self.panel != nil else{self.message="Microphone permission is required.";return}
            let url=self.workspace.output("m4a")
            do{
                let recorder=try AVAudioRecorder(url:url,settings:[AVFormatIDKey:kAudioFormatMPEG4AAC,AVSampleRateKey:44100,AVNumberOfChannelsKey:1,AVEncoderAudioQualityKey:AVAudioQuality.high.rawValue])
                self.silenceProposal=nil;self.voiceStart=self.current
                for remaining in stride(from:self.voiceCountdownSeconds,through:1,by:-1) where self.voiceCountdownSeconds>0 {
                    self.voiceCountdownRemaining=remaining
                    self.message="Voiceover starts in \(remaining)…"
                    try await Task.sleep(for:.seconds(1))
                }
                self.voiceCountdownRemaining=0
                try Task.checkCancellation()
                guard recorder.record(forDuration:self.outputDuration-self.current) else{throw ShelfRecordingEditor.error("Could not start recording.")}
                self.voiceRecorder=recorder;self.voiceURL=url;self.voiceRecording=true;self.message="Recording voiceover. Press Stop Voice to finish."
                self.player.play();self.playing=true
            }catch{try? FileManager.default.removeItem(at:url);self.message=Task.isCancelled ? "Voiceover cancelled." : error.localizedDescription}
        }
    }
    func cancelVoiceCountdown(){if voiceCountdownRemaining>0 {task?.cancel()}}
    func stopVoice(){
        guard voiceRecording else{return};let elapsed=voiceRecorder?.currentTime ?? 0;voiceRecorder?.stop();voiceRecorder=nil;voiceRecording=false;pause();if let url=voiceURL {let length=min(outputDuration-voiceStart,max(elapsed,(try? AVAudioPlayer(contentsOf:url).duration) ?? 0));if length>0.02 {voiceSegments.append(.init(url:url,start:voiceStart,duration:length))}else{try? FileManager.default.removeItem(at:url)}};voiceURL=nil;rebuildPreview(at:current)
    }
    func close(){if voiceRecording {stopVoice()};guard !busy else{task?.cancel();return};panel?.close()}
    func windowShouldClose(_ sender:NSWindow)->Bool{if voiceRecording {stopVoice()};if busy{task?.cancel();return false};return true}
    func windowDidBecomeKey(_ notification:Notification){hoverPreviewAllowed=true}
    func windowDidResignKey(_ notification:Notification){hoverPreviewAllowed=false;if let id=hoverClipID {endClipSkim(id)}}
    func windowDidMiniaturize(_ notification:Notification){hoverPreviewAllowed=false;if voiceRecording {stopVoice()} else {pause()};checkpoint()}
    func windowDidDeminiaturize(_ notification:Notification){hoverPreviewAllowed=panel?.isKeyWindow == true}
    func windowWillClose(_ notification:Notification){
        hoverPreviewAllowed=false;pause();checkpoint();recoveryTask?.cancel();recoveryTask=nil
        let preserve = recoveryFailed || (lastRecovery != (try? recoveryData(recoverySnapshot())) && (!preparedFiles.isEmpty || !voiceSegments.isEmpty))
        let pending = [task, thumbnailTask, scrubTask].compactMap { $0 } + Array(previewOperations.values)
        let thumbnailStore = timelineThumbnails
        let scratch = workspace
        if let picker = importPicker { importPicker = nil; picker.cancel(nil) }
        if let keyMonitor{NSEvent.removeMonitor(keyMonitor);self.keyMonitor=nil}
        recognitionTask?.cancel();recognitionToken=UUID();thumbnailTask?.cancel();scrubTask?.cancel();task?.cancel();previewTask?.cancel();revision=UUID();seekRevision=UUID();timelineThumbnails.close();let waveforms=waveformStore
        if let observer=timeObserver{player.removeTimeObserver(observer)};timeObserver=nil
        if let observer=endObserver{NotificationCenter.default.removeObserver(observer)};endObserver=nil
        pause();player.currentItem?.cancelPendingSeeks();player.replaceCurrentItem(with:nil);thumbnails.removeAll();panel?.contentViewController=nil;panel=nil;thumbnailTask=nil;scrubTask=nil;task=nil;previewTask=nil;recognitionTask=nil
        Task {
            for work in pending { work.cancel() }
            await waveforms.close()
            for work in pending { await work.value }
            await thumbnailStore.drain()
            scratch.finish(preserve: preserve)
        }
        let closingID=id;DispatchQueue.main.async{Self.active.removeValue(forKey:closingID)}
    }
}
/// Source-time thumbnail cache. Playback changes do not invalidate it.
@available(macOS 15.0, *)
@MainActor final class ShelfTimelineThumbnailStore {
    private let cache = NSCache<NSString, NSImage>()
    private var generators: [URL: AVAssetImageGenerator] = [:]
    private var active = Set<URL>()
    private var closed = false
    init() { refreshBudget() }
    private func refreshBudget() {
        let budget = ShelfCorePolicy.previewCacheMiB(physicalBytes: ProcessInfo.processInfo.physicalMemory, constrained: ShelfCorePolicy.energyConstrained, timeline: true)
        cache.totalCostLimit = budget * 1024 * 1024
        cache.countLimit = min(100, budget * 3)
    }
    func frame(url: URL, tick: Int64, fps: Double) async -> NSImage? {
        guard !closed, !Task.isCancelled else { return nil }
        refreshBudget()
        let key = "\(url.absoluteString)|\(tick)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        // At most two decoders; never concurrently request the same generator.
        while !closed && !Task.isCancelled && (active.count >= ShelfCorePolicy.previewConcurrency || active.contains(url)) {
            do { try await Task.sleep(for: .milliseconds(35)) } catch { return nil }
            if let hit = cache.object(forKey: key) { return hit }
        }
        guard !closed, !Task.isCancelled else { return nil }
        if let hit = cache.object(forKey: key) { return hit }
        active.insert(url)
        defer { active.remove(url) }
        let generator: AVAssetImageGenerator
        if let existing = generators[url] { generator = existing }
        else {
            if generators.count >= 3, let victim = generators.keys.first(where: { !active.contains($0) }) { generators.removeValue(forKey: victim)?.cancelAllCGImageGeneration() }
            generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 480, height: 280)
            generators[url] = generator
        }
        let tolerance = CMTime(seconds: min(0.08, 0.5 / max(1, fps)), preferredTimescale: 60000)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        let time = CMTime(value: tick, timescale: 60000)
        var decoded = try? await generator.image(at: time).image
        // Some variable-frame-rate sources have no sample inside a nominal-frame tolerance.
        if decoded == nil, !closed, !Task.isCancelled {
            let fallback = CMTime(seconds: 0.18, preferredTimescale: 60000)
            generator.requestedTimeToleranceBefore = fallback; generator.requestedTimeToleranceAfter = fallback
            decoded = try? await generator.image(at: time).image
        }
        guard let decoded, !closed, !Task.isCancelled else { return nil }
        let image = NSImage(cgImage: decoded, size: .zero)
        cache.setObject(image, forKey: key, cost: decoded.bytesPerRow * decoded.height)
        return Task.isCancelled ? nil : image
    }
    func drain() async {
        while !active.isEmpty { try? await Task.sleep(for: .milliseconds(50)) }
    }
    func close() {
        closed = true
        for generator in generators.values { generator.cancelAllCGImageGeneration() }
        generators.removeAll(); cache.removeAllObjects()
    }
}

@available(macOS 15.0, *)
private struct ShelfFilmstripTile: View {
    let url: URL
    let tick: Int64
    let fps: Double
    let width: CGFloat
    let height: CGFloat
    let store: ShelfTimelineThumbnailStore
    @State private var image: NSImage?
    @State private var loadedKey: String?
    private var key: String { "\(url.absoluteString)|\(tick)" }
    init(url: URL, tick: Int64, fps: Double, width: CGFloat, height: CGFloat, store: ShelfTimelineThumbnailStore) {
        self.url=url;self.tick=tick;self.fps=fps;self.width=width;self.height=height;self.store=store
    }
    var body: some View {
        ZStack {
            Color.black.opacity(0.85)
            if let image, loadedKey == key {
                // Never stretch the source frame to a different aspect ratio.
                Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
            } else { Color.secondary.opacity(0.16) }
        }
        .frame(width: width, height: height).clipped()
        .task(id: key, priority: .utility) {
            let request = key
            let frame = await store.frame(url: url, tick: tick, fps: fps)
            guard !Task.isCancelled, request == key else { return }
            loadedKey = request; image = frame
        }
    }
}

@available(macOS 15.0, *)
private struct ShelfFilmstrip: View, Equatable {
    let clip: ShelfClipSequence.Clip
    let width: CGFloat
    let height: CGFloat
    let store: ShelfTimelineThumbnailStore
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.clip == rhs.clip && lhs.width == rhs.width && lhs.height == rhs.height && lhs.store === rhs.store }
    var body: some View {
        let count = ShelfTimelineLayout.tileCount(width: Double(width))
        let tileWidth = width / CGFloat(count)
        LazyHStack(spacing: 0) {
            ForEach(0..<count, id: \.self) { i in
                let tick = ShelfTimelineLayout.sampleTick(clip: clip, index: i, count: count)
                ShelfFilmstripTile(url: clip.url, tick: tick, fps: clip.fps, width: tileWidth, height: height, store: store)
            }
        }.frame(width: width, height: height, alignment: .leading).clipped()
    }
}

/// Source audio is decoded once per URL, off the UI actor, into bounded peak bins.
@available(macOS 15.0, *)
actor ShelfWaveformStore {
    struct Peaks: Sendable { let duration: Double; let values: [Float] }
    private var cache: [URL: Peaks] = [:]
    private var pending: [URL: Task<Peaks?, Never>] = [:]
    private var order: [URL] = []
    private var unavailable: Set<URL> = []
    private var closed = false
    func peaks(_ url: URL) async -> Peaks? {
        guard !closed,!unavailable.contains(url) else{return nil}
        if let cached=cache[url] { return cached }
        if let task=pending[url] { return await task.value }
        while pending.count >= 1 {
            guard !closed,!Task.isCancelled else{return nil}
            if let cached=cache[url] { return cached }
            if unavailable.contains(url) {return nil}
            if let task=pending[url] {return await task.value}
            do {try await Task.sleep(for:.milliseconds(250))}catch{return nil}
        }
        guard !closed,!Task.isCancelled,!unavailable.contains(url) else{return nil}
        if let cached=cache[url] {return cached}
        if let task=pending[url] {return await task.value}
        let task=Task.detached(priority:.utility) { await Self.decode(url) }
        pending[url]=task
        let result=await task.value
        pending[url]=nil
        guard !closed else{return nil}
        if result == nil { if unavailable.count >= 128 {unavailable.removeAll()};unavailable.insert(url) }
        if let result {
            cache[url]=result; order.append(url)
            if order.count>24 { cache.removeValue(forKey:order.removeFirst()) }
        }
        return result
    }
    func close() async {
        closed=true;unavailable.removeAll()
        let work = Array(pending.values)
        for task in work { task.cancel() }
        for task in work { _ = await task.value }
        pending.removeAll(); cache.removeAll(); order.removeAll()
    }
    private static func decode(_ url:URL) async -> Peaks? {
        do {
            let asset=AVURLAsset(url:url)
            let duration=try await asset.load(.duration).seconds
            guard duration.isFinite,duration>0,let track=try await asset.loadTracks(withMediaType:.audio).first else{return nil}
            let reader=try AVAssetReader(asset:asset)
            let output=AVAssetReaderTrackOutput(track:track,outputSettings:[AVFormatIDKey:kAudioFormatLinearPCM, AVSampleRateKey:8000, AVNumberOfChannelsKey:1, AVLinearPCMBitDepthKey:16, AVLinearPCMIsFloatKey:false, AVLinearPCMIsBigEndianKey:false, AVLinearPCMIsNonInterleaved:false])
            guard reader.canAdd(output) else{return nil};reader.add(output)
            guard !Task.isCancelled, reader.startReading() else{return nil}
            defer { if reader.status == .reading { reader.cancelReading() } }
            let count=max(128,min(8192,Int(min(duration*40,8192))))
            var bins=[Float](repeating:0,count:count)
            var pcm=[Int16]()
            while let sample=output.copyNextSampleBuffer() {
                if Task.isCancelled {reader.cancelReading();return nil}
                guard let block=CMSampleBufferGetDataBuffer(sample) else{continue}
                let bytes=CMBlockBufferGetDataLength(block), n=bytes/2
                guard n>0 else{continue}
                if pcm.count < n { pcm = [Int16](repeating:0,count:n) }
                let status=pcm.withUnsafeMutableBytes { ptr in CMBlockBufferCopyDataBytes(block,atOffset:0,dataLength:n*2,destination:ptr.baseAddress!) }
                guard status==0 else{continue}
                let timestamp=CMSampleBufferGetPresentationTimeStamp(sample).seconds
                guard timestamp.isFinite else{continue}
                for i in 0..<n {
                    let position=(timestamp+Double(i)/8000)/duration
                    guard position>=0,position<1 else{continue}
                    let bin=min(count-1,Int(position*Double(count)))
                    bins[bin]=max(bins[bin],Float(abs(Int(pcm[i])))/32768)
                }
            }
            guard reader.status == .completed else{return nil}
            return Peaks(duration:duration,values:bins)
        }catch{return nil}
    }
}

@available(macOS 15.0, *)
private struct ShelfAudioWaveform: View {
    let url:URL
    let start:Double
    let duration:Double
    let store:ShelfWaveformStore
    @State private var peaks:ShelfWaveformStore.Peaks?
    var body:some View {
        Canvas { context,size in
            guard let peaks, duration>0, size.width>0 else{return}
            let count=max(1,min(400,Int(size.width/3)))
            var path=Path()
            for i in 0..<count {
                let a=max(0,min(peaks.values.count-1,Int((start+duration*Double(i)/Double(count))/peaks.duration*Double(peaks.values.count))))
                let b=max(a+1,min(peaks.values.count,Int((start+duration*Double(i+1)/Double(count))/peaks.duration*Double(peaks.values.count))))
                let peak=CGFloat(peaks.values[a..<b].max() ?? 0)
                let h=max(0.5,peak*size.height*0.48)
                let x=(CGFloat(i)+0.5)*size.width/CGFloat(count)
                path.move(to:CGPoint(x:x,y:size.height/2-h));path.addLine(to:CGPoint(x:x,y:size.height/2+h))
            }
            context.stroke(path,with:.color(.white.opacity(0.85)),lineWidth:1.25)
        }.background(.black.opacity(0.25)).task(id:url,priority:.utility){peaks=nil;let result=await store.peaks(url);if !Task.isCancelled{peaks=result}}
        .accessibilityLabel("Audio waveform")
    }
}

@available(macOS 15.0, *)
private final class ShelfPlayerSurface: NSView {
    let videoLayer = AVPlayerLayer()
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.masksToBounds = true
        layer?.addSublayer(videoLayer)
    }
    required init?(coder: NSCoder) { return nil }
    override func layout() {
        super.layout()
        guard videoLayer.frame != bounds else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        videoLayer.frame = bounds
        CATransaction.commit()
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@available(macOS 15.0, *)
private struct ShelfNativeVideoPreview: NSViewRepresentable {
    let player: AVPlayer
    let fill: Bool
    var passive: Bool = false
    func makeNSView(context: Context) -> ShelfPlayerSurface {
        let view = ShelfPlayerSurface(frame: .zero)
        view.videoLayer.player = player
        view.videoLayer.videoGravity = fill ? .resizeAspectFill : .resizeAspect
        return view
    }
    func updateNSView(_ view: ShelfPlayerSurface, context: Context) {
        if view.videoLayer.player !== player { view.videoLayer.player = player }
        let gravity: AVLayerVideoGravity = fill ? .resizeAspectFill : .resizeAspect
        if view.videoLayer.videoGravity != gravity { view.videoLayer.videoGravity = gravity }
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ShelfPlayerSurface, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 480, height: proposal.height ?? 150)
    }
    static func dismantleNSView(_ view: ShelfPlayerSurface, coordinator: ()) { view.videoLayer.player = nil }
}

@available(macOS 15.0, *)
private struct ShelfTimelineTrimEdge: View {
    let selected: Bool
    let height: CGFloat
    let onSelect: () -> Void
    let onDrag: (CGFloat) -> Void
    let onEnd: (CGFloat) -> Void
    @State private var hovering = false
    var body: some View {
        let visible = selected || hovering
        RoundedRectangle(cornerRadius:2).fill(visible ? Color.yellow:Color.white.opacity(0.001))
            .frame(width:12,height:height)
            .overlay { Capsule().fill(.black.opacity(visible ? 0.65:0)).frame(width:2,height:20).allowsHitTesting(false) }
            .contentShape(Rectangle())
            .help("Drag to trim this edge")
            .onContinuousHover { phase in switch phase {case .active: hovering=true;NSCursor.resizeLeftRight.set();case .ended: hovering=false;NSCursor.arrow.set()} }
            .onDisappear { if hovering { NSCursor.arrow.set() } }
            .onTapGesture(perform:onSelect)
            .highPriorityGesture(DragGesture(minimumDistance:1,coordinateSpace:.global).onChanged{onDrag($0.translation.width)}.onEnded{onEnd($0.translation.width)})
    }
}

private struct ShelfTimelineButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 13, weight: .medium))
            .frame(minWidth: 24, minHeight: 22).padding(.horizontal, 4).padding(.vertical, 2)
            .foregroundStyle(Color.primary.opacity(enabled ? 1 : 0.32))
            .background(Color.primary.opacity(enabled ? (configuration.isPressed ? 0.16 : 0.07) : 0.035), in: RoundedRectangle(cornerRadius: 7)).contentShape(Rectangle())
    }
}

@available(macOS 15.0, *)
private struct ShelfTrimView:View {
    @ObservedObject var editor:ShelfTrimWindow
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("videoEditorShowWaveforms") private var showWaveforms=false
    @State private var zoom:Double=1
    @State private var zoomBaseDuration:Double?
    @State private var captionText=""
    @State private var captionLength=3.0
    @State private var showCaption=false
    @State private var originalCaption:Double?=nil
    @State private var captionStart=0.0
    @State private var captionEnd=0.0
    @State private var sidebarTab="Media"
    @AppStorage("videoEditorPanelWidth") private var panelWidth:Double=250
    @AppStorage("videoEditorPanelOnRight") private var panelOnRight=false
    @State private var resizeOrigin:Double?
    @State private var livePanelWidth:Double?
    @State private var dividerHover=false
    @State private var timelineDividerHover=false
    @State private var timelineResizeOrigin:Double?
    @AppStorage("videoEditorTrackHeight") private var savedTrackHeight:Double=82
    @State private var liveTrackHeight:Double?
    private var trackHeight:Double {min(150,max(50,liveTrackHeight ?? savedTrackHeight))}
    @State private var animationSide="In"
    private let toolColors:[String:Color] = ["Media":.blue,"Import":.cyan,"Text":.orange,"Subtitles":.green,"Audio":.teal,"Voiceover":.purple,"Speed":.pink,"Animations":.indigo,"Canvas":.mint,"Layers":.teal,"Elements":.orange,"Transform":.blue]
    @State private var selectedMedia=Set<UUID>()
    @State private var selectionAnchor:UUID?
    @State private var hoverMedia:UUID?
    @State private var hoverPlayer:AVPlayer?
    @State private var mediaSearch=""
    @State private var previewFill=false
    @State private var narrationText=""
    @State private var narrationRate=175
    @State private var speedFactor=1.5
    @State private var entrance="None"
    @State private var exitAnimation="None"
    @State private var animationDuration=0.5
    private var visibleMedia:[ShelfClipSequence.Clip] {editor.media.filter{mediaSearch.isEmpty || editor.mediaName($0.url).localizedCaseInsensitiveContains(mediaSearch)}}
    private func selectMedia(_ id:UUID){
        let mods=NSEvent.modifierFlags
        selectedMedia=ShelfMediaSelection.select(id,ordered:visibleMedia.map(\.id),selected:selectedMedia,anchor:selectionAnchor,extend:mods.contains(.shift),toggle:mods.contains(.command))
        if !mods.contains(.shift) {selectionAnchor=id}
    }
    private func editCaption(_ cue:CaptureSpeech.Cue?=nil){
        editor.pause();originalCaption=cue?.start;captionText=cue?.text ?? "";captionStart=cue?.start ?? min(editor.current,max(0,editor.outputDuration-1));captionEnd=cue?.end ?? min(editor.outputDuration,captionStart+3);showCaption=true;if sidebarTab != "Text" {sidebarTab="Subtitles"};showMedia=true
    }
    @State private var showMedia=true
    @State private var trimPreview:Double?=nil
    @State private var draggedID:UUID?=nil
    private var d:Double {max(0.000001,editor.outputDuration)}
    var body: some View {
        editorContent
            .onAppear { if editor.opensCaptions { sidebarTab = "Subtitles"; showMedia = true } }
            .onChange(of: editor.captionPanelRequest) { _ in sidebarTab = "Subtitles"; showMedia = true }
    }
    private var editorContent: some View {
        VStack(spacing:0){
            HStack(spacing:10){
                Label("Video Editor",systemImage:"film").font(.headline)
                Spacer();Menu {Button("Save Project"){editor.saveProject()};Button("Recover Project…"){editor.recoverProject()}} label:{Label("Project",systemImage:"folder.badge.gearshape")}.menuStyle(.borderlessButton).fixedSize(horizontal:true,vertical:false).disabled(!editor.canSave).help("Project save and recovery");Button("Import Media",systemImage:"plus"){editor.importVideos(libraryOnly:true)}.disabled(!editor.canEdit)
                Button{editor.undoCut()}label:{Image(systemName:"arrow.uturn.backward")}.help("Undo (⌘Z)").keyboardShortcut("z",modifiers:.command).disabled(!editor.session.canUndo || !editor.canEdit)
                Button{editor.redoCut()}label:{Image(systemName:"arrow.uturn.forward")}.help("Redo (⇧⌘Z)").keyboardShortcut("z",modifiers:[.command,.shift]).disabled(!editor.session.canRedo || !editor.canEdit)
                Button("Export",systemImage:"square.and.arrow.up"){editor.save()}.buttonStyle(ShelfGlassButton(prominent: true)).disabled(!editor.canSave)
            }.padding(12)
            Divider()
            HStack(alignment:.top,spacing:5){
                if !panelOnRight {toolSidebar; if showMedia {contextPanel; panelDivider}}
                VStack(spacing:8){
                    ZStack {
                        Color.black
                        ShelfNativeVideoPreview(player:editor.player, fill:previewFill)
                        if editor.ready && !editor.activeCaption.isEmpty {
                            VStack {Spacer();Text(editor.activeCaption).font(.system(size:editor.activeCaptionStyle.previewSize,weight:editor.activeCaptionStyle.bold ? .bold:.medium)).foregroundStyle(Color(nsColor:editor.activeCaptionStyle.foreground)).padding(8).background(Color.black.opacity(editor.activeCaptionStyle.background ? 0.82:0),in:RoundedRectangle(cornerRadius:8)).padding(.bottom,16)}.allowsHitTesting(false)
                        }
                        if editor.loading {
                            Color.black.opacity(0.28)
                            HStack(spacing:8){ProgressView().controlSize(.small).tint(.white);Text("Updating preview…").font(.caption).foregroundStyle(.white)}.padding(12).background(.black.opacity(0.72),in:RoundedRectangle(cornerRadius:8))
                        } else if !editor.ready {
                            Color.black;Text(editor.message).foregroundStyle(.white).padding()
                        }
                    }.frame(maxWidth:.infinity,maxHeight:.infinity).clipShape(RoundedRectangle(cornerRadius:10))
                    HStack{Button{editor.step(-1)}label:{Image(systemName:"backward.frame")}.keyboardShortcut(.leftArrow,modifiers:[]);Button{editor.playPause()}label:{Image(systemName:editor.playing ? "pause.fill":"play.fill")}.keyboardShortcut(.space,modifiers:[]);Button{editor.step(1)}label:{Image(systemName:"forward.frame")}.keyboardShortcut(.rightArrow,modifiers:[]);Text("\(time(editor.current)) / \(time(editor.outputDuration))").monospacedDigit();Spacer();Button{previewFill.toggle()}label:{Label(previewFill ? "Fill" : "Fit",systemImage:previewFill ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left")}.help(previewFill ? "Switch to Fit (show entire canvas)" : "Switch to Fill (crop preview edges)")}.buttonStyle(ShelfTimelineButtonStyle()).disabled(!editor.canSave)
                }
                if panelOnRight {if showMedia {panelDivider;contextPanel};toolSidebar}
            }.padding(8).frame(minHeight:130,maxHeight:.infinity)
            if editor.hasAnnotations && !editor.voiceRecording {HStack{Text("Overlays remain at their project timestamps.").font(.caption).foregroundStyle(.secondary);Spacer();Button("Clear overlays",role:.destructive){let alert=NSAlert();alert.messageText="Remove all subtitles and voiceovers?";alert.addButton(withTitle:"Remove");alert.addButton(withTitle:"Cancel");if alert.runModal() == .alertFirstButtonReturn {editor.clearAnnotations()}}.disabled(!editor.canSave)}.padding(.horizontal,12)}
            timelineDivider.padding(.horizontal,12)
            timeline.padding(12).background(ShelfSettingsPalette.card(colorScheme),in:RoundedRectangle(cornerRadius:14)).padding(.horizontal,12)
            footer.padding(12)
        }.frame(minWidth:560,minHeight:480).background(ShelfSettingsPalette.content(colorScheme))
    }
    private var toolSidebar:some View {
        VStack(alignment:.leading,spacing:4) {
            ScrollView { VStack(alignment:.leading,spacing:4) {
            ForEach(["Media","Import","Text","Subtitles","Audio","Voiceover","Speed","Animations","Canvas","Layers","Elements","Transform"],id:\.self){tab in
                Button {sidebarTab=tab;showMedia=true} label: {
                    Label { Text(tab).lineLimit(1).minimumScaleFactor(0.8) } icon: { Image(systemName: ["Media":"folder","Import":"plus.circle","Text":"textformat","Subtitles":"captions.bubble","Audio":"waveform","Voiceover":"mic","Speed":"speedometer","Animations":"sparkles","Canvas":"aspectratio","Layers":"square.on.square","Elements":"square.on.circle","Transform":"crop"][tab] ?? "folder").foregroundStyle(sidebarTab==tab && showMedia ? Color.white : (toolColors[tab] ?? .accentColor)) }
                        .font(.system(size:12,weight:sidebarTab==tab ? .semibold:.regular)).frame(maxWidth:.infinity,alignment:.leading).padding(.horizontal,6).padding(.vertical,5)
                        .foregroundStyle(sidebarTab==tab && showMedia ? Color.white:Color.primary)
                        .background(sidebarTab==tab && showMedia ? Color.accentColor:Color.clear,in:RoundedRectangle(cornerRadius:7)).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            }}
            Spacer(minLength:0)
            HStack(spacing:2){Button{panelOnRight.toggle()}label:{Image(systemName:panelOnRight ? "arrow.left":"arrow.right")}.help("Move panel");Button{showMedia.toggle()}label:{Image(systemName:"sidebar.left")}.help("Toggle panel");Button{panelWidth=250;livePanelWidth=nil}label:{Image(systemName:"arrow.counterclockwise")}.help("Reset panel width")}.buttonStyle(ShelfTimelineButtonStyle())
        }.padding(6).frame(width:144).background(ShelfSettingsPalette.card(colorScheme),in:RoundedRectangle(cornerRadius:10))
    }
    private var contextPanel:some View {
        Group {if sidebarTab=="Media" || sidebarTab=="Import" {mediaPanel}else if sidebarTab=="Voiceover" {voicePanel}else if sidebarTab=="Audio" {audioPanel}else if sidebarTab=="Speed" {speedPanel}else if sidebarTab=="Animations" {animationPanel}else if sidebarTab=="Canvas" {canvasPanel}else if sidebarTab=="Layers" {layerPanel}else if sidebarTab=="Elements" {elementsPanel}else if sidebarTab=="Transform" {transformPanel}else{captionPanel}}.frame(width:CGFloat(min(440,max(180,livePanelWidth ?? panelWidth))))
    }
    private var panelDivider:some View {
        ZStack { Color.clear; Capsule().fill(dividerHover ? Color.accentColor : Color.secondary.opacity(0.35)).frame(width:3,height:44) }
            .frame(width:10).frame(maxHeight:.infinity).contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {case .active: dividerHover=true;NSCursor.resizeLeftRight.set();case .ended: dividerHover=false;NSCursor.arrow.set()}
            }
            .gesture(DragGesture(minimumDistance:1,coordinateSpace:.global).onChanged { v in
                if resizeOrigin==nil {resizeOrigin=panelWidth}
                livePanelWidth=min(440,max(180,(resizeOrigin ?? panelWidth)+Double(v.translation.width)*(panelOnRight ? -1:1)))
            }.onEnded { _ in panelWidth=livePanelWidth ?? panelWidth;livePanelWidth=nil;resizeOrigin=nil })
            .onTapGesture(count:2){panelWidth=250;livePanelWidth=nil;resizeOrigin=nil}
            .help("Drag to resize panel; double-click to reset")
    }
    private var timelineDivider:some View {
        ZStack { Color.clear; Capsule().fill(timelineDividerHover ? Color.accentColor : Color.secondary.opacity(0.35)).frame(width:48,height:3) }
            .frame(height:12).contentShape(Rectangle())
            .onContinuousHover { phase in switch phase {case .active: timelineDividerHover=true;NSCursor.resizeUpDown.set();case .ended: timelineDividerHover=false;NSCursor.arrow.set()} }
            .gesture(DragGesture(minimumDistance:1,coordinateSpace:.global).onChanged { v in
                if timelineResizeOrigin==nil {timelineResizeOrigin=trackHeight}
                liveTrackHeight=min(150,max(50,(timelineResizeOrigin ?? 82)-Double(v.translation.height)))
            }.onEnded{_ in savedTrackHeight=trackHeight;liveTrackHeight=nil;timelineResizeOrigin=nil})
            .onTapGesture(count:2){savedTrackHeight=82;liveTrackHeight=nil}.help("Drag to change timeline height")
    }
    private func time(_ s:Double)->String{let t=Int((max(0,s)*100).rounded());return String(format:"%d:%02d.%02d",t/6000,t/100%60,t%100)}
    private var animationPanel:some View {
        ScrollView {VStack(alignment:.leading,spacing:12){
            Text("Clip animations").font(.headline)
            Text("Click an effect to render it on the selected clip, or drag it onto a clip. Undo removes the last rendered effect.").font(.caption).foregroundStyle(.secondary)
            Button("Select clip at playhead",systemImage:"scope"){if let i=editor.session.index(at:editor.current){editor.chooseClip(editor.session.clips[i].id)}}.buttonStyle(ShelfSmallButton()).disabled(!editor.canEdit)
            Picker("Direction",selection:$animationSide){Text("In").tag("In");Text("Out").tag("Out")}.pickerStyle(.segmented)
            LazyVGrid(columns:[GridItem(.adaptive(minimum:80),spacing:8)],spacing:8){
                ForEach(["None","Fade","Blur","Zoom In","Zoom Out","Slide Fade","Soft Reveal","Circle"],id:\.self){name in
                    ShelfEffectTile(name:name,selected:(animationSide=="In" ? entrance:exitAnimation)==name,exit:animationSide=="Out") {
                        if animationSide=="In" {entrance=name}else{exitAnimation=name}
                        guard name != "None" else{return}
                        if editor.selectedClip == nil,let i=editor.session.index(at:editor.current){editor.chooseClip(editor.session.clips[i].id)}
                        applyDroppedEffect(name, side:animationSide)
                    }.draggable("dropshelf:effect:\(animationSide):\(name)")
                }
            }
            Text("In: \(entrance) · Out: \(exitAnimation)").font(.caption).foregroundStyle(.secondary)
            Picker("Duration",selection:$animationDuration){ForEach([0.25,0.5,1.0,2.0],id:\.self){Text("\($0,specifier: "%.2g") sec").tag($0)}}
            Text("Choose duration before applying. Effects are rendered once per click; use Undo before replacing an effect.").font(.caption).foregroundStyle(.secondary)
            Divider();Text("Clip transition").font(.headline)
            Button("Cross dissolve with next clip",systemImage:"square.on.square.dashed"){editor.dissolveNext(seconds:animationDuration)}.buttonStyle(ShelfEditorAccentButton(tint:.indigo)).disabled(!editor.canDissolve).draggable("dropshelf:transition:cross")
            Button("Dip to black with next clip",systemImage:"circle.lefthalf.filled"){editor.dissolveNext(seconds:animationDuration,dipToBlack:true)}.buttonStyle(ShelfEditorAccentButton(tint:.indigo)).disabled(!editor.canDissolve).draggable("dropshelf:transition:dip")
            if !editor.canDissolve {Text("Select a clip with another clip immediately after it to enable transitions.").font(.caption).foregroundStyle(.secondary)}
            Text("Cross dissolve combines two adjacent clips and shortens the sequence by the overlap. Undo restores both clips. Overlays stay at their project times.").font(.caption).foregroundStyle(.secondary)
            Text("Renders a temporary clip. Undo restores the previous clip. Effects are limited to upright video.").font(.caption).foregroundStyle(.secondary)
        }.padding(12).frame(maxWidth:.infinity,alignment:.leading)}.background(ShelfSettingsPalette.card(colorScheme),in:RoundedRectangle(cornerRadius:12))
    }
    private var canvasPanel:some View {
        ScrollView {VStack(alignment:.leading,spacing:12){
            Text("Canvas").font(.headline)
            Picker("Aspect ratio",selection:$editor.canvasRatio){ForEach(["Original","16:9","9:16","1:1","4:3","Custom"],id:\.self){Text($0).tag($0)}}
            if editor.canvasRatio == "Custom" {
                TextField("Width (px)",value:$editor.customCanvasWidth,format:.number.grouping(.never))
                TextField("Height (px)",value:$editor.customCanvasHeight,format:.number.grouping(.never))
                Text("Use even dimensions, up to 3840 pixels per side and 8.3 megapixels.").font(.caption).foregroundStyle(.secondary)
            }
            Text("Background").font(.subheadline)
            LazyVGrid(columns:[GridItem(.adaptive(minimum:24),spacing:8)],spacing:8){ForEach(["Black","White","Gray","Blue","Red","Green","Purple","Orange"],id:\.self){name in
                Button {editor.canvasColor=name} label:{Circle().fill(Color(nsColor:ShelfTrimWindow.canvasBackground(name))).frame(width:20,height:20).overlay{Circle().strokeBorder(editor.canvasColor==name ? Color.accentColor:Color.secondary.opacity(0.4),lineWidth:editor.canvasColor==name ? 3:1)}}.buttonStyle(.plain).help(name).accessibilityLabel(name)
            }}.frame(maxWidth:.infinity,alignment:.leading)
            Toggle("Fill canvas (crop edges)",isOn:$editor.canvasFill)
            Button("Update preview"){previewFill=false;editor.applyCanvas()}.buttonStyle(ShelfGlassButton(prominent: true)).disabled(!editor.canEdit)
            Text("Canvas settings apply to export. Non-original ratios are rendered at up to 2160 pixels high, 30 FPS.").font(.caption).foregroundStyle(.secondary)
        }.padding(12).frame(maxWidth:.infinity,alignment:.leading)}.background(ShelfSettingsPalette.card(colorScheme),in:RoundedRectangle(cornerRadius:12))
    }
    private var layerPanel:some View {
        ScrollView {VStack(alignment:.leading,spacing:10){
            Label("Visual layers",systemImage:"square.on.square").font(.headline)
            Text("Import layer media, then add it at the playhead. Layer audio is muted by default; adjust it in Layer properties. Images use the project still-image duration.").font(.caption).foregroundStyle(.secondary)
            Button("Import layer media",systemImage:"plus"){editor.importVideos(libraryOnly:true)}.disabled(!editor.canEdit)
            Menu("Add media overlay") {ForEach(editor.media){clip in Button(editor.mediaName(clip.url)){editor.addVisualOverlay(clip)}}}.disabled(!editor.canEdit || editor.current>=d || editor.media.isEmpty)
            ForEach(editor.visualOverlays){item in
                Button {editor.chooseOverlay(item.id)} label:{HStack{Image(systemName:"square.on.square");Text(editor.mediaName(item.url)).lineLimit(1);Spacer();Text(time(item.start)).font(.caption2)}}.buttonStyle(ShelfEditorAccentButton(tint:editor.selectedOverlay==item.id ? .blue:.gray))
            }
            if editor.selectedOverlay != nil {HStack{Button("Forward",systemImage:"arrow.up"){editor.reorderVisualOverlay(1)};Button("Backward",systemImage:"arrow.down"){editor.reorderVisualOverlay(-1)}}.buttonStyle(ShelfSmallButton()).disabled(!editor.canEdit)}
            if let item=editor.visualOverlays.first(where:{$0.id==editor.selectedOverlay}) {ShelfVisualOverlayInspector(item:item,maxDuration:d,onApply:{editor.updateVisualOverlay($0)},onRemove:{editor.removeVisualOverlay()}).id(item.id)}
        }.padding(12).frame(maxWidth:.infinity,alignment:.leading)}.background(ShelfSettingsPalette.card(colorScheme),in:RoundedRectangle(cornerRadius:12))
    }
    private var elementsPanel:some View {
        ScrollView { VStack(alignment:.leading,spacing:12) {
            Text("Elements").font(.headline)
            Text("Add a timed symbol or emoji at the playhead. Edit its timing and style in Text.").font(.caption).foregroundStyle(.secondary)
            ForEach(["Shapes","Emoji"],id:\.self){ group in
                Text(group).font(.subheadline.weight(.semibold))
                LazyVGrid(columns:[GridItem(.adaptive(minimum:48))],spacing:8){
                    ForEach(group=="Shapes" ? ["■","●","▲","◆","★","➜","✓","✦"] : ["😀","😂","❤️","👍","🔥","🎉","✨","📌"],id:\.self){glyph in
                        Button {editor.addElement(glyph)} label:{Text(glyph).font(.system(size:28)).frame(maxWidth:.infinity).frame(height:48).background(Color.primary.opacity(0.07),in:RoundedRectangle(cornerRadius:8))}.buttonStyle(.plain).disabled(!editor.canSave || editor.current>=d)
                    }
                }
            }
            Picker("Duration",selection:$editor.imageDuration){ForEach([3.0,5.0,10.0],id:\.self){Text("\($0, specifier: "%.0f") sec").tag($0)}}
            Text("Elements use the caption renderer; overlapping text is not supported yet.").font(.caption2).foregroundStyle(.secondary)
        }.padding(12).frame(maxWidth:.infinity,alignment:.leading)}.background(ShelfSettingsPalette.card(colorScheme),in:RoundedRectangle(cornerRadius:12))
    }
    private var transformPanel:some View {
        ScrollView {VStack(alignment:.leading,spacing:12){
            Text("Transform selected clip").font(.headline)
            Text("Transforms keep the existing canvas size and create an undoable rendered clip.").font(.caption).foregroundStyle(.secondary)
            LazyVGrid(columns:[GridItem(.adaptive(minimum:84))],spacing:8){
                ForEach(["Rotate Left","Rotate Right","Flip Horizontal","Flip Vertical","Crop In"],id:\.self){name in
                    Button {editor.animateClip(entrance:"None",exit:"None",seconds:0.5,staticTransform:name)} label:{VStack(spacing:5){Image(systemName:["Rotate Left":"rotate.left","Rotate Right":"rotate.right","Flip Horizontal":"arrow.left.and.right","Flip Vertical":"arrow.up.and.down","Crop In":"crop"][name] ?? "crop");Text(name).font(.caption).lineLimit(1).minimumScaleFactor(0.65)}.frame(maxWidth:.infinity).padding(6)}.buttonStyle(ShelfTimelineButtonStyle()).disabled(!editor.canEdit || editor.selectedClip==nil)
                }
            }
        }.padding(12).frame(maxWidth:.infinity,alignment:.leading)}.background(ShelfSettingsPalette.card(colorScheme),in:RoundedRectangle(cornerRadius:12))
    }
    private var speedPanel:some View {
        ScrollView {VStack(alignment:.leading,spacing:12){
            Text("Clip speed").font(.headline)
            Text("Select a clip, then choose a playback speed. The original file remains unchanged.").font(.caption).foregroundStyle(.secondary)
            Picker("Speed",selection:$speedFactor){ForEach([0.25,0.5,0.75,1.5,2.0,3.0],id:\.self){Text("\($0, specifier: "%.2g")×").tag($0)}}
            Button("Apply speed"){editor.changeSpeed(speedFactor)}.buttonStyle(ShelfGlassButton(prominent: true)).disabled(!editor.canEdit || editor.selectedClip==nil)
            Text("Creates a new prepared clip. Undo restores the previous clip. Captions and voiceovers keep their project times.").font(.caption).foregroundStyle(.secondary)
        }.padding(12).frame(maxWidth:.infinity,alignment:.leading)}.background(ShelfSettingsPalette.card(colorScheme),in:RoundedRectangle(cornerRadius:12))
    }
    private var captionPanel:some View {
        ScrollView { VStack(alignment:.leading,spacing:10){
            HStack{Text(sidebarTab=="Text" ? "Text":"Subtitles").font(.headline);Spacer();Button{editCaption()}label:{Image(systemName:"plus")}.disabled(!editor.canSave)}
            if sidebarTab=="Subtitles" {Button("Generate subtitles",systemImage:"waveform") {editor.generateSubtitles()}.disabled(!editor.canSave || !editor.captions.isEmpty);Button("Import SRT",systemImage:"doc.text"){editor.importSubtitles()}.disabled(!editor.canSave)}
            Button(sidebarTab=="Text" ? "Add text":"Add manual subtitle"){editCaption()}.disabled(!editor.canSave)
            VStack(alignment:.leading,spacing:8){
                ForEach(editor.captions,id:\.start){c in Button{editor.chooseCaption(c.start);editCaption(c)}label:{VStack(alignment:.leading){Text(c.text).lineLimit(2);Text("\(time(c.start)) – \(time(c.end))").font(.caption2).foregroundStyle(.secondary)}.frame(maxWidth:.infinity,alignment:.leading).padding(6)}.buttonStyle(.plain)}
                if showCaption {
                    TextField("Caption text",text:$captionText)
                    HStack{Text("Start");TextField("Seconds",value:$captionStart,format:.number.precision(.fractionLength(2)))}
                    HStack{Text("End");TextField("Seconds",value:$captionEnd,format:.number.precision(.fractionLength(2)))}
                    HStack{Button("Save"){if editor.updateCaption(original:originalCaption,text:captionText,start:captionStart,end:captionEnd){originalCaption=captionStart;showCaption=false}}.buttonStyle(ShelfGlassButton(prominent: true));Button("Cancel"){showCaption=false}.buttonStyle(ShelfGlassButton())}
                }
                Divider();Text(editor.selectedCaptionStart == nil ? "Default style" : "Selected item style").font(.headline)
                LazyVGrid(columns:[GridItem(.flexible(minimum:0)),GridItem(.flexible(minimum:0))],spacing:8){
                    ForEach(["Title","Regular","Highlight","Minimal"],id:\.self){name in
                        Button {editor.editingCaptionStyle.scale = name=="Title" ? 0.06 : 0.045;editor.editingCaptionStyle.bold = name=="Title" || name=="Highlight";editor.editingCaptionStyle.colorName = name=="Highlight" ? "Yellow":"White";editor.editingCaptionStyle.background = name=="Regular" || name=="Highlight"} label:{VStack(spacing:6){Text("Aa").font(.system(size: name=="Title" ? 24:19,weight:name=="Title" || name=="Highlight" ? .bold:.regular)).foregroundStyle(name=="Highlight" ? Color.yellow:Color.white).frame(maxWidth:.infinity).padding(.vertical,10).background(name=="Regular" || name=="Highlight" ? Color.black.opacity(0.75):Color.indigo.opacity(0.45),in:RoundedRectangle(cornerRadius:6));Text(name).font(.caption).lineLimit(1)}.padding(6).frame(maxWidth:.infinity).background(Color.secondary.opacity(0.10),in:RoundedRectangle(cornerRadius:8))}.buttonStyle(.plain)
                    }
                }
                Text("Size").font(.caption).foregroundStyle(.secondary)
                Picker("Size",selection:$editor.editingCaptionStyle.scale){Text("S").tag(0.035);Text("M").tag(0.045);Text("L").tag(0.06)}.labelsHidden().pickerStyle(.segmented)
                HStack { Text("Color"); Spacer(); ForEach(["White","Yellow","Black"],id:\.self){name in Button{editor.editingCaptionStyle.colorName=name}label:{Circle().fill(name=="White" ? Color.white:name=="Yellow" ? Color.yellow:Color.black).frame(width:22,height:22).overlay{Circle().strokeBorder(editor.editingCaptionStyle.colorName==name ? Color.accentColor:Color.secondary,lineWidth:2)}}.buttonStyle(.plain).help(name).accessibilityLabel(name)} }
                Toggle("Bold",isOn:$editor.editingCaptionStyle.bold);Toggle("Background",isOn:$editor.editingCaptionStyle.background)
                Button("Delete selected caption",role:.destructive){editor.deleteSelection();showCaption=false}.disabled(editor.selectedCaptionStart==nil || !editor.canSave)
            }
        }.padding(12).frame(maxWidth:.infinity,alignment:.leading) }.background(ShelfSettingsPalette.card(colorScheme),in:RoundedRectangle(cornerRadius:12))
    }
    private var voicePanel:some View {
        ScrollView { VStack(alignment:.leading,spacing:10){
            Text("Voiceover").font(.headline)
            Picker("Prepare",selection:$editor.voiceCountdownSeconds){Text("Off").tag(0);Text("3 sec").tag(3);Text("5 sec").tag(5)}.disabled(editor.voiceRecording || editor.busy)
            if editor.voiceCountdownRemaining>0 {Text("Starts in \(editor.voiceCountdownRemaining)");Button("Cancel"){editor.cancelVoiceCountdown()}}
            Button(editor.voiceRecording ? "Stop recording":"Record voice",systemImage:editor.voiceRecording ? "stop.fill":"mic"){if editor.voiceRecording {editor.stopVoice()}else{editor.startVoice()}}.buttonStyle(ShelfGlassButton(prominent: true, tint: editor.voiceRecording ? .red : .accentColor)).disabled(!editor.voiceRecording && !editor.canSave)
            if editor.voiceRecording {Label(time(editor.liveVoiceDuration),systemImage:"record.circle.fill").monospacedDigit().foregroundStyle(Color.red)}
            Divider();Text("Text to speech").font(.headline)
            TextEditor(text:$narrationText).frame(minHeight:65,maxHeight:110).overlay{RoundedRectangle(cornerRadius:6).strokeBorder(Color.secondary.opacity(0.25)).allowsHitTesting(false)}
            Stepper("Rate: \(narrationRate) words/min",value:$narrationRate,in:80...250,step:10)
            Button("Generate narration",systemImage:"waveform"){editor.synthesizeVoice(narrationText,rate:narrationRate)}.disabled(!editor.canSave || narrationText.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
            Text("Uses the macOS default voice. Narration starts at the playhead.").font(.caption2).foregroundStyle(.secondary)
            VStack(alignment:.leading){ForEach(editor.voiceSegments){v in Button{editor.chooseVoice(v.id)}label:{VStack(alignment:.leading){Text("Voiceover");Text("\(time(v.start)) · \(time(v.duration))").font(.caption2)}}.buttonStyle(.plain)}}
            if let id=editor.selectedVoice {Button("Move to playhead"){editor.moveVoice(id,to:editor.current)}.disabled(!editor.canSave || editor.current>=d);Button("Delete voiceover",role:.destructive){editor.deleteSelection()}.disabled(!editor.canSave)}
        }.padding(12).frame(maxWidth:.infinity,alignment:.leading) }.background(ShelfSettingsPalette.card(colorScheme),in:RoundedRectangle(cornerRadius:12))
    }
    private var audioPanel:some View {
        ScrollView {VStack(alignment:.leading,spacing:12){
            Text("Audio").font(.headline)
            Button("Import audio",systemImage:"plus"){editor.importAudio()}.buttonStyle(ShelfSmallButton()).disabled(!editor.canSave)
            Toggle("Mute export and preview",isOn:$editor.mute).onChange(of:editor.mute){_,value in editor.player.isMuted=value}
            Divider();Text("Silence detection").font(.headline)
            Picker("Threshold",selection:$editor.silenceThreshold){ForEach([-50.0,-45,-40,-35,-30],id:\.self){Text("\(Int($0)) dBFS").tag($0)}}.disabled(!editor.canEdit).onChange(of:editor.silenceThreshold){_,_ in editor.silenceProposal=nil}
            Picker("Minimum duration",selection:$editor.silenceMinimum){ForEach([0.2,0.4,0.8,1.2,2.0],id:\.self){Text(String(format:"%.1f s",$0)).tag($0)}}.disabled(!editor.canEdit).onChange(of:editor.silenceMinimum){_,_ in editor.silenceProposal=nil}
            HStack {
                if editor.analyzingSilence {
                    ProgressView().controlSize(.small)
                    Text("Analyzing…").font(.caption)
                    Spacer(minLength: 0)
                    Button("Cancel"){editor.cancelSilenceAnalysis()}.buttonStyle(ShelfSmallButton())
                } else {
                    Button("Detect Silence",systemImage:"waveform.badge.magnifyingglass"){editor.analyzeSilence()}.buttonStyle(ShelfEditorAccentButton(tint:.teal)).disabled(!editor.canEdit)
                    Spacer(minLength: 0)
                    ShelfSettingsInfo(message: "Review the proposed removal before applying. Sources without audio are retained.")
                }
            }
            if editor.silenceProposal != nil {Button("Apply removal"){editor.applySilence()}.disabled(!editor.canEdit);Button("Cancel proposal"){editor.silenceProposal=nil}}
        }.padding(10).frame(maxWidth:.infinity,alignment:.leading)}.background(ShelfSettingsPalette.card(colorScheme),in:RoundedRectangle(cornerRadius:12))
    }
    private var mediaPanel:some View {
        VStack(alignment:.leading,spacing:10){
            HStack{Text(sidebarTab=="Import" ? "Import media":"Media").font(.headline);Spacer();Button{editor.importVideos(libraryOnly:true)}label:{Image(systemName:"plus")}.buttonStyle(ShelfSmallButton()).disabled(!editor.canEdit)}
            if sidebarTab=="Import" {Button{editor.importVideos(libraryOnly:true)}label:{VStack(spacing:8){Image(systemName:"square.and.arrow.down").font(.title);Text("Choose videos or images");Text("Select multiple files or drop them here").font(.caption).foregroundStyle(.secondary)}.frame(maxWidth:.infinity).padding(.vertical,8).background(Color.secondary.opacity(0.1),in:RoundedRectangle(cornerRadius:10))}.buttonStyle(.plain).disabled(!editor.canEdit)}
            TextField("Search media",text:$mediaSearch).textFieldStyle(.roundedBorder)
            if sidebarTab=="Import" {Picker("Image duration",selection:$editor.imageDuration){Text("3 sec").tag(3.0);Text("5 sec").tag(5.0);Text("10 sec").tag(10.0)}}
            ScrollView {LazyVGrid(columns:[GridItem(.adaptive(minimum:116),spacing:8)],spacing:10){ForEach(visibleMedia){c in
                VStack(alignment:.leading,spacing:4){
                    ZStack(alignment:.bottomTrailing){
                        if hoverMedia==c.id,let player=hoverPlayer {ShelfNativeVideoPreview(player:player,fill:true,passive:true).frame(height:64).frame(maxWidth:.infinity).clipped().allowsHitTesting(false)}else if let image=editor.thumbnails[c.url]?.compactMap({$0}).first {Image(nsImage:image).resizable().scaledToFill().frame(height:64).frame(maxWidth:.infinity).clipped()}else{Rectangle().fill(Color.secondary.opacity(0.12)).frame(height:64).overlay{Image(systemName:"film")}}
                        Text(time(ShelfClipSequence.seconds(c.length))).font(.caption2).padding(3).foregroundStyle(.white).background(.black.opacity(0.7))
                    }.clipShape(RoundedRectangle(cornerRadius:6)).contentShape(Rectangle()).onTapGesture{selectMedia(c.id)}.draggable("dropshelf:media:\(c.id.uuidString)")
                    Text(editor.mediaName(c.url)).font(.caption2).lineLimit(1).help(editor.mediaName(c.url))
                    HStack(spacing:3){Button{if !selectedMedia.insert(c.id).inserted{selectedMedia.remove(c.id)};selectionAnchor=c.id}label:{Image(systemName:selectedMedia.contains(c.id) ? "checkmark.circle.fill":"circle")}.buttonStyle(.plain).help("Toggle media selection");Spacer(minLength:0);Button{editor.addVisualOverlay(c);sidebarTab="Layers"}label:{Image(systemName:"square.on.square")}.help("Add as overlay at playhead").buttonStyle(ShelfSmallButton()).disabled(!editor.canEdit || editor.current>=d);Button{editor.appendMedia(c)}label:{Image(systemName:"plus")}.help("Add to timeline").buttonStyle(ShelfSmallButton()).disabled(!editor.canEdit)}
                }.padding(5).background(selectedMedia.contains(c.id) ? Color.accentColor.opacity(0.18):Color.secondary.opacity(0.06),in:RoundedRectangle(cornerRadius:8))
                .overlay{RoundedRectangle(cornerRadius:8).strokeBorder(selectedMedia.contains(c.id) ? Color.accentColor:(hoverMedia==c.id ? Color.cyan.opacity(0.7):Color.clear),lineWidth:1).allowsHitTesting(false)}
                .contentShape(Rectangle())
                .onHover{inside in if inside {hoverMedia=c.id}else if hoverMedia==c.id {hoverMedia=nil;hoverPlayer?.pause();hoverPlayer=nil}}
                .task(id:hoverMedia==c.id && !editor.playing && !editor.busy && editor.hoverPreviewAllowed){
                    guard hoverMedia==c.id,!editor.playing,!editor.busy,editor.hoverPreviewAllowed else{return}
                    do{try await Task.sleep(for:.milliseconds(450))}catch{return}
                    guard !Task.isCancelled,hoverMedia==c.id,!editor.playing,!editor.busy,editor.hoverPreviewAllowed else{return}
                    let item=AVPlayerItem(url:c.url), player=AVPlayer(playerItem:item)
                    let start=CMTime(seconds:ShelfClipSequence.seconds(c.start),preferredTimescale:60000), end=CMTime(seconds:ShelfClipSequence.seconds(c.end),preferredTimescale:60000)
                    item.forwardPlaybackEndTime=end;player.isMuted=true
                    defer{player.pause();player.currentItem?.cancelPendingSeeks();player.replaceCurrentItem(with:nil);if hoverPlayer === player {hoverPlayer=nil}}
                    hoverPlayer=player; await player.seek(to:start); guard !Task.isCancelled, hoverMedia == c.id else { return }; player.play()
                    let deadline=Date().addingTimeInterval(ProcessInfo.processInfo.isLowPowerModeEnabled ? 4 : 8)
                    while !Task.isCancelled && hoverMedia==c.id && !editor.playing && !editor.busy && editor.hoverPreviewAllowed && Date()<deadline {
                        do{try await Task.sleep(for:.milliseconds(250))}catch{return}
                        if player.currentTime()>=end || (player.rate==0 && item.status == .readyToPlay) { await player.seek(to:start); guard !Task.isCancelled, hoverMedia == c.id else { return }; player.play() }
                        if item.status == .failed {return}
                    }
                }
                .contextMenu{Button("Add to timeline"){editor.appendMedia(c)}.disabled(!editor.canEdit);Button("Add as overlay"){editor.addVisualOverlay(c);sidebarTab="Layers"}.disabled(!editor.canEdit || editor.current>=d);Button("Select"){selectMedia(c.id)}}
            }}}
            Button("Add selected (\(selectedMedia.count))"){editor.appendMediaSelection(editor.media.filter{selectedMedia.contains($0.id)})}.buttonStyle(ShelfSmallButton()).disabled(selectedMedia.isEmpty || !editor.canEdit)
            HStack{Button("Select all"){selectedMedia=Set(visibleMedia.map(\.id));selectionAnchor=visibleMedia.first?.id}.disabled(visibleMedia.isEmpty);Button("Clear"){selectedMedia=[];selectionAnchor=nil}.disabled(selectedMedia.isEmpty)}.buttonStyle(ShelfSmallButton())
            Text("⌘-click to toggle · Shift-click for a range").font(.caption2).foregroundStyle(.secondary)
        }.padding(10).frame(maxHeight:.infinity,alignment:.topLeading).background(ShelfSettingsPalette.card(colorScheme),in:RoundedRectangle(cornerRadius:12))
        .onDisappear {
            hoverMedia = nil
            hoverPlayer?.pause(); hoverPlayer?.currentItem?.cancelPendingSeeks()
            hoverPlayer?.replaceCurrentItem(with: nil); hoverPlayer = nil
        }
        .dropDestination(for:URL.self){urls,_ in guard editor.canEdit else{return false};editor.importURLs(urls.filter{$0.isFileURL},libraryOnly:true);return true}
    }
    private func applyDroppedEffect(_ name:String,side:String) {
        guard editor.canEdit,editor.selectedClip != nil,["Fade","Blur","Zoom In","Zoom Out","Slide Fade","Soft Reveal","Circle"].contains(name) else{return}
        editor.animateClip(entrance:side=="In" ? name:"None",exit:side=="Out" ? name:"None",seconds:animationDuration)
    }
    private func handleClipDrop(_ values:[String], target:UUID)->Bool {
        guard editor.canEdit,let value=values.first else{return false}
        let parts=value.split(separator:":").map(String.init)
        guard parts.count>=3,parts[0]=="dropshelf" else{return false}
        switch parts[1] {
        case "clip":
            guard let id=UUID(uuidString:parts[2]),id != target,editor.session.index(id) != nil else{return false};editor.move(id,to:target);return true
        case "media":
            guard let id=UUID(uuidString:parts[2]),let clip=editor.media.first(where:{$0.id==id}) else{return false};editor.appendMedia(clip);return true
        case "effect":
            guard parts.count==4,["In","Out"].contains(parts[2]),["Fade","Blur","Zoom In","Zoom Out","Slide Fade","Soft Reveal","Circle"].contains(parts[3]) else{return false};editor.chooseClip(target);applyDroppedEffect(parts[3],side:parts[2]);return true
        case "transition":
            guard ["cross","dip"].contains(parts[2]) else{return false};editor.chooseClip(target);guard editor.canDissolve else{return false};editor.dissolveNext(seconds:animationDuration,dipToBlack:parts[2]=="dip");return true
        default:return false
        }
    }
    private func handleLayerDrop(_ values:[String],at time:Double)->Bool {
        guard editor.canEdit,time>=0,time<d,editor.visualOverlays.count<16,let value=values.first else{return false}
        let parts=value.split(separator:":").map(String.init)
        guard parts.count==3,parts[0]=="dropshelf",let id=UUID(uuidString:parts[2]) else{return false}
        let clip = parts[1]=="media" ? editor.media.first(where:{$0.id==id}) : (parts[1]=="clip" ? editor.session.clips.first(where:{$0.id==id}) : nil)
        guard let clip else{return false};editor.addVisualOverlay(clip,at:time);sidebarTab="Layers";showMedia=true;return true
    }
    private var timeline:some View{
        VStack(alignment:.leading,spacing:7){
            HStack{Text("Timeline").font(.headline);Text("· \(editor.session.clips.count) clips").font(.caption).foregroundStyle(.secondary);Spacer();Button{showMedia.toggle()}label:{Image(systemName:"sidebar.left")}.help("Toggle media library")}
            HStack(spacing:6){
                Button{editor.split()}label:{Image(systemName:"scissors")}.help("Split (⌘B)").keyboardShortcut("b",modifiers:.command).disabled(!editor.canEdit)
                Button{editor.duplicate()}label:{Image(systemName:"plus.square.on.square")}.help("Duplicate (⌘D)").keyboardShortcut("d",modifiers:.command).disabled(!editor.canEdit || editor.selectedClip==nil)
                Button{editor.reorder(-1)}label:{Image(systemName:"arrow.left")}.help("Move earlier").disabled(!editor.canEdit || (editor.session.index(editor.selectedClip) ?? 0)==0)
                Button{editor.reorder(1)}label:{Image(systemName:"arrow.right")}.help("Move later").disabled(!editor.canEdit || (editor.session.index(editor.selectedClip) ?? editor.session.clips.count)>=editor.session.clips.count-1)
                Button{editor.deleteSelection()}label:{Image(systemName:"trash")}.help("Delete selected clip").keyboardShortcut(.delete,modifiers:[]).disabled(!editor.canRemove && editor.selectedVoice==nil && editor.selectedCaptionStart==nil && editor.selectedOverlay==nil)
                Spacer();Button{showWaveforms.toggle()}label:{Image(systemName:showWaveforms ? "waveform" : "waveform.slash")}.help("Toggle audio waveforms");Button{zoom=max(1,zoom/1.5);if zoom==1{zoomBaseDuration=nil}}label:{Image(systemName:"minus")}.help("Zoom out");Button{if zoom==1 {zoomBaseDuration=d};zoom=min(16,zoom*1.5)}label:{Image(systemName:"plus")}.help("Zoom in");Button{zoom=1;zoomBaseDuration=nil}label:{Image(systemName:"arrow.left.and.right")}.help("Fit timeline")
            }.buttonStyle(ShelfTimelineButtonStyle()).controlSize(.regular)
            GeometryReader{g in
                let w=CGFloat(ShelfTimelineLayout.width(viewport:Double(g.size.width),duration:d,zoom:zoom,baseDuration:zoomBaseDuration))
                ScrollView([.horizontal,.vertical]){
                    VStack(alignment:.leading,spacing:4){
                    ZStack(alignment:.topLeading){
                        VStack(alignment:.leading,spacing:0){
                            ruler(w).frame(width:w,height:26)
                            let starts=editor.session.starts
                            LazyHStack(spacing:0){ForEach(Array(editor.session.clips.enumerated()),id:\.element.id){entry in
                                let start=CGFloat(ShelfClipSequence.seconds(starts[entry.offset])/d)*w
                                let width=CGFloat(ShelfClipSequence.seconds(entry.element.length)/d)*w
                                clipCell(entry.element,start:start,width:width,total:w)
                            }}.frame(width:w,height:CGFloat(trackHeight),alignment:.leading)
                        }
                        let x=min(max(0,w-2),max(0,w*CGFloat(editor.current/d)))
                        Rectangle().fill(Color.white).frame(width:2,height:CGFloat(trackHeight)+26).offset(x:x).allowsHitTesting(false)
                        RoundedRectangle(cornerRadius:2).fill(Color.white).frame(width:8,height:12).offset(x:min(max(0,x-3),max(0,w-8))).allowsHitTesting(false)
                    }.frame(width:w,height:CGFloat(trackHeight)+26,alignment:.topLeading).coordinateSpace(name:"track46")
                    Text("Drop media or a clip here to create an overlay").font(.caption2).foregroundStyle(.secondary)
                        .frame(width:w,height:24).background(Color.teal.opacity(0.10),in:RoundedRectangle(cornerRadius:4)).contentShape(Rectangle())
                        .dropDestination(for:String.self){values,point in handleLayerDrop(values,at:d*Double(max(0,min(w,point.x))/max(1,w)))}
                    ForEach(editor.visualOverlays.filter{$0.start<d}){item in
                        ZStack(alignment:.leading){Color.secondary.opacity(0.08)
                            Button {editor.chooseOverlay(item.id);sidebarTab="Layers";showMedia=true} label:{Label(editor.mediaName(item.url),systemImage:"square.on.square").font(.caption2).lineLimit(1).frame(maxWidth:.infinity,maxHeight:.infinity).background(Color.teal.opacity(0.75),in:RoundedRectangle(cornerRadius:4)).overlay{RoundedRectangle(cornerRadius:4).strokeBorder(editor.selectedOverlay==item.id ? Color.yellow:Color.clear,lineWidth:2)}}.buttonStyle(.plain).frame(width:max(2,w*CGFloat(min(item.duration,d-item.start)/d)),height:22).offset(x:w*CGFloat(item.start/d))
                            .simultaneousGesture(DragGesture(minimumDistance:6,coordinateSpace:.global).onEnded{v in guard editor.canEdit else{return};var moved=item;moved.start=min(max(0,d-item.duration),max(0,item.start+Double(v.translation.width/w)*d));editor.chooseOverlay(item.id);editor.updateVisualOverlay(moved)})
                            .help("Drag to move layer in time")
                        }.frame(width:w,height:24)
                    }
                    if !editor.captions.isEmpty {ZStack(alignment:.leading){Color.secondary.opacity(0.08);ForEach(editor.captions.filter{$0.start<d},id:\.start){c in
                        Button{editor.chooseCaption(c.start);editCaption(c)}label:{Text(c.text).lineLimit(1).font(.caption2).frame(maxWidth:.infinity,maxHeight:.infinity).background(Color.green.opacity(0.65),in:RoundedRectangle(cornerRadius:4)).overlay{RoundedRectangle(cornerRadius:4).strokeBorder(editor.selectedCaptionStart==c.start ? Color.yellow:Color.clear,lineWidth:2)}}.buttonStyle(.plain).frame(width:max(2,w*CGFloat((min(c.end,d)-c.start)/d)),height:22).offset(x:w*CGFloat(c.start/d))
                    }}.frame(width:w,height:24)}
                    if !editor.voiceSegments.isEmpty || editor.voiceRecording {ZStack(alignment:.leading){Color.secondary.opacity(0.08);ForEach(editor.voiceSegments.filter{$0.start<d}){v in
                        RoundedRectangle(cornerRadius:4).fill(Color.purple.opacity(0.75)).overlay{
                            if showWaveforms {ShelfAudioWaveform(url:v.url,start:0,duration:min(v.duration,d-v.start),store:editor.waveformStore).allowsHitTesting(false)}
                            else {Text("Voiceover").font(.caption2).foregroundStyle(.white).lineLimit(1)}
                        }.overlay{RoundedRectangle(cornerRadius:4).strokeBorder(editor.selectedVoice==v.id ? Color.yellow:Color.clear,lineWidth:2)}.frame(width:max(2,w*CGFloat(min(v.duration,d-v.start)/d)),height:22).offset(x:w*CGFloat(v.start/d)).onTapGesture{editor.chooseVoice(v.id);sidebarTab="Voiceover";showMedia=true}
                    }
                        if editor.voiceRecording {RoundedRectangle(cornerRadius:4).fill(Color.red.opacity(0.8)).overlay{Text("Recording").font(.caption2).foregroundStyle(.white).lineLimit(1)}.frame(width:max(2,w*CGFloat(editor.liveVoiceDuration/d)),height:22).offset(x:w*CGFloat(editor.liveVoiceStart/d)).allowsHitTesting(false)}
                    }.frame(width:w,height:24)}
                    }
                }
            }.frame(height:CGFloat(trackHeight)+73 + (editor.voiceSegments.isEmpty && !editor.voiceRecording ? 0:28) + (editor.captions.isEmpty ? 0:28) + CGFloat(min(3,editor.visualOverlays.filter{$0.start<d}.count)*28))
            HStack{Text(trimPreview.map{"Trim at \(time($0))"} ?? "Hover clip to skim · Drag edges to trim · Drag ruler to seek").font(.caption).foregroundStyle(.secondary);Spacer()}
        }
    }
    private func ruler(_ w:CGFloat)->some View{
        // Round time intervals to readable values rather than arbitrary fractions.
        let step = ShelfTimelineLayout.rulerStep(duration:d,width:Double(w),fps:editor.fps)
        let n = min(1500,max(0,Int(floor(d/step))))
        return ZStack(alignment:.topLeading){
            Color.secondary.opacity(0.06)
            ForEach(0...n,id:\.self){i in
                let t=Double(i)*step,x=min(w-1,w*CGFloat(t/d))
                VStack(alignment:.leading,spacing:1){
                    Rectangle().fill(Color.secondary).frame(width:1,height:5)
                    if i==0 || w-x>62 {Text(time(t)).font(.system(size:9)).monospacedDigit().foregroundStyle(.secondary).fixedSize()}
                }.offset(x:x)
            }
        }.overlay(alignment:.bottomTrailing){if w>80 {Text(time(d)).font(.system(size:9)).monospacedDigit().foregroundStyle(.secondary).padding(.trailing,2).allowsHitTesting(false)}}.clipped().contentShape(Rectangle()).gesture(DragGesture(minimumDistance:0).onChanged{v in editor.scrub(d*Double(min(w,max(0,v.location.x))/w))}.onEnded{v in editor.finishScrub(d*Double(min(w,max(0,v.location.x))/w))})
    }
    private func clipCell(_ clip:ShelfClipSequence.Clip,start:CGFloat,width:CGFloat,total:CGFloat)->some View{
        let selected=editor.selectedClip==clip.id
        return ZStack(alignment:.leading){
            ShelfFilmstrip(clip:clip,width:width,height:CGFloat(trackHeight),store:editor.timelineThumbnails).equatable().allowsHitTesting(false)
            if showWaveforms && width > 12 {
                ShelfAudioWaveform(url:clip.url,start:ShelfClipSequence.seconds(clip.start),duration:ShelfClipSequence.seconds(clip.length),store:editor.waveformStore)
                    .frame(height:18).frame(maxHeight:.infinity,alignment:.top).padding(.top,3).allowsHitTesting(false)
            }
            if width>50{VStack{Spacer();Text("Clip \((editor.session.index(clip.id) ?? 0)+1)").lineLimit(1).font(.system(size:9)).padding(.horizontal,selected ? 10:4).padding(.vertical,3).frame(maxWidth:.infinity,alignment:.leading).background(.black.opacity(0.65)).foregroundStyle(.white)}.allowsHitTesting(false)}
            if let proposal=editor.silenceProposal {
                ForEach(Array(proposal.filter{$0.url==clip.url}.enumerated()),id:\.offset){entry in
                    let a=max(clip.start,entry.element.start), b=min(clip.end,entry.element.end)
                    if b>a {Rectangle().fill(Color.green.opacity(0.32)).frame(width:width*CGFloat(Double(b-a)/Double(clip.length))).offset(x:width*CGFloat(Double(a-clip.start)/Double(clip.length))).allowsHitTesting(false)}
                }
            }
            RoundedRectangle(cornerRadius:4).strokeBorder(selected ? Color.yellow:Color.white.opacity(0.75),lineWidth:selected ? 2:1).allowsHitTesting(false)
            Color.clear.contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let point):
                        guard trimPreview == nil, width > 0, total > 0, NSEvent.pressedMouseButtons == 0 else { return }
                        editor.skimClip(clip.id, at: d * Double((start + min(width, max(0, point.x))) / total))
                    case .ended: editor.endClipSkim(clip.id)
                    }
                }
                .onDisappear { editor.endClipSkim(clip.id) }
                .onTapGesture{editor.endClipSkim(clip.id);editor.chooseClip(clip.id)}.draggable("dropshelf:clip:\(clip.id.uuidString)").dropDestination(for:String.self){values,_ in editor.endClipSkim(clip.id);return handleClipDrop(values,target:clip.id)}
        }.frame(width:width,height:CGFloat(trackHeight)).clipped()
        .overlay(alignment:.leading){if start>0 {Rectangle().fill(Color.black).frame(width:2).allowsHitTesting(false)}}
        .overlay(alignment:.leading){if width>=20 {handle(clip.id,leading:true,edge:start,total:total,visible:selected)}}
        .overlay(alignment:.trailing){if width>=20 {handle(clip.id,leading:false,edge:start+width,total:total,visible:selected)}}
        .contextMenu{Button("Duplicate"){editor.chooseClip(clip.id);editor.duplicate()};Button("Delete"){editor.chooseClip(clip.id);editor.deleteActive()}.disabled(editor.session.clips.count<=1)}
    }
    private func handle(_ id:UUID,leading:Bool,edge:CGFloat,total:CGFloat,visible:Bool)->some View{
        ShelfTimelineTrimEdge(selected:visible, height:CGFloat(trackHeight)-2, onSelect:{editor.chooseClip(id)}, onDrag:{x in
            guard editor.canEdit else{return};editor.endClipSkim(id);if editor.selectedClip != id {editor.chooseClip(id)};trimPreview=d*Double(min(total,max(0,edge+x))/total)
        }, onEnd:{x in
            let t=d*Double(min(total,max(0,edge+x))/total);trimPreview=nil;editor.trimClip(id,leading:leading,to:t)
        })
    }
    private var footer:some View{
        VStack(alignment:.leading,spacing:8){
            if editor.silenceProposal != nil{HStack{Text("Green = retained footage · unmarked = proposed removal").font(.caption);Spacer();Button("Cancel"){editor.silenceProposal=nil};Button("Apply"){editor.applySilence()}.buttonStyle(ShelfGlassButton(prominent: true))}}
            HStack{Text("Output · \(time(editor.outputDuration))").font(.headline).monospacedDigit();Spacer();Toggle("Mute",isOn:$editor.mute).onChange(of:editor.mute){_,v in editor.player.isMuted=v};Menu {ForEach(["Best available","High quality","1080p","720p","Fast"],id:\.self){option in Button{editor.quality=option}label:{if editor.quality==option{Label(option,systemImage:"checkmark")}else{Text(option)}}}} label:{Label(editor.quality,systemImage:"slider.horizontal.3")}.menuStyle(.borderlessButton).fixedSize(horizontal:true,vertical:false).help("Export quality")}
            if editor.busy{if let p=editor.progress{ProgressView(value:p)}else{ProgressView().controlSize(.small)}}
            HStack{Text(editor.message).font(.caption).foregroundStyle(.secondary).lineLimit(2);Spacer();Button(editor.busy ? "Cancel":"Close"){editor.close()}.buttonStyle(ShelfSmallButton()).keyboardShortcut(.cancelAction)}
        }
    }
}

@available(macOS 15.0, *)
private struct ShelfEffectTile: View {
    let name:String
    let selected:Bool
    let exit:Bool
    let action:()->Void
    @State private var hover=false
    @State private var phase=false
    var body:some View {
        Button(action:action){VStack(spacing:6){
            ZStack {
                RoundedRectangle(cornerRadius:6).fill(Color.primary.opacity(0.05))
                RoundedRectangle(cornerRadius:5).fill(LinearGradient(colors:[.cyan,.indigo],startPoint:.topLeading,endPoint:.bottomTrailing)).frame(width:34,height:26)
                    .scaleEffect(name=="Zoom In" && phase ? 0.55:name=="Zoom Out" && phase ? 1.35:1)
                    .opacity((name=="Fade" || name=="Slide Fade") && phase ? 0.15:1)
                    .offset(x:name=="Slide Fade" && phase ? -16:0)
                    .blur(radius:name=="Blur" && phase ? 6:0)
                    .mask{if name=="Circle" && phase {Circle().frame(width:8,height:8)}else{Rectangle()}}
                    .mask(alignment:.leading){Rectangle().frame(width:name=="Soft Reveal" && phase ? 4:60)}
                if name=="None" {Image(systemName:"nosign").foregroundStyle(.white)}
            }.frame(height:55).clipped()
            Text(name).font(.caption).lineLimit(1)
        }.padding(6).frame(maxWidth:.infinity).background(Color.primary.opacity(hover ? 0.12:0.05),in:RoundedRectangle(cornerRadius:9)).overlay{RoundedRectangle(cornerRadius:9).strokeBorder(selected ? Color.accentColor:Color.clear,lineWidth:2).allowsHitTesting(false)}.contentShape(Rectangle())}.buttonStyle(.plain)
        .onHover{hover=$0;phase=false}
        .task(id:hover){guard hover else{return};for _ in 0..<2 {guard !Task.isCancelled else{return};withAnimation(.easeInOut(duration:0.45)){phase = true};do{try await Task.sleep(for:.milliseconds(550))}catch{return};withAnimation(.easeInOut(duration:0.45)){phase=false};do{try await Task.sleep(for:.milliseconds(550))}catch{return}}}
        .help("Preview illustration for \(name) \(exit ? "exit":"entrance")")
    }
}
private struct ShelfEditorAccentButton: ButtonStyle {
    let tint:Color
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration:Configuration)->some View {ShelfEditorAccentLabel(label:configuration.label,tint:tint,enabled:enabled,pressed:configuration.isPressed)}
}
private struct ShelfEditorAccentLabel<Label:View>:View {
    let label:Label;let tint:Color;let enabled:Bool;let pressed:Bool
    @State private var hover=false
    var body:some View {label.font(.system(size:13,weight:.medium)).foregroundStyle(.white.opacity(enabled ? 1:0.5)).padding(.horizontal,ShelfPopupMetrics.horizontalPadding).padding(.vertical,4).frame(minHeight:ShelfPopupMetrics.buttonHeight).background(tint.opacity(enabled ? (pressed ? 0.65:hover ? 1:0.85):0.25),in:RoundedRectangle(cornerRadius:8)).onHover{hover=$0}}
}

@available(macOS 15.0, *)
private struct ShelfVisualOverlayInspector:View {
    @State var item:ShelfTrimWindow.VisualOverlay
    let maxDuration:Double
    let onApply:(ShelfTrimWindow.VisualOverlay)->Void
    let onRemove:()->Void
    var body:some View {
        VStack(alignment:.leading,spacing:8){
            Divider();Text("Layer properties").font(.headline)
            HStack{Text("Start (s)");TextField("Start",value:$item.start,format:.number.precision(.fractionLength(2)))}
            HStack{Text("Duration (s)");TextField("Duration",value:$item.duration,format:.number.precision(.fractionLength(2)))}
            Text("Horizontal position");Slider(value:$item.x,in:0...1)
            Text("Vertical position");Slider(value:$item.y,in:0...1)
            Text("Size");Slider(value:$item.scale,in:0.05...1)
            Text("Opacity");Slider(value:$item.opacity,in:0...1)
            Text("Layer audio · \(Int((item.audioVolume ?? 0)*100))%")
            Slider(value:Binding(get:{item.audioVolume ?? 0},set:{item.audioVolume=$0}),in:0...1)
            Button("Apply layer settings"){onApply(item)}.buttonStyle(ShelfGlassButton(prominent: true))
            Button("Remove layer",role:.destructive,action:onRemove)
        }
    }
}
