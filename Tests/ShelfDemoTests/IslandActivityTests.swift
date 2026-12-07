import Foundation
import XCTest
@testable import ShelfDemo

final class IslandActivityTests: XCTestCase {
    func testCaptureOverlayWindowIdentity() {
        var policy = IslandCapturePolicy()
        XCTAssertTrue(policy.allowsOverlay(window: nil))
        policy.begin(excludedWindow: 42)
        XCTAssertTrue(policy.allowsOverlay(window: 42))
        XCTAssertFalse(policy.allowsOverlay(window: 43))
        XCTAssertFalse(policy.allowsOverlay(window: nil))
        policy.end()
        XCTAssertTrue(policy.allowsOverlay(window: 43))
    }
    func testCaptureWithoutExclusionHidesOverlay() {
        var policy = IslandCapturePolicy()
        policy.begin(excludedWindow: nil)
        XCTAssertFalse(policy.allowsOverlay(window: nil))
        XCTAssertFalse(policy.allowsOverlay(window: 42))
        policy.end()
        XCTAssertTrue(policy.allowsOverlay(window: 42))
    }
    func testShelfRoutingRespectsClipboardAndBusyShelves() {
        let a = UUID(), b = UUID(), c = UUID(), d = UUID()
        XCTAssertEqual(IslandShelfRoute.choose(reuse: true, visible: [a,b,c], recent: [d], clipboard: a, busy: [b]), c)
        XCTAssertEqual(IslandShelfRoute.choose(reuse: true, visible: [a,b], recent: [d], clipboard: a, busy: [b]), d)
        XCTAssertNil(IslandShelfRoute.choose(reuse: false, visible: [c], recent: [d], clipboard: a, busy: []))
        XCTAssertNil(IslandShelfRoute.choose(reuse: true, visible: [a,b], recent: [], clipboard: a, busy: [b]))
    }
    func testIdleNotchDoesNotExtendBelowMenuBar() {
        XCTAssertEqual(IslandLayout.make(notch: 180, inset: 32, screenWidth: 1470, screenHeight: 956, expanded: false, activity: .idle), IslandLayout(width: 180, height: 32, inset: 32))
    }
    func testCompactMediaUsesWingsOnly() {
        XCTAssertEqual(IslandLayout.make(notch: 180, inset: 32, screenWidth: 1470, screenHeight: 956, expanded: false, activity: .media), IslandLayout(width: 266, height: 32, inset: 32))
    }
    func testIdleExpandedSmallerThanMedia() {
        let idle = IslandLayout.make(notch: 180, inset: 32, screenWidth: 1470, screenHeight: 956, expanded: true, activity: .idle)
        let media = IslandLayout.make(notch: 180, inset: 32, screenWidth: 1470, screenHeight: 956, expanded: true, activity: .media)
        XCTAssertEqual(idle.height, 80); XCTAssertLessThan(idle.height, media.height)
    }
    func testExternalScreen() {
        XCTAssertEqual(IslandLayout.make(notch: 150, inset: 0, screenWidth: 1920, screenHeight: 1080, expanded: false, activity: .idle).height, 28)
    }
    func testAllSizesStayInScreen() {
        for a in [IslandActivity.idle,.recording,.timer,.media,.localVideo,.battery,.volume,.bluetooth,.network,.device,.calendar,.focus,.screenshot,.workflow,.session,.cleaning,.processing] {
            for expanded in [true,false] {
                let v = IslandLayout.make(notch: 180, inset: 32, screenWidth: 250, screenHeight: 180, expanded: expanded, activity: a)
                XCTAssertLessThanOrEqual(v.width,250); XCTAssertLessThanOrEqual(v.height,180); XCTAssertGreaterThan(v.width,0); XCTAssertGreaterThan(v.height,0)
            }
        }
    }
    func testPrioritiesAndRestore() {
        XCTAssertEqual(IslandLayout.activity(recording:true,timer:true,battery:true,media:true,video:true),.recording)
        XCTAssertEqual(IslandLayout.activity(recording:false,timer:true,battery:true,media:true,video:false),.battery)
        XCTAssertEqual(IslandLayout.activity(recording:false,timer:true,battery:false,media:true,video:false),.timer)
        XCTAssertEqual(IslandLayout.activity(recording:false,timer:false,battery:false,media:true,video:false),.media)
        XCTAssertEqual(IslandLayout.activity(recording:false,timer:false,battery:false,media:false,video:false),.idle)
    }
    func testCompactPlayerAndVolume() {
        let media = IslandLayout.make(notch:180,inset:32,screenWidth:1470,screenHeight:956,expanded:true,activity:.media)
        XCTAssertEqual(media.width,300); XCTAssertEqual(media.height,126)
        let volume = IslandLayout.make(notch:180,inset:32,screenWidth:1470,screenHeight:956,expanded:true,activity:.media,volumeControls:true)
        XCTAssertEqual(volume.height,148)
        XCTAssertEqual(IslandLayout.activity(recording:false,timer:false,battery:false,media:true,video:false,volume:true),.volume)
        XCTAssertEqual(IslandLayout.activity(recording:true,timer:false,battery:false,media:true,video:false,volume:true),.recording)
        XCTAssertEqual(IslandLayout.activity(recording:false,timer:false,battery:false,media:true,video:false),.media)
    }
    func testPlaybackSourceMetadata() {
        let data = Data(#"{"type":"data","payload":{"title":"Video","parentApplicationBundleIdentifier":"","bundleIdentifier":"com.example.player","processIdentifier":1234}}"#.utf8)
        guard case .snapshot(let m?) = IslandMediaSnapshot.decode(data) else { return XCTFail() }
        XCTAssertEqual(m.source,"com.example.player"); XCTAssertEqual(m.fallbackSource,"com.example.player"); XCTAssertEqual(m.processIdentifier,1234)
    }
    func testSpringBoundsAndEndpoint() {
        XCTAssertEqual(IslandLayout.spring(0),0,accuracy:0.0001); XCTAssertEqual(IslandLayout.spring(1),1)
        for i in 0...1000 { let x=IslandLayout.spring(Double(i)/1000); XCTAssertTrue((0...1).contains(x)) }
    }
    func testPlayingBrowserSnapshot() throws {
        let time=Date(timeIntervalSince1970:1000)
        let data=Data(#"{"type":"data","payload":{"title":"YouTube","artist":"Channel","bundleIdentifier":"com.google.Chrome","parentApplicationBundleIdentifier":"com.example.YouTube","playing":true,"durationMicros":60000000,"elapsedTimeMicros":10000000,"timestampEpochMicros":1000000000,"playbackRate":1,"artworkData":"aGk="}}"#.utf8)
        guard case .snapshot(let m?)=IslandMediaSnapshot.decode(data,now:time) else {return XCTFail("Missing media")}
        XCTAssertEqual(m.source,"com.example.YouTube"); XCTAssertTrue(m.playing); XCTAssertEqual(m.duration,60); XCTAssertEqual(m.elapsed(at:time.addingTimeInterval(5)),15); XCTAssertEqual(m.elapsed(at:time.addingTimeInterval(100)),60); XCTAssertEqual(m.artwork,Data("hi".utf8))
    }
    func testPausedSnapshot() {
        let data=Data(#"{"type":"data","payload":{"title":"Music","playing":false,"elapsedTime":3,"playbackRate":1}}"#.utf8)
        let now=Date(); guard case .snapshot(let m?)=IslandMediaSnapshot.decode(data,now:now) else {return XCTFail()}
        XCTAssertFalse(m.playing); XCTAssertEqual(m.elapsed(at:now.addingTimeInterval(5)),3)
    }
    func testNullAndInvalidEvents() {
        XCTAssertEqual(IslandMediaSnapshot.decode(Data(#"{"type":"data","payload":null}"#.utf8)),.snapshot(nil))
        XCTAssertEqual(IslandMediaSnapshot.decode(Data(#"{"type":"log","payload":null}"#.utf8)),.ignored)
        XCTAssertEqual(IslandMediaSnapshot.decode(Data("bad".utf8)),.ignored)
    }
    func testUTF8SplitAndMultipleLines() {
        let bytes=Data("音楽\nsecond\n".utf8); var b=IslandLineBuffer()
        XCTAssertEqual(b.append(bytes.prefix(2)),[])
        XCTAssertEqual(b.append(bytes.dropFirst(2)),[Data("音楽".utf8),Data("second".utf8)])
    }
    func testOversizeLineRecovery() {
        var b=IslandLineBuffer(); XCTAssertTrue(b.append(Data(repeating:65,count:8_000_001)).isEmpty)
        XCTAssertEqual(b.append(Data("\nvalid\n".utf8)),[Data("valid".utf8)])
    }
    private func snapshot(playing: Bool, source: String = "com.spotify.client", pid: Int = 12, now: Date) -> IslandMediaSnapshot {
        IslandMediaSnapshot(title: "Track", artist: "Artist", source: source, fallbackSource: source, processIdentifier: pid, duration: 120, position: 30, rate: playing ? 1 : 0, updated: now, artwork: nil)
    }
    func testQuitOverridesKeepPaused() {
        let now = Date(); var state = IslandMediaVisibility()
        state.receive(snapshot(playing: false, now: now), now: now)
        XCTAssertTrue(state.visible(now: now, sourceAlive: true, keepPaused: true, delay: 5))
        XCTAssertFalse(state.visible(now: now, sourceAlive: false, keepPaused: true, delay: 5))
        state.receive(snapshot(playing: true, now: now), now: now)
        XCTAssertFalse(state.visible(now: now, sourceAlive: false, keepPaused: true, delay: 5))
    }
    func testRepeatedPausedEventsDoNotResetTimeout() {
        let now = Date(); var state = IslandMediaVisibility()
        state.receive(snapshot(playing: false, now: now), now: now)
        let later = now.addingTimeInterval(4)
        state.receive(snapshot(playing: false, now: later), now: later)
        XCTAssertEqual(state.pausedSince, now)
        XCTAssertTrue(state.visible(now: later, sourceAlive: true, keepPaused: false, delay: 5))
        XCTAssertFalse(state.visible(now: now.addingTimeInterval(5), sourceAlive: true, keepPaused: false, delay: 5))
        XCTAssertTrue(state.visible(now: now.addingTimeInterval(50), sourceAlive: true, keepPaused: true, delay: 5))
    }
    func testResumeAndNewProcessResetPauseTimer() {
        let now = Date(); var state = IslandMediaVisibility()
        state.receive(snapshot(playing: false, now: now), now: now)
        let later = now.addingTimeInterval(10)
        state.receive(snapshot(playing: true, now: later), now: later)
        XCTAssertNil(state.pausedSince)
        XCTAssertTrue(state.visible(now: later, sourceAlive: true, keepPaused: false, delay: 5))
        state.receive(snapshot(playing: false, now: later), now: later)
        let new = later.addingTimeInterval(4)
        state.receive(snapshot(playing: false, pid: 13, now: new), now: new)
        XCTAssertEqual(state.pausedSince, new)
        state.receive(nil, now: new)
        XCTAssertNil(state.snapshot); XCTAssertNil(state.pausedSince)
    }
    func testSourceFilters() {
        let now = Date(); var state = IslandMediaVisibility()
        state.receive(snapshot(playing: true, now: now), now: now)
        XCTAssertTrue(state.visible(now: now, sourceAlive: true, keepPaused: false, delay: 5, filter: "Spotify"))
        XCTAssertFalse(state.visible(now: now, sourceAlive: true, keepPaused: false, delay: 5, filter: "Apple Music"))
        XCTAssertTrue(state.visible(now: now, sourceAlive: true, keepPaused: false, delay: 5, filter: "Any source"))
    }
    func testTemporaryAlertPriorityAndRestore() {
        XCTAssertEqual(IslandLayout.activity(recording:false,timer:false,battery:false,media:true,video:false,temporary:.bluetooth),.bluetooth)
        XCTAssertEqual(IslandLayout.activity(recording:true,timer:false,battery:false,media:true,video:false,temporary:.network),.recording)
        XCTAssertEqual(IslandLayout.activity(recording:false,timer:false,battery:false,media:true,video:false,temporary:nil),.media)
    }
    func testAppearanceOffsetsPreservePhysicalIdle() {
        let idle = IslandLayout.make(notch:180,inset:32,screenWidth:1470,screenHeight:956,expanded:false,activity:.idle,widthOffset:40,heightOffset:16)
        XCTAssertEqual(idle.width,180); XCTAssertEqual(idle.height,32)
        let media = IslandLayout.make(notch:180,inset:32,screenWidth:1470,screenHeight:956,expanded:true,activity:.media,widthOffset:200,heightOffset:200)
        XCTAssertEqual(media.width,340); XCTAssertEqual(media.height,142)
        let compact = IslandLayout.make(notch:180,inset:32,screenWidth:1470,screenHeight:956,expanded:false,activity:.media,widthOffset:-200,heightOffset:16)
        XCTAssertEqual(compact.width,246); XCTAssertEqual(compact.height,32)
    }
}


extension IslandActivityTests {
    func testPowerInitialSampleDoesNotAnnounce() {
        var state = IslandPowerState()
        XCTAssertEqual(state.update(percent: 10, ac: false, low: 20, full: 100), [])
    }
    func testLowBatteryCrossingOnlyOnce() {
        var state = IslandPowerState()
        _ = state.update(percent: 21, ac: false, low: 20, full: 100)
        XCTAssertEqual(state.update(percent: 20, ac: false, low: 20, full: 100), [.low])
        XCTAssertEqual(state.update(percent: 19, ac: false, low: 20, full: 100), [])
    }
    func testChargingAndFullCrossings() {
        var state = IslandPowerState()
        _ = state.update(percent: 89, ac: false, low: 20, full: 90)
        XCTAssertEqual(state.update(percent: 89, ac: true, low: 20, full: 90), [.connected])
        XCTAssertEqual(state.update(percent: 90, ac: true, low: 20, full: 90), [.full])
        XCTAssertEqual(state.update(percent: 91, ac: true, low: 20, full: 90), [])
    }
    func testDisconnectAtLowBattery() {
        var state = IslandPowerState()
        _ = state.update(percent: 10, ac: true, low: 20, full: 100)
        XCTAssertEqual(state.update(percent: 10, ac: false, low: 20, full: 100), [.disconnected, .low])
    }
    func testBatteryThresholdBounds() {
        var state = IslandPowerState()
        _ = state.update(percent: 51, ac: false, low: 100, full: 0)
        XCTAssertEqual(state.update(percent: 50, ac: false, low: 100, full: 0), [.low])
        XCTAssertEqual(state.update(percent: 55, ac: true, low: 100, full: 0), [.connected, .full])
    }
}


extension IslandActivityTests {
    func testUserPriorityAndSafetyOverrides() {
        XCTAssertEqual(IslandLayout.activity(recording:false,timer:true,battery:false,media:true,video:false,temporary:.focus,preferTimer:true), .timer)
        XCTAssertEqual(IslandLayout.activity(recording:false,timer:true,battery:false,media:true,video:false,temporary:.focus,preferTimer:false), .focus)
        XCTAssertEqual(IslandLayout.activity(recording:true,timer:true,battery:true,media:true,video:false,temporary:.focus,preferTimer:true,cleaning:true,processing:true), .recording)
        XCTAssertEqual(IslandLayout.activity(recording:false,timer:true,battery:true,media:true,video:false,cleaning:true), .cleaning)
    }
    func testProcessingPriorityRestoresMedia() {
        XCTAssertEqual(IslandLayout.activity(recording:false,timer:false,battery:false,media:true,video:false,processing:true), .processing)
        XCTAssertEqual(IslandLayout.activity(recording:false,timer:false,battery:false,media:true,video:false,processing:false), .media)
        XCTAssertEqual(IslandLayout.activity(recording:false,timer:false,battery:false,media:true,video:false,temporary:.screenshot,processing:true), .screenshot)
    }
    func testBatteryDetailAndScreenshotLayout() {
        let compact = IslandLayout.make(notch:180,inset:32,screenWidth:1470,screenHeight:956,expanded:false,activity:.battery)
        let detailed = IslandLayout.make(notch:180,inset:32,screenWidth:1470,screenHeight:956,expanded:true,activity:.battery,detailedBattery:true)
        XCTAssertEqual(compact.height,32); XCTAssertEqual(detailed.height,104)
        XCTAssertEqual(IslandLayout.make(notch:180,inset:32,screenWidth:1470,screenHeight:956,expanded:true,activity:.screenshot).height,144)
    }
    func testAccessoryBatteryMatchesUniqueExactName() {
        let report = "Accessory power sources:\n - AirPods Pro (id=123) 78%; discharging\n - Mouse 35%; discharging\n"
        XCTAssertEqual(IslandAccessoryBattery.level(for:"AirPods Pro",report:report,uniqueName:true),78)
        XCTAssertEqual(IslandAccessoryBattery.level(for:"mouse",report:report,uniqueName:true),35)
        XCTAssertNil(IslandAccessoryBattery.level(for:"AirPods",report:report,uniqueName:true))
        XCTAssertNil(IslandAccessoryBattery.level(for:"AirPods Pro",report:report,uniqueName:false))
    }
    func testAccessoryBatteryRejectsAmbiguousInvalidValues() {
        XCTAssertNil(IslandAccessoryBattery.level(for:"Mouse",report:"- Mouse 99%\n- Mouse 50%",uniqueName:true))
        XCTAssertNil(IslandAccessoryBattery.level(for:"Mouse",report:"- Mouse 101%",uniqueName:true))
        XCTAssertNil(IslandAccessoryBattery.level(for:"Mouse",report:"- %\n- Mouse unknown%",uniqueName:true))
    }
    func testProgressBoundsAndEmptyQueue() {
        let a = UUID(), b = UUID(), c = UUID()
        let summary = IslandProgressSummary(conversion:[a:0.5,b:2],ocr:[c:Double.nan])
        XCTAssertEqual(summary.count,3); XCTAssertEqual(summary.fraction,0.5,accuracy:0.0001)
        XCTAssertEqual(IslandProgressSummary(conversion:[:],ocr:[:]).count,0)
        XCTAssertEqual(IslandProgressSummary(conversion:[:],ocr:[:]).fraction,0)
    }
}

extension IslandActivityTests {
    func testPresentationFollowsPhysicalNotch() {
        XCTAssertTrue(IslandPresentation.automatic.attached(physicalInset: 32))
        XCTAssertFalse(IslandPresentation.automatic.attached(physicalInset: 0))
        XCTAssertFalse(IslandPresentation.integrated.attached(physicalInset: 0))
        XCTAssertFalse(IslandPresentation.floating.attached(physicalInset: 32))
    }
    func testFloatingDoesNotCoverMenuBarOrCamera() {
        XCTAssertEqual(IslandPresentation.floating.top(screenTop: 956, visibleTop: 925, physicalInset: 32, gap: 8), 916)
        XCTAssertEqual(IslandPresentation.floating.top(screenTop: 956, visibleTop: 932, physicalInset: 0, gap: 100), 908)
        XCTAssertEqual(IslandPresentation.automatic.top(screenTop: 956, visibleTop: 925, physicalInset: 32, gap: 8), 956)
        XCTAssertEqual(IslandPresentation.floating.top(screenTop: 956, visibleTop: 925, physicalInset: 32, gap: .nan), 916)
    }
    func testFloatingCompactAndExpandedMedia() {
        let compact = IslandLayout.make(notch:112,inset:0,screenWidth:1470,screenHeight:920,expanded:false,activity:.media,floating:true)
        let expanded = IslandLayout.make(notch:112,inset:0,screenWidth:1470,screenHeight:920,expanded:true,activity:.media,floating:true)
        XCTAssertEqual(compact.width,150); XCTAssertEqual(compact.height,28)
        XCTAssertEqual(expanded.width,300); XCTAssertEqual(expanded.height,108)
    }
    func testFloatingAllActivitiesBounded() {
        for activity in [IslandActivity.idle,.media,.localVideo,.timer,.recording,.battery,.volume,.bluetooth,.network,.device,.calendar,.focus,.screenshot,.workflow,.session,.cleaning,.processing] {
            for expanded in [true,false] {
                let layout = IslandLayout.make(notch:112,inset:0,screenWidth:250,screenHeight:160,expanded:expanded,activity:activity,widthOffset:100,heightOffset:100,floating:true)
                XCTAssertTrue((1...250).contains(layout.width)); XCTAssertTrue((1...160).contains(layout.height))
                XCTAssertEqual(layout.inset,0)
            }
        }
    }
    func testMotionEndpointsAndBounds() {
        for style in [IslandMotion.spring,.smooth] {
            XCTAssertEqual(style.progress(0),0,accuracy:0.0001); XCTAssertEqual(style.progress(1),1)
            var previous = 0.0
            for i in 0...1000 { let value = style.progress(Double(i)/1000); XCTAssertTrue((0...1).contains(value)); XCTAssertGreaterThanOrEqual(value+0.000001,previous); previous=value }
        }
        XCTAssertEqual(IslandMotion.minimal.duration,0); XCTAssertEqual(IslandMotion.minimal.progress(0),1)
    }
}

extension IslandActivityTests {
    func testSimulationScenarioMapping() {
        XCTAssertEqual(IslandTestScenario.video.activity, .localVideo)
        XCTAssertEqual(IslandTestScenario.charging.power, .connected)
        XCTAssertEqual(IslandTestScenario.low.power, .low)
        XCTAssertEqual(IslandTestScenario.bluetooth.activity, .bluetooth)
        XCTAssertEqual(IslandTestScenario.countdown.activity, .recording)
        XCTAssertEqual(IslandTestScenario.allCases.count, 26)
    }
    func testSimulationExpiresAndClampsDuration() {
        let now = Date(timeIntervalSince1970: 100)
        let run = IslandTestRun(.music, now: now, duration: 3)
        XCTAssertTrue(run.active(at: now.addingTimeInterval(2)))
        XCTAssertFalse(run.active(at: now.addingTimeInterval(3)))
        XCTAssertEqual(run.remaining(at: now.addingTimeInterval(5)), 0)
        XCTAssertEqual(IslandTestRun(.music, now: now, duration: 1000).remaining(at: now), 120)
    }
    func testSimulationPauseSeekAndResume() {
        let now = Date(timeIntervalSince1970: 100)
        var run = IslandTestRun(.music, now: now, duration: 30)
        run.toggle(at: now.addingTimeInterval(2))
        XCTAssertFalse(run.playing)
        XCTAssertEqual(run.media(at: now).elapsed(at: now.addingTimeInterval(10)), 44)
        run.seek(120, at: now.addingTimeInterval(10))
        run.toggle(at: now.addingTimeInterval(10))
        XCTAssertEqual(run.media(at: now).elapsed(at: now.addingTimeInterval(12)), 122)
        run.seek(999, at: now); XCTAssertEqual(run.position, 200)
    }
}


extension IslandActivityTests {
    func testExpandedTestNeverAutoCollapses() {
        let now = Date(), earlier = now.addingTimeInterval(-20)
        XCTAssertFalse(IslandCollapsePolicy.shouldCollapse(now: now, openedAt: earlier, lastInside: earlier, manualUntil: earlier, delay: 2, simulation: true, interacting: false))
    }
    func testCollapseGraceAndInteraction() {
        let now = Date(), earlier = now.addingTimeInterval(-20)
        func check(_ opened: Date, _ inside: Date, _ manual: Date, _ interacting: Bool = false) -> Bool {
            IslandCollapsePolicy.shouldCollapse(now: now, openedAt: opened, lastInside: inside, manualUntil: manual, delay: 2, simulation: false, interacting: interacting)
        }
        XCTAssertFalse(check(now.addingTimeInterval(-1), earlier, earlier))
        XCTAssertFalse(check(earlier, now.addingTimeInterval(-1), earlier))
        XCTAssertFalse(check(earlier, earlier, now.addingTimeInterval(1)))
        XCTAssertFalse(check(earlier, earlier, earlier, true))
        XCTAssertTrue(check(earlier, earlier, earlier))
    }
    func testPixelAlignedFrame() {
        let frame = IslandPlacement.pixelAligned(CGRect(x: 100.24, y: 920.26, width: 180.51, height: 32.24), scale: 2)
        XCTAssertEqual(frame.minX, 100); XCTAssertEqual(frame.minY, 920.5)
        XCTAssertEqual(frame.maxX, 281); XCTAssertEqual(frame.maxY, 952.5)
    }
    func testStatusWingsReserveTextSpace() {
        let layout = IslandLayout.make(notch:180,inset:32,screenWidth:1470,screenHeight:956,expanded:false,activity:.calendar)
        XCTAssertEqual(layout.width,316); XCTAssertEqual(layout.height,32)
        XCTAssertEqual(IslandLayout.compactLabel(.calendar), "Calendar")
        XCTAssertEqual(IslandLayout.compactLabel(.screenshot), "Saved")
    }
}


extension IslandActivityTests {
    func testFaceSetupAndScanGeometry() {
        let setup = IslandLayout.make(notch:180,inset:32,screenWidth:1470,screenHeight:956,expanded:true,activity:.faceID)
        let scan = IslandLayout.make(notch:180,inset:32,screenWidth:1470,screenHeight:956,expanded:true,activity:.faceID,faceScanning:true)
        XCTAssertEqual(setup.width,300); XCTAssertEqual(setup.height,182)
        XCTAssertEqual(scan.height,302); XCTAssertGreaterThan(scan.height,setup.height)
    }
    func testFaceCompactResultGeometry() {
        let layout = IslandLayout.make(notch:180,inset:32,screenWidth:1470,screenHeight:956,expanded:false,activity:.faceID)
        XCTAssertEqual(layout.width,290); XCTAssertEqual(layout.height,32)
        let floating = IslandLayout.make(notch:112,inset:0,screenWidth:1470,screenHeight:956,expanded:false,activity:.faceID,floating:true)
        XCTAssertEqual(floating.width,184); XCTAssertEqual(floating.height,28)
    }
}

extension IslandActivityTests {
    func testFacePoseRequiresAllAngles() {
        var s = IslandFacePoseSequence()
        for _ in 0..<2 { XCTAssertTrue(s.accept(yaw: 0, pitch: 0)) }
        XCTAssertFalse(s.accept(yaw: 0, pitch: 0))
        for _ in 0..<2 { XCTAssertTrue(s.accept(yaw: 0.3, pitch: 0)) }
        XCTAssertFalse(s.accept(yaw: 0.3, pitch: 0))
        for _ in 0..<2 { XCTAssertTrue(s.accept(yaw: -0.3, pitch: 0)) }
        XCTAssertFalse(s.accept(yaw: -0.3, pitch: nil))
        XCTAssertTrue(s.accept(yaw: 0, pitch: nil))
        XCTAssertTrue(s.accept(yaw: 0, pitch: nil)); XCTAssertEqual(s.progress, 1)
        XCTAssertFalse(s.accept(yaw: 0, pitch: 0))
    }
    func testFacePoseRejectsInvalidAngles() {
        var s = IslandFacePoseSequence()
        XCTAssertFalse(s.accept(yaw: .nan, pitch: 0)); XCTAssertFalse(s.accept(yaw: 0, pitch: .infinity))
        XCTAssertFalse(s.accept(yaw: 1, pitch: 0)); XCTAssertEqual(s.progress, 0)
    }
}

extension IslandActivityTests {
    func testFacePoseCalibratesNeutralCameraAngle() {
        var s = IslandFacePoseSequence()
        XCTAssertTrue(s.accept(yaw: 0.10, pitch: -0.26))
        XCTAssertTrue(s.accept(yaw: 0.12, pitch: -0.24))
        XCTAssertFalse(s.accept(yaw: 0.12, pitch: -0.24))
        for _ in 0..<2 { XCTAssertTrue(s.accept(yaw: 0.40, pitch: -0.25)) }
        for _ in 0..<2 { XCTAssertTrue(s.accept(yaw: -0.20, pitch: -0.25)) }
        XCTAssertTrue(s.accept(yaw: 0.11, pitch: nil))
        XCTAssertTrue(s.accept(yaw: 0.11, pitch: nil))
        XCTAssertEqual(s.progress, 1)
    }
}

extension IslandActivityTests {
    func testEnrollmentWorksWithoutPitch() {
        var s = IslandFacePoseSequence()
        for yaw in [0.03,0.04,0.22,0.23,-0.18,-0.2,0.04,0.03] { XCTAssertTrue(s.accept(yaw: yaw)) }
        XCTAssertEqual(s.progress,1)
    }
    func testLandmarkFallbackRejectsDegenerateEyes() {
        XCTAssertNil(IslandFacePoseSequence.landmarkYaw(leftEye: 0.5, rightEye: 0.51, nose: 0.55))
        XCTAssertEqual(IslandFacePoseSequence.landmarkYaw(leftEye: 0.25, rightEye: 0.75, nose: 0.6)!, 0.2, accuracy: 0.001)
    }
    func testStagedAnimationPreservesAnchor() {
        let small = CGRect(x: 400, y: 968, width: 200, height: 32)
        let large = CGRect(x: 350, y: 860, width: 300, height: 140)
        for endpoints in [(small,large),(large,small)] {
            let transition = IslandFrameTransition(from:endpoints.0,to:endpoints.1,motion:.spring)
            XCTAssertEqual(transition.frame(at:0,scale:2), endpoints.0)
            XCTAssertEqual(transition.frame(at:1,scale:2), endpoints.1)
            for i in 0...100 { let frame = transition.frame(at:Double(i)/100,scale:2); XCTAssertEqual(frame.midX,500,accuracy:0.5); XCTAssertEqual(frame.maxY,1000,accuracy:0.5); XCTAssertTrue((200...300).contains(frame.width)); XCTAssertTrue((32...140).contains(frame.height)) }
        }
    }
    func testDownloadPriorityAndSuffix() {
        XCTAssertTrue(IslandDownloadEntry.isPartial("Movie.MP4.crdownload")); XCTAssertTrue(IslandDownloadEntry.isPartial("document.part")); XCTAssertFalse(IslandDownloadEntry.isPartial("file.pdf"))
        XCTAssertEqual(IslandLayout.activity(recording:false,timer:false,battery:false,media:true,video:false,downloading:true),.download)
        XCTAssertEqual(IslandLayout.activity(recording:true,timer:false,battery:false,media:true,video:false,downloading:true),.recording)
        XCTAssertEqual(IslandTestScenario.download.activity,.download)
    }
}

extension IslandActivityTests {
    func testVPNListingAndPriority() {
        XCTAssertTrue(IslandVPNListing.connected("* (Connected) service VPN"))
        XCTAssertFalse(IslandVPNListing.connected("* (Disconnected) service VPN"))
        XCTAssertFalse(IslandVPNListing.connected("* (Connecting) service VPN"))
        XCTAssertEqual(IslandLayout.activity(recording:false,timer:false,battery:false,media:false,video:false,vpn:true),.vpn)
        XCTAssertEqual(IslandLayout.activity(recording:false,timer:false,battery:false,media:true,video:false,vpn:true),.media)
    }
}

extension IslandActivityTests {
    func testHeaderDragDirectionAndThreshold() {
        XCTAssertEqual(IslandHeaderGesture.action(dx:1,dy:25),.expand)
        XCTAssertEqual(IslandHeaderGesture.action(dx:3,dy:-26),.collapse)
        XCTAssertNil(IslandHeaderGesture.action(dx:50,dy:26)); XCTAssertNil(IslandHeaderGesture.action(dx:1,dy:10))
    }
    func testFullscreenGeometry() {
        let screen = CGRect(x:0,y:0,width:1440,height:900)
        XCTAssertTrue(IslandFullscreenPolicy.matches(window:screen,screen:screen))
        XCTAssertFalse(IslandFullscreenPolicy.matches(window:CGRect(x:0,y:32,width:1440,height:868),screen:screen))
        XCTAssertFalse(IslandFullscreenPolicy.matches(window:CGRect(x:1440,y:0,width:1440,height:900),screen:screen))
    }
}

extension IslandActivityTests {
    func testBluetoothProfilerMatchesAddressAndWholeDeviceOnly() {
        let data = Data(#"{"SPBluetoothDataType":[{"device_connected":[{"Headset":{"device_address":"AA-BB-CC-DD-EE-FF","device_batteryLevel":"78%"}},{"Earbuds":{"device_address":"00:11:22:33:44:55","device_batteryLevelLeft":"70%","device_batteryLevelRight":"60%"}}]}]}"#.utf8)
        XCTAssertEqual(IslandBluetoothProfiler.level(address:"aa:bb:cc:dd:ee:ff",data:data),78)
        XCTAssertNil(IslandBluetoothProfiler.level(address:"00:11:22:33:44:55",data:data))
        XCTAssertNil(IslandBluetoothProfiler.level(address:"AB:BB:CC:DD:EE:FF",data:data))
    }
}


extension IslandActivityTests {
    func testWingClearanceAndVolumeHUD() {
        XCTAssertEqual(IslandLayout.wingContentWidth(total: 266, notch: 180), 35)
        XCTAssertEqual(IslandLayout.wingContentWidth(total: 180, notch: 180), 0)
        let volume = IslandLayout.make(notch: 180, inset: 32, screenWidth: 1470, screenHeight: 956, expanded: false, activity: .volume, widthOffset: -20)
        XCTAssertGreaterThanOrEqual(IslandLayout.wingContentWidth(total: volume.width, notch: 180), 60)
        let recording = IslandLayout.make(notch: 180, inset: 32, screenWidth: 1470, screenHeight: 956, expanded: false, activity: .recording)
        XCTAssertGreaterThanOrEqual(IslandLayout.wingContentWidth(total: recording.width, notch: 180), 47)
        XCTAssertEqual(IslandLayout.volumeFraction(nil), 0)
        XCTAssertEqual(IslandLayout.volumeFraction(.nan), 0)
        XCTAssertEqual(IslandLayout.volumeFraction(1.2), 1)
        XCTAssertEqual(IslandLayout.volumeFraction(-1), 0)
        XCTAssertEqual(IslandLayout.volumeFraction(0.62), 0.62)
    }
    func testAnchorOnOffsetDisplay() {
        let screen = CGRect(x: -1470, y: 100, width: 1470, height: 956)
        for width in [180.0, 266, 300, 340] {
            let frame = IslandPlacement.anchoredFrame(center: -731.5, top: 1056, width: width, height: 126, screen: screen, scale: 2)
            XCTAssertEqual(frame.midX, -731.5, accuracy: 0.25)
            XCTAssertEqual(frame.maxY, 1056)
            XCTAssertTrue(screen.contains(frame))
        }
    }
}


extension IslandActivityTests {
    func testHoverOnlyMediaVisibility() {
        for activity in [IslandActivity.media, .localVideo] {
            XCTAssertTrue(IslandMediaVisibilityPolicy.hideCompact(enabled: true, activity: activity, expanded: false, pointerNear: false, simulation: false))
            XCTAssertFalse(IslandMediaVisibilityPolicy.hideCompact(enabled: true, activity: activity, expanded: false, pointerNear: true, simulation: false))
            XCTAssertFalse(IslandMediaVisibilityPolicy.hideCompact(enabled: false, activity: activity, expanded: false, pointerNear: false, simulation: false))
            XCTAssertFalse(IslandMediaVisibilityPolicy.hideCompact(enabled: true, activity: activity, expanded: true, pointerNear: false, simulation: false))
            XCTAssertFalse(IslandMediaVisibilityPolicy.hideCompact(enabled: true, activity: activity, expanded: false, pointerNear: false, simulation: true))
        }
    }
    func testHoverOnlyDoesNotHideOtherActivities() {
        for activity in [IslandActivity.recording, .cleaning, .battery, .volume, .bluetooth, .timer, .faceID, .download, .idle] {
            XCTAssertFalse(IslandMediaVisibilityPolicy.applies(enabled: true, activity: activity, simulation: false))
            XCTAssertFalse(IslandMediaVisibilityPolicy.hideCompact(enabled: true, activity: activity, expanded: false, pointerNear: false, simulation: false))
        }
    }
}
