import AppKit
import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

// MARK: - Automated Cryptographic, Power-Cut & Fast-Scrub Self-Test (`--selftest <dir>`)

enum MaxWatchSelfTest {
    private static func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() {
            throw VaultError.ioFailure("SelfTest Assertion Failed: \(message)")
        }
    }

    static func run(in rootDir: URL) -> Int32 {
        do {
            try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
            let vaultDir = rootDir.appendingPathComponent("TestVault", isDirectory: true)
            try? FileManager.default.removeItem(at: vaultDir)

            print("[1/20] Initializing AES-256-GCM + Curve25519 Vault (verifying starts LOCKED)...")
            let vault = VaultManager(customVaultDirectory: vaultDir)
            try vault.initializeVault(password: "chill-max-watch-2026")
            try check(vault.isInitialized && !vault.isUnlocked, "Vault must remain LOCKED immediately after initialization")

            // Verify wrong password fails cleanly
            var rejectedWrongPassword = false
            do {
                _ = try vault.unlock(password: "wrong-password")
            } catch VaultError.invalidPassword {
                rejectedWrongPassword = true
            }
            try check(rejectedWrongPassword, "Wrong password must be rejected")
            try check(!vault.isUnlocked, "Vault must still be locked after wrong password")

            print("[2/20] Recording Clip #1 while Vault is LOCKED, then simulating HARD POWER CUT...")
            let powerCutURL = try recordSyntheticClip(
                vault: vault,
                durationSeconds: 3.8,
                simulateHardPowerCut: true
            )
            try check(!vault.isUnlocked, "Vault must stay LOCKED while saving Clip #1")

            print("[3/20] Recording Clip #2 while Vault is LOCKED, then flushing cleanly (Exit-Safe)...")
            let cleanExitURL = try recordSyntheticClip(
                vault: vault,
                durationSeconds: 3.4,
                simulateHardPowerCut: false
            )
            try check(!vault.isUnlocked, "Vault must stay LOCKED while saving Clip #2")

            // Verify zero plaintext mp4/mov files exist on disk
            let allFiles = try FileManager.default.subpathsOfDirectory(atPath: vaultDir.path)
            for rel in allFiles {
                let lower = rel.lowercased()
                try check(!lower.hasSuffix(".mp4") && !lower.hasSuffix(".mov") && !lower.hasSuffix(".m4v"),
                          "Plaintext media file leaked to disk: \(rel)")
            }

            // Verify reading clip while locked fails
            var blockedWhileLocked = false
            do {
                _ = try vault.openClipReader(url: cleanExitURL)
            } catch VaultError.vaultLocked {
                blockedWhileLocked = true
            }
            try check(blockedWhileLocked, "Opening clip reader must fail while vault is locked")

            print("[4/20] Unlocking Vault and verifying Power-Cut Clip recovery + Clean-Exit Clip...")
            try vault.unlock(password: "chill-max-watch-2026")
            try check(vault.isUnlocked, "Vault should unlock with valid password")

            let summaries = vault.listSummaries()
            try check(summaries.count == 2, "Expected 2 playable encrypted clips, found \(summaries.count)")

            let powerCutReader = try vault.openClipReader(url: powerCutURL)
            try check(!powerCutReader.header.cleanlyFinalized, "Power-cut clip should report unfinalized header")
            try check(powerCutReader.mediaFragmentCount >= 2, "Power-cut clip must preserve >= 2 completed 1s segments (got \(powerCutReader.mediaFragmentCount))")

            let cleanReader = try vault.openClipReader(url: cleanExitURL)
            try check(cleanReader.header.cleanlyFinalized, "Clean-exit clip should be marked cleanly finalized")
            try check(cleanReader.mediaFragmentCount >= 3, "Clean-exit clip must have >= 3 media segments (got \(cleanReader.mediaFragmentCount))")

            print("[5/20] Verifying zero-disk-plaintext RAM playback at 1x, 4x, and 12x speeds + fast ball seeking...")
            try verifyPlaybackAndSpeeds(reader: powerCutReader, label: "PowerCutRecoveredClip")
            try verifyPlaybackAndSpeeds(reader: cleanReader, label: "CleanExitClip")

            print("[6/20] Verifying Save & Next MP4 export (including inside-vault block & byte verification)...")
            let externalSaveDir = rootDir.appendingPathComponent("ExternalUserChosenFolder", isDirectory: true)
            try FileManager.default.createDirectory(at: externalSaveDir, withIntermediateDirectories: true)
            var blockedInsideVaultExport = false
            do {
                _ = try vault.exportClipToDirectory(clipURL: cleanExitURL, directoryURL: vault.clipsDirectoryURL)
            } catch {
                blockedInsideVaultExport = true
            }
            try check(blockedInsideVaultExport, "Exporting plaintext MP4 inside the Vault directory MUST be rejected")
            let exportedMP4 = try vault.exportClipToDirectory(clipURL: cleanExitURL, directoryURL: externalSaveDir)
            let exportedAttrs = try FileManager.default.attributesOfItem(atPath: exportedMP4.path)
            let exportedSize = (exportedAttrs[.size] as? NSNumber)?.int64Value ?? 0
            try check(exportedSize == cleanReader.totalPlaintextLength && exportedSize > 10_000,
                      "Exported MP4 size (\(exportedSize)) must match exact plaintext length (\(cleanReader.totalPlaintextLength))")

            print("[7/20] Verifying O(1) Vault Password Change & re-unlock...")
            try vault.changePassword(currentPassword: "chill-max-watch-2026", newPassword: "new-vault-password-99")
            vault.lock()
            var oldPassRejected = false
            do {
                _ = try vault.unlock(password: "chill-max-watch-2026")
            } catch VaultError.invalidPassword {
                oldPassRejected = true
            }
            try check(oldPassRejected, "Old password must be rejected after password change")
            try vault.unlock(password: "new-vault-password-99")
            let postRotateReader = try vault.openClipReader(url: cleanExitURL)
            try check(postRotateReader.totalPlaintextLength == cleanReader.totalPlaintextLength,
                      "Existing encrypted clips must remain readable after password change")

            print("[8/20] Verifying instant Delete & Next secure wipe...")
            try vault.secureDeleteClip(url: powerCutURL)
            try check(!FileManager.default.fileExists(atPath: powerCutURL.path), "Deleted clip must be removed")
            try check(vault.listSummaries().count == 1, "Remaining clip count should be 1")

            print("[9/20] Verifying unambiguous international bottom-left timestamp & pixel burn-in...")
            let testDate = Date(timeIntervalSince1970: 1_794_720_934) // Nov 2026
            let tsFull = ClipTimestampFormatter.format(testDate)
            let tsCompact = ClipTimestampFormatter.formatCompact(testDate)
            try check(!tsFull.contains("/") && !tsCompact.contains("/"),
                      "Timestamp must never use ambiguous numeric slashes (got '\(tsFull)')")
            try check(tsFull.contains("2026") && tsCompact.contains("2026"),
                      "Timestamp must always include full 4-digit year (got '\(tsFull)')")
            let monthWords = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
            try check(monthWords.contains(where: { tsFull.contains($0) }),
                      "Timestamp must spell out month word unambiguously (got '\(tsFull)')")
            try verifyBottomLeftPixelStamp(date: testDate)

            print("[10/20] Verifying Audio OFF (Video-Only, hasAudio=false) recording & 1x/4x/12x playback...")
            vault.lock()
            let videoOnlyURL = try recordSyntheticClip(
                vault: vault,
                durationSeconds: 2.6,
                simulateHardPowerCut: false,
                hasAudio: false
            )
            try vault.unlock(password: "new-vault-password-99")
            let updatedSummaries = vault.listSummaries()
            guard let voSummary = updatedSummaries.first(where: { $0.url.lastPathComponent == videoOnlyURL.lastPathComponent }) else {
                throw VaultError.ioFailure("Missing video-only clip summary")
            }
            try check(!voSummary.hasAudio, "Audio-OFF clip must have hasAudio == false")
            let voReader = try vault.openClipReader(url: videoOnlyURL)
            try verifyPlaybackAndSpeeds(reader: voReader, label: "AudioOffVideoOnlyClip")

            print("[11/20] Verifying SoundDetector checkpoints ('Normal Talking Voice') & 85Hz HPF acoustic wake...")
            try verifySoundDetectorAndCheckpoints()

            print("[12/20] Verifying Default-ON Max Brightness When Locked boost/restore & Night Motion Floor...")
            try verifyLockedBrightnessAndNightVision()

            print("[13/20] Verifying Window Close, Menu Bar 'Open Max Watch', Dock Reopen & MAS Labels...")
            try verifyWindowReopenAndMenuLifecycle(in: rootDir)

            print("[14/20] Verifying Audio Clock-Skew Recovery, Watchdog Non-Starvation & Dead-Mic Detection...")
            try verifyAudioClockSkewAndDeadMicDetection(in: rootDir, vault: vault, externalDir: externalSaveDir)

            print("[15/20] Verifying Verified Save-and-Delete-from-Vault Workflow...")
            try verifySaveAndDeleteFromVault(vault: vault, externalDir: externalSaveDir)

            print("[16/20] Verifying Optional 'Delete Oldest When Full' Ring-Buffer Pruning (Works While Locked)...")
            try verifyAutoPruneOldestClips(in: rootDir)

            print("[17/20] Verifying 1-Second Silent Hover Tooltip State Machine & Default Settings...")
            try verifyDelayedHoverTooltipAndDefaults(in: rootDir)

            print("[18/20] Verifying O(1) Cleanly-Finalized Clip Listing & Power-Cut Scan Consistency...")
            try verifyFastClipListing(vault: vault)

            print("[19/20] Verifying Detached Async Stop-Finalize Survival Across Multi-Clip Recordings...")
            try verifyDetachedAsyncFinalizeMultiClip(in: rootDir)

            print("[20/20] Verifying Full AppController Motion->PreRoll->Stop->Immediate Play All Race, Multi-Clip & Save-Remove...")
            try verifyAppControllerEndToEndMotionStopPlayMultiClip(in: rootDir, externalDir: externalSaveDir)

            vault.lock()
            try? FileManager.default.removeItem(at: rootDir)
            print("ALL 20 MAX WATCH SELF-TESTS PASSED 100%.")
            return 0
        } catch {
            fputs("SELF-TEST FAILED: \(error.localizedDescription)\n", stderr)
            return 1
        }
    }

    private static func verifyBottomLeftPixelStamp(date: Date) throws {
        var pbOpt: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any]]
        guard CVPixelBufferCreate(
            kCFAllocatorDefault,
            1280,
            720,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            attrs as CFDictionary,
            &pbOpt
        ) == kCVReturnSuccess, let pb = pbOpt else {
            throw VaultError.ioFailure("Failed to allocate test CVPixelBuffer")
        }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let baseY = CVPixelBufferGetBaseAddressOfPlane(pb, 0),
              let baseUV = CVPixelBufferGetBaseAddressOfPlane(pb, 1) else {
            throw VaultError.ioFailure("Missing NV12 planes")
        }
        let bprY = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let bprUV = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
        memset(baseY, 110, bprY * 720)
        memset(baseUV, 128, bprUV * 360)

        let stamper = FrameTimestampStamper()
        stamper.stampBottomLeftLocked(pixelBuffer: pb, date: date)

        let ptrY = baseY.assumingMemoryBound(to: UInt8.self)
        var darkenedPillPixels = 0
        var brightGlyphPixels = 0
        for r in 660..<718 {
            for c in 8..<360 {
                let v = ptrY[r * bprY + c]
                if v < 70 { darkenedPillPixels += 1 }
                if v > 175 { brightGlyphPixels += 1 }
            }
        }
        // Top-right should remain completely untouched (luma == 110)
        let topRightUntouched = (ptrY[40 * bprY + 1200] == 110)
        try check(darkenedPillPixels > 500 && brightGlyphPixels > 80 && topRightUntouched,
                  "Bottom-left timestamp must render dark pill (\(darkenedPillPixels)) + bright text (\(brightGlyphPixels)) exclusively at bottom-left")
    }

    private static func recordSyntheticClip(
        vault: VaultManager,
        durationSeconds: Double,
        simulateHardPowerCut: Bool,
        hasAudio: Bool = true
    ) throws -> URL {
        let width = 1280
        let height = 720
        let fps = 30
        let totalFrames = Int((durationSeconds * Double(fps)).rounded())

        let clipFileWriter = try vault.createClipWriter(width: width, height: height, hasAudio: hasAudio)
        let segWriter = try VaultSegmentWriter(clipWriter: clipFileWriter, width: width, height: height, hasAudio: hasAudio)
        let url = segWriter.fileURL

        for frameIdx in 0..<totalFrames {
            let t = Double(frameIdx) / Double(fps)
            let pts = CMTime(value: CMTimeValue(frameIdx), timescale: CMTimeScale(fps))
            if let vBuf = makeSyntheticVideoBuffer(width: width, height: height, frameIndex: frameIdx, pts: pts) {
                segWriter.appendVideoSampleBuffer(vBuf)
            }
            if hasAudio && frameIdx % 3 == 0 {
                let audioStart = CMTime(seconds: t, preferredTimescale: 48_000)
                if let aBuf = VaultSegmentWriter.makeSilentPCMSampleBuffer(startTime: audioStart, durationSeconds: 0.10) {
                    segWriter.appendAudioSampleBuffer(aBuf)
                }
            }
            // Pump runloop briefly so hardware VideoToolbox emits 1s fMP4 segments in real time
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.008))
        }

        // Give VideoToolbox a brief moment to emit completed 1s segments before simulated power loss
        let waitDeadline = Date().addingTimeInterval(0.8)
        while segWriter.flushedSegmentCount < 3 && Date() < waitDeadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }

        if simulateHardPowerCut {
            try check(segWriter.flushedSegmentCount >= 3,
                      "Expected >= 3 flushed segments (init + 2x 1s media) BEFORE finishWriting, got \(segWriter.flushedSegmentCount)")
            // Append half-written garbage bytes to the end of the file on disk to simulate mid-write power loss!
            let fd = url.path.withCString { Darwin.open($0, O_RDWR) }
            if fd >= 0 {
                let endPos = Darwin.lseek(fd, 0, SEEK_END)
                var partialCorruptTail: [UInt8] = [0x00, 0x01, 0x80, 0x00, 0x02, 0xDE, 0xAD, 0xBE, 0xEF, 0x11, 0x22]
                _ = Darwin.pwrite(fd, &partialCorruptTail, partialCorruptTail.count, endPos)
                _ = Darwin.fsync(fd)
                Darwin.close(fd)
            }
            return url
        } else {
            segWriter.stopAndFinalizeSynchronously(timeoutSeconds: 3.0)
            return url
        }
    }

    private static func verifyPlaybackAndSpeeds(reader: VaultClipReader, label: String) throws {
        let (asset, loader) = VaultAssetResourceLoader.makePlayableAsset(reader: reader)
        let item = AVPlayerItem(asset: asset)
        item.audioTimePitchAlgorithm = .varispeed
        let player = AVPlayer(playerItem: item)
        player.isMuted = true

        let readyDeadline = Date().addingTimeInterval(5.0)
        while item.status == .unknown && Date() < readyDeadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        guard item.status == .readyToPlay else {
            let msg = item.error?.localizedDescription ?? "status=\(item.status.rawValue)"
            throw VaultError.ioFailure("\(label) failed to become readyToPlay: \(msg)")
        }

        let dur = CMTimeGetSeconds(item.duration)
        try check(dur.isFinite && dur >= 1.8, "\(label) duration should be >= 1.8s, got \(dur)")

        // Verify 1x, 4x, and 12x speeds advance playback time cleanly
        for speed: Float in [1.0, 4.0, 12.0] {
            let seekDone = DispatchSemaphore(value: 0)
            player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { _ in seekDone.signal() }
            while seekDone.wait(timeout: .now()) == .timedOut {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
            }

            // Keep audio tracks enabled (disabling tracks on fMP4 stalls 12x on macOS 27); mute via AVPlayer.isMuted
            player.isMuted = true
            player.playImmediately(atRate: speed)
            let playDeadline = Date().addingTimeInterval(1.2)
            var pos = 0.0
            while Date() < playDeadline {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.03))
                pos = CMTimeGetSeconds(player.currentTime())
                if pos.isFinite && pos >= 0.08 {
                    break
                }
            }
            player.pause()
            try check(pos >= 0.08, "\(label) did not advance at \(speed)x speed (pos=\(pos))")
        }

        // Test fast zero-lag ball seeking across timestamps
        let scrub = ZeroLagScrubChaseEngine(player: player)
        let finalTarget = min(dur - 0.15, 1.6)
        for targetSec in [0.4, 1.3, 0.8, finalTarget] {
            scrub.scrub(to: min(dur - 0.15, targetSec))
            let stepEnd = Date().addingTimeInterval(0.02)
            while Date() < stepEnd {
                RunLoop.current.run(mode: .default, before: stepEnd)
            }
        }
        let scrubWait = Date().addingTimeInterval(1.0)
        var scrubbedPos = CMTimeGetSeconds(player.currentTime())
        while Date() < scrubWait && abs(scrubbedPos - finalTarget) >= 0.25 {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
            scrubbedPos = CMTimeGetSeconds(player.currentTime())
        }
        try check(abs(scrubbedPos - finalTarget) < 0.25,
                  "\(label) fast ball scrub did not reach target \(finalTarget) (got \(scrubbedPos))")

        // Keep strong reference to loader until playback verification finishes
        _ = loader
    }

    private static func makeSyntheticVideoBuffer(width: Int, height: Int, frameIndex: Int, pts: CMTime) -> CMSampleBuffer? {
        var pixelBuffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any]
        ]
        guard CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            attrs as CFDictionary,
            &pixelBuffer
        ) == kCVReturnSuccess, let pb = pixelBuffer else {
            return nil
        }

        CVPixelBufferLockBaseAddress(pb, [])
        if let baseY = CVPixelBufferGetBaseAddressOfPlane(pb, 0) {
            let bprY = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
            memset(baseY, Int32(32 + (frameIndex * 3) % 140), bprY * height)
            // Moving bright bar so every frame is visually distinct during scrubbing
            let barX = (frameIndex * 18) % max(1, width - 80)
            let ptr = baseY.assumingMemoryBound(to: UInt8.self)
            for r in 100..<min(height - 100, 420) {
                let rowOff = r * bprY
                for c in barX..<min(width, barX + 80) {
                    ptr[rowOff + c] = 235
                }
            }
        }
        if let baseUV = CVPixelBufferGetBaseAddressOfPlane(pb, 1) {
            let bprUV = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
            memset(baseUV, 128, bprUV * (height / 2))
        }
        CVPixelBufferUnlockBaseAddress(pb, [])

        var fmtDesc: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pb,
            formatDescriptionOut: &fmtDesc
        ) == noErr, let desc = fmtDesc else {
            return nil
        }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pb,
            formatDescription: desc,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        ) == noErr else {
            return nil
        }
        return sampleBuffer
    }

    private static func verifySoundDetectorAndCheckpoints() throws {
        try check(SoundSensitivityCheckpoint.all.count == 5, "Expected 5 sound sensitivity checkpoints")
        let defCP = SoundSensitivityCheckpoint.nearest(toPercent: SoundDetector.defaultSensitivityPercent)
        try check(defCP.title == "Normal Talking Voice",
                  "Default 55% checkpoint must be 'Normal Talking Voice', got '\(defCP.title)'")
        try check(abs(SoundDetector.thresholdDB(forPercent: 55.0) - (-30.0)) < 0.01,
                  "55% sound sensitivity must map to -30.0 dB")
        try check(SoundSensitivityCheckpoint.snapIfClose(56.1) == 55.0,
                  "Checkpoint magnetic snap should snap 56.1% to 55.0%")

        let detector = SoundDetector()
        detector.setSensitivityPercent(55.0) // -30.0 dB
        detector.setEnabled(true)
        detector.reset(warmupUntilTimestamp: 10.0)

        // 1. Sub-bass 20 Hz rumble at -25 dBFS (attenuated well below -30 dB by 85 Hz HPF -> must NOT trigger)
        var lowHum = [Int16](repeating: 0, count: 4800 * 2) // 200 ms @ 48 kHz
        for i in 0..<lowHum.count {
            let amp = 0.056 * 32767.0 * sin(2.0 * Double.pi * 20.0 * Double(i) / 48_000.0)
            lowHum[i] = Int16(amp)
        }
        let humEval = lowHum.withUnsafeBufferPointer { buf in
            detector.analyzePCM16Mono(samples: buf.baseAddress!, count: buf.count, sampleRate: 48_000, nowTimestamp: 12.0)
        }
        try check(!humEval.triggered, "20 Hz sub-bass rumble must be rejected by 85 Hz HPF (got dB=\(humEval.filteredDB))")

        // 2. Single 50 ms brief click at 1 kHz (-18 dBFS) -> 1 window only -> must NOT trigger (requires 2-of-3 windows)
        detector.reset(warmupUntilTimestamp: 10.0)
        var oneWindowTone = [Int16](repeating: 0, count: 2400) // 50 ms
        for i in 0..<oneWindowTone.count {
            oneWindowTone[i] = Int16(0.18 * 32767.0 * sin(2.0 * Double.pi * 1000.0 * Double(i) / 48_000.0))
        }
        let singleClickEval = oneWindowTone.withUnsafeBufferPointer { buf in
            detector.analyzePCM16Mono(samples: buf.baseAddress!, count: buf.count, sampleRate: 48_000, nowTimestamp: 12.0)
        }
        try check(!singleClickEval.triggered, "Single 50ms impulse must be debounced (requires >=2 of 3 windows)")

        // 3. Second 50 ms window of 1 kHz voice-band energy (-18 dBFS) -> 2 of 3 windows -> MUST trigger!
        let voiceTriggerEval = oneWindowTone.withUnsafeBufferPointer { buf in
            detector.analyzePCM16Mono(samples: buf.baseAddress!, count: buf.count, sampleRate: 48_000, nowTimestamp: 12.06)
        }
        try check(voiceTriggerEval.triggered, "Sustained 100ms 1kHz voice-level audio must trigger SoundDetector")

        // 4. Disabled detector must never trigger even on loud audio
        detector.setEnabled(false)
        let disabledEval = oneWindowTone.withUnsafeBufferPointer { buf in
            detector.analyzePCM16Mono(samples: buf.baseAddress!, count: buf.count, sampleRate: 48_000, nowTimestamp: 12.20)
        }
        try check(!disabledEval.triggered, "Disabled SoundDetector must never trigger")
    }

    private static func verifyLockedBrightnessAndNightVision() throws {
        // Verify adaptive night-contrast cell delta floor
        try check(AppController.adaptiveCellDeltaFloor(meanLuma: 120.0) == 14, "Daylight luma floor must be 14")
        try check(AppController.adaptiveCellDeltaFloor(meanLuma: 12.0) == 9, "Pitch-dark luma floor must adapt to 9")
        let twilightFloor = AppController.adaptiveCellDeltaFloor(meanLuma: 34.0)
        try check(twilightFloor >= 10 && twilightFloor <= 13, "Dim luma floor should interpolate smoothly (got \(twilightFloor))")

        // Verify SleepAndLockManager default-ON locked brightness boost & exact restoration
        let mockBackend = MockDisplayBrightnessBackend(initialBrightness: 0.34)
        let mgr = SleepAndLockManager(
            brightnessBackend: mockBackend,
            registerSystemNotifications: false,
            enableSystemPowerAssertions: false
        )
        try check(mgr.maxBrightnessWhenLockedEnabled == true,
                  "Max Brightness When Locked MUST be checked (true) by default")

        // Arming while screen is UNLOCKED must NOT change user's screen brightness
        mgr.setArmedPreventingIdleSleep(true)
        try check(abs(mockBackend.currentBrightness - 0.34) < 0.001,
                  "Arming while unlocked must keep user brightness at 0.34 (got \(mockBackend.currentBrightness))")

        // Locking screen while armed (with default ON) MUST boost brightness to 100% (1.0)
        mgr.simulateScreenLockStateForTesting(true)
        try check(mgr.isBrightnessBoostActive && abs(mockBackend.currentBrightness - 1.0) < 0.001,
                  "Locking screen while armed must boost brightness to 1.0 (got \(mockBackend.currentBrightness))")

        // Simulate ambient-light auto-dimming to 0.50 while locked, then periodic maintenance tick -> re-boosts to 1.0 WITHOUT losing saved 0.34!
        mockBackend.currentBrightness = 0.50
        mgr.periodicMaintenanceTick(now: Date().addingTimeInterval(5.0))
        try check(abs(mockBackend.currentBrightness - 1.0) < 0.001,
                  "Periodic maintenance must keep locked display at 1.0 against auto-dimming")

        // Unchecking option while locked restores original 0.34 immediately
        mgr.maxBrightnessWhenLockedEnabled = false
        try check(!mgr.isBrightnessBoostActive && abs(mockBackend.currentBrightness - 0.34) < 0.001,
                  "Unchecking Max Brightness When Locked must restore original 0.34 (got \(mockBackend.currentBrightness))")

        // Re-checking while still armed & locked boosts back to 1.0
        mgr.maxBrightnessWhenLockedEnabled = true
        try check(mgr.isBrightnessBoostActive && abs(mockBackend.currentBrightness - 1.0) < 0.001,
                  "Re-checking option while armed & locked must boost to 1.0")

        // Unlocking screen restores exact original 0.34
        mgr.simulateScreenLockStateForTesting(false)
        try check(!mgr.isBrightnessBoostActive && abs(mockBackend.currentBrightness - 0.34) < 0.001,
                  "Unlocking screen must restore exact original brightness 0.34 (got \(mockBackend.currentBrightness))")

        // Lock again -> 1.0, then disarm -> restores 0.34
        mgr.simulateScreenLockStateForTesting(true)
        try check(abs(mockBackend.currentBrightness - 1.0) < 0.001, "Expected 1.0 on second lock")
        mgr.setArmedPreventingIdleSleep(false)
        try check(abs(mockBackend.currentBrightness - 0.34) < 0.001,
                  "Disarming must restore original brightness 0.34")
    }

    private static func verifyWindowReopenAndMenuLifecycle(in rootDir: URL) throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let lifecycleVaultDir = rootDir.appendingPathComponent("LifecycleVault", isDirectory: true)
        let controller = AppController(customVaultDirectory: lifecycleVaultDir)
        try controller.vault.initializeVault(password: "reopen-test-2026")
        controller.buildUIForLifecycleTesting()
        defer {
            controller.teardownUIForLifecycleTesting()
        }

        try check(controller.window != nil, "Main window must be constructed")
        try check(controller.window.isReleasedWhenClosed == false,
                  "Main window MUST have isReleasedWhenClosed == false so closing never deallocates it")
        try check(controller.applicationShouldTerminateAfterLastWindowClosed(app) == false,
                  "App must stay running in menu bar when last window closes")

        weak var weakWindow: NSWindow? = controller.window
        controller.window.orderFront(nil)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        try check(controller.window.isVisible, "Main window should be visible after initial orderFront")

        guard let statusMenu = controller.statusBarMenuForTesting else {
            throw VaultError.ioFailure("Status bar menu was not initialized")
        }
        guard let openItem = statusMenu.items.first(where: { $0.title == "Open Max Watch" }) else {
            throw VaultError.ioFailure("Status bar menu missing 'Open Max Watch' item")
        }
        try check(openItem.target === controller, "'Open Max Watch' target must be AppController")
        guard let openAction = openItem.action else {
            throw VaultError.ioFailure("'Open Max Watch' action must be non-nil")
        }

        guard let fileMenu = app.mainMenu?.item(withTitle: "File")?.submenu ?? app.mainMenu?.items.dropFirst().first?.submenu else {
            throw VaultError.ioFailure("File menu was not initialized")
        }
        guard let showMainItem = fileMenu.items.first(where: { $0.title == "Show Main Window" }) else {
            throw VaultError.ioFailure("File menu missing 'Show Main Window' item")
        }
        try check(showMainItem.target === controller, "'Show Main Window' target must be AppController")

        #if MAC_APP_STORE
        try check(statusMenu.items.contains(where: { $0.title == "Keep Display Awake When Locked" }),
                  "MAS status bar menu must use 'Keep Display Awake When Locked'")
        try check(!statusMenu.items.contains(where: { $0.title.contains("Max Brightness") }),
                  "MAS status bar menu must not promise 'Max Brightness'")
        try check(fileMenu.items.contains(where: { $0.title == "Keep Display Awake When Locked" }),
                  "MAS File menu must use 'Keep Display Awake When Locked'")
        try check(!fileMenu.items.contains(where: { $0.title.contains("Max Brightness") }),
                  "MAS File menu must not promise 'Max Brightness'")
        #endif

        // Test 3 consecutive close (performClose) -> 'Open Max Watch' reopen cycles
        for cycle in 1...3 {
            try controller.vault.unlock(password: "reopen-test-2026")
            try check(controller.vault.isUnlocked, "Vault should be unlocked before close cycle \(cycle)")

            controller.window.performClose(nil)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))

            try check(weakWindow != nil, "Window must NOT be deallocated on performClose cycle \(cycle)")
            try check(!controller.window.isVisible, "Window must be hidden after performClose cycle \(cycle)")
            try check(!controller.vault.isUnlocked, "Vault must auto-lock when main window closes (cycle \(cycle))")

            _ = controller.perform(openAction)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))

            try check(weakWindow === controller.window, "Reopened window must remain exact same instance (cycle \(cycle))")
            try check(controller.window.isVisible, "'Open Max Watch' must reopen main window (cycle \(cycle))")
        }

        // Test direct window.close() (e.g. full-screen Space exit) + Dock icon reopen (applicationShouldHandleReopen)
        controller.window.close()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.12))
        try check(weakWindow != nil, "Window must NOT be deallocated after direct close()")
        try check(!controller.window.isVisible, "Window must be non-visible after direct close()")

        let reopenHandled = controller.applicationShouldHandleReopen(app, hasVisibleWindows: false)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))
        try check(reopenHandled, "applicationShouldHandleReopen must return true")
        try check(controller.window.isVisible, "Dock reopen must restore window after direct close()")
    }

    private static func makeTonePCMSampleBuffer(startTime: CMTime, durationSeconds: Double, frequencyHz: Double = 660.0, amplitude: Double = 0.25, sampleRate: Int = 48_000) -> CMSampleBuffer? {
        let frameCount = max(1, Int((durationSeconds * Double(sampleRate)).rounded()))
        var pcm = [Int16](repeating: 0, count: frameCount)
        for i in 0..<frameCount {
            let t = Double(i) / Double(sampleRate)
            pcm[i] = Int16((sin(2.0 * Double.pi * frequencyHz * t) * amplitude * 32767.0).rounded())
        }
        let data = pcm.withUnsafeBytes { Data($0) }
        return VaultSegmentWriter.makePCMSampleBuffer(pcmData: data, sampleCount: frameCount, startTime: startTime, sampleRate: sampleRate)
    }

    private static func verifyAudioClockSkewAndDeadMicDetection(in rootDir: URL, vault: VaultManager, externalDir: URL) throws {
        // 1. DigitalSilenceDetector must ignore real quiet-room noise (+/- 4 LSB) and trigger on >= 2.5s exact zeros
        let silenceDet = DigitalSilenceDetector(flatlineThresholdSeconds: 2.5)
        let quietRoom = [Int16](repeating: 3, count: 48_000 * 3)
        let quietFlag = quietRoom.withUnsafeBufferPointer { buf in
            silenceDet.observePCM16(buf.baseAddress!, count: buf.count, sampleRate: 48_000)
        }
        try check(!quietFlag, "Quiet room with non-zero thermal floor must NOT trigger dead-mic flatline")

        let twoSecZeros = [Int16](repeating: 0, count: 48_000 * 2)
        let notYetFlag = twoSecZeros.withUnsafeBufferPointer { buf in
            silenceDet.observePCM16(buf.baseAddress!, count: buf.count, sampleRate: 48_000)
        }
        try check(!notYetFlag, "2.0s of exact zeros should not trigger 2.5s flatline detector yet")

        let oneMoreSecZeros = [Int16](repeating: 0, count: 48_000)
        let flatlineFlag = oneMoreSecZeros.withUnsafeBufferPointer { buf in
            silenceDet.observePCM16(buf.baseAddress!, count: buf.count, sampleRate: 48_000)
        }
        try check(flatlineFlag, "3.0s of exact digital zeros MUST trigger dead-mic flatline detection")

        // 2. Record a clip where audio PTS starts on a completely skewed epoch (-12.5s behind video PTS!)
        // AND suffers a 0.6s mid-clip stall (triggering the silence watchdog) before resuming real 660Hz audio.
        // Verify real non-zero audio survives into the exported MP4!
        let clipFileWriter = try vault.createClipWriter(width: 640, height: 360, hasAudio: true)
        let segWriter = try VaultSegmentWriter(clipWriter: clipFileWriter, width: 640, height: 360, hasAudio: true)
        let clipURL = segWriter.fileURL

        let fps = 30
        let totalFrames = 90 // 3.0s
        let videoBaseSec = 100.0
        let skewedAudioBaseSec = 87.5 // 12.5 seconds behind video clock!

        for frameIdx in 0..<totalFrames {
            let t = Double(frameIdx) / Double(fps)
            let vPTS = CMTime(seconds: videoBaseSec + t, preferredTimescale: 600)
            if let vBuf = makeSyntheticVideoBuffer(width: 640, height: 360, frameIndex: frameIdx, pts: vPTS) {
                segWriter.appendVideoSampleBuffer(vBuf)
            }
            // Simulate a 0.6s audio stall between t=0.6s and t=1.2s, then real tone resumes!
            let inStall = (t >= 0.6 && t < 1.2)
            if !inStall && frameIdx % 3 == 0 {
                let aPTS = CMTime(seconds: skewedAudioBaseSec + t, preferredTimescale: 48_000)
                if let aBuf = makeTonePCMSampleBuffer(startTime: aPTS, durationSeconds: 0.10) {
                    segWriter.appendAudioSampleBuffer(aBuf)
                }
            }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.012))
        }
        segWriter.stopAndFinalizeSynchronously(timeoutSeconds: 4.0)

        let exportedToneMP4 = try vault.exportClipToDirectory(clipURL: clipURL, directoryURL: externalDir)
        let asset = AVURLAsset(url: exportedToneMP4)
        let loadSem = DispatchSemaphore(value: 0)
        var loadedAudioTracks: [AVAssetTrack] = []
        Task {
            loadedAudioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
            loadSem.signal()
        }
        _ = loadSem.wait(timeout: .now() + 5.0)
        let audioTracks = loadedAudioTracks
        try check(!audioTracks.isEmpty, "Skewed-clock clip must preserve an AAC audio track")

        // Decode audio track via AVAssetReader and verify non-zero audio energy survived!
        let assetReader = try AVAssetReader(asset: asset)
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let trackOut = AVAssetReaderTrackOutput(track: audioTracks[0], outputSettings: outputSettings)
        assetReader.add(trackOut)
        try check(assetReader.startReading(), "AVAssetReader failed to start decoding skewed-clock clip audio")

        var peakAbs: Int32 = 0
        var totalDecodedSamples = 0
        while let sb = trackOut.copyNextSampleBuffer() {
            if let extracted = AudioSampleExtractor.extractMonoPCM16(from: sb) {
                totalDecodedSamples += extracted.samples.count
                for s in extracted.samples {
                    let a = abs(Int32(s))
                    if a > peakAbs { peakAbs = a }
                }
            }
        }
        try check(totalDecodedSamples > 48_000 && peakAbs > 2000,
                  "Real microphone audio must survive skewed clocks & watchdog recovery (samples=\(totalDecodedSamples), peak=\(peakAbs))")
        try? vault.secureDeleteClip(url: clipURL)
    }

    private static func verifySaveAndDeleteFromVault(vault: VaultManager, externalDir: URL) throws {
        let clipURL = try recordSyntheticClip(vault: vault, durationSeconds: 2.2, simulateHardPowerCut: false, hasAudio: false)
        let beforeCount = vault.countVaultClips()
        let savedMP4 = try vault.exportClipToDirectory(clipURL: clipURL, directoryURL: externalDir)
        let savedAttrs = try FileManager.default.attributesOfItem(atPath: savedMP4.path)
        let savedSize = (savedAttrs[.size] as? NSNumber)?.int64Value ?? 0
        try check(savedSize > 5_000, "Saved MP4 must be verified non-empty before removing vault clip")

        // Emulate Save & Next post-verification cleanup
        try vault.secureDeleteClip(url: clipURL)
        try check(!FileManager.default.fileExists(atPath: clipURL.path), "Vault clip must be removed after verified save")
        try check(FileManager.default.fileExists(atPath: savedMP4.path), "Saved external MP4 must remain intact on disk")
        try check(vault.countVaultClips() == beforeCount - 1, "Vault clip count must decrease by 1 after Save & Remove")
    }

    private static func verifyAutoPruneOldestClips(in rootDir: URL) throws {
        let pruneVaultDir = rootDir.appendingPathComponent("PruneVault", isDirectory: true)
        try? FileManager.default.removeItem(at: pruneVaultDir)
        let pVault = VaultManager(customVaultDirectory: pruneVaultDir)
        try pVault.initializeVault(password: "prune-pass-2026")
        try check(!pVault.isUnlocked, "Prune test vault must stay LOCKED (proving pruning works while locked)")

        // Record 3 clips sequentially so clip1 < clip2 < clip3 in creation time
        let clip1 = try recordSyntheticClip(vault: pVault, durationSeconds: 2.1, simulateHardPowerCut: false, hasAudio: false)
        Thread.sleep(forTimeInterval: 0.05)
        let clip2 = try recordSyntheticClip(vault: pVault, durationSeconds: 2.1, simulateHardPowerCut: false, hasAudio: false)
        Thread.sleep(forTimeInterval: 0.05)
        let clip3 = try recordSyntheticClip(vault: pVault, durationSeconds: 2.1, simulateHardPowerCut: false, hasAudio: false)
        try check(pVault.countVaultClips() == 3, "Expected 3 clips before pruning")

        // Protect clip3 (as if active recording) and request freeing >= 1 byte -> MUST delete clip1 (oldest) first!
        let res1 = pVault.pruneOldestClipsToFreeSpace(targetFreeBytes: 0, excludingURLs: [clip3], minBytesToFree: 1)
        try check(res1.deletedCount == 1, "Expected exactly 1 oldest clip deleted (got \(res1.deletedCount))")
        try check(!FileManager.default.fileExists(atPath: clip1.path), "Oldest clip (#1) must be deleted first")
        try check(FileManager.default.fileExists(atPath: clip2.path), "Clip #2 must still exist")
        try check(FileManager.default.fileExists(atPath: clip3.path), "Protected active clip (#3) must never be deleted")

        // Request freeing huge space while still protecting clip3 -> must delete clip2 and STOP before touching clip3!
        let res2 = pVault.pruneOldestClipsToFreeSpace(targetFreeBytes: 0, excludingURLs: [clip3], minBytesToFree: 500_000_000)
        try check(res2.deletedCount == 1, "Expected clip #2 deleted and protected clip #3 preserved (got \(res2.deletedCount))")
        try check(!FileManager.default.fileExists(atPath: clip2.path), "Clip #2 should be pruned next")
        try check(FileManager.default.fileExists(atPath: clip3.path), "Protected active clip (#3) MUST survive aggressive prune")
    }

    private static func verifyDelayedHoverTooltipAndDefaults(in rootDir: URL) throws {
        // 1. Verify 1.0s delayed hover tooltip state machine
        let sm = DelayedTooltipStateMachine(delaySeconds: 1.0)
        let t0 = Date(timeIntervalSince1970: 1_000.0)
        sm.hoverEntered(id: "player.autoNext", text: "Auto-Next test", at: t0)
        try check(!sm.evaluate(at: t0.addingTimeInterval(0.40)).visible, "Tooltip must stay hidden at 0.40s")
        try check(!sm.evaluate(at: t0.addingTimeInterval(0.95)).visible, "Tooltip must stay hidden at 0.95s")
        let shown = sm.evaluate(at: t0.addingTimeInterval(1.05))
        try check(shown.visible && shown.id == "player.autoNext", "Tooltip must appear silently after 1.0s hover")
        sm.cancelOnInteraction()
        try check(!sm.evaluate(at: t0.addingTimeInterval(2.0)).visible, "Tooltip must hide immediately upon click/interaction")

        // 2. Verify defaults: Auto-Next defaults to ON, Delete Oldest When Full defaults to OFF
        let defaults = UserDefaults.standard
        let savedAutoNext = defaults.object(forKey: "MaxWatch.AutoNextEnabled")
        let savedAutoPrune = defaults.object(forKey: "MaxWatch.AutoPruneOldestOnLowDisk")
        defaults.removeObject(forKey: "MaxWatch.AutoNextEnabled")
        defaults.removeObject(forKey: "MaxWatch.AutoPruneOldestOnLowDisk")
        defer {
            if let v = savedAutoNext { defaults.set(v, forKey: "MaxWatch.AutoNextEnabled") }
            else { defaults.removeObject(forKey: "MaxWatch.AutoNextEnabled") }
            if let v = savedAutoPrune { defaults.set(v, forKey: "MaxWatch.AutoPruneOldestOnLowDisk") }
            else { defaults.removeObject(forKey: "MaxWatch.AutoPruneOldestOnLowDisk") }
        }
        let freshVaultDir = rootDir.appendingPathComponent("DefaultsCheckVault", isDirectory: true)
        let freshCtrl = AppController(customVaultDirectory: freshVaultDir)
        try check(freshCtrl.isAutoNextEnabledForTesting == true, "Auto-Next MUST default to ON (true)")
        try check(freshCtrl.isAutoPruneOldestEnabledForTesting == false, "Delete Oldest When Full MUST default to OFF (false)")
    }

    private static func verifyFastClipListing(vault: VaultManager) throws {
        let summaries = vault.listSummaries()
        try check(!summaries.isEmpty, "Expected remaining finalized clip in vault for O(1) listing verification")
        for s in summaries where s.cleanlyFinalized {
            try check(s.estimatedDurationSeconds > 0.1, "Cleanly finalized clip must report valid duration from O(1) fast scan")
            try check(s.validChunkCount >= 2, "Cleanly finalized clip must validate init + first media chunk")
        }
    }

    private static func verifyDetachedAsyncFinalizeMultiClip(in rootDir: URL) throws {
        // Reproduces AppController.stopCurrentRecordingClip() dropping its ONLY strong reference
        // (`activeSegmentWriter = nil`) immediately after calling `active.stopAndFinalize { ... }`!
        let multiDir = rootDir.appendingPathComponent("DetachedMultiClipVault", isDirectory: true)
        try? FileManager.default.removeItem(at: multiDir)
        let v = VaultManager(customVaultDirectory: multiDir)
        try v.initializeVault(password: "multi-clip-test-1234")
        try check(!v.isUnlocked, "DetachedMultiClipVault must start locked")

        var finalizingSet: Set<URL> = []
        let durations: [Double] = [0.6, 1.5, 1.5]
        var recordedURLs: [URL] = []

        for clipIdx in 0..<durations.count {
            let dur = durations[clipIdx]
            let fps = 30
            let totalFrames = Int((dur * Double(fps)).rounded())
            let sem = DispatchSemaphore(value: 0)
            var callbackFired = false
            var callbackErr: Error?
            var clipURL: URL!

            do {
                let cw = try v.createClipWriter(width: 640, height: 360, hasAudio: true)
                var detachedWriter: VaultSegmentWriter? = try VaultSegmentWriter(
                    clipWriter: cw,
                    width: 640,
                    height: 360,
                    hasAudio: true
                )
                clipURL = detachedWriter!.fileURL
                recordedURLs.append(clipURL)
                finalizingSet.insert(clipURL.standardizedFileURL)

                for f in 0..<totalFrames {
                    let t = Double(f) / Double(fps)
                    let pts = CMTime(value: CMTimeValue(f), timescale: CMTimeScale(fps))
                    if let vBuf = makeSyntheticVideoBuffer(width: 640, height: 360, frameIndex: f + clipIdx * 10, pts: pts) {
                        detachedWriter?.appendVideoSampleBuffer(vBuf)
                    }
                    if f % 3 == 0,
                       let aBuf = makeTonePCMSampleBuffer(startTime: CMTime(seconds: t, preferredTimescale: 48_000), durationSeconds: 0.10) {
                        detachedWriter?.appendAudioSampleBuffer(aBuf)
                    }
                    RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.010))
                }

                // Trigger stopAndFinalize and IMMEDIATELY drop the caller's only strong reference!
                let active = detachedWriter!
                detachedWriter = nil
                active.stopAndFinalize { finishedURL, _, err in
                    finalizingSet.remove(finishedURL.standardizedFileURL)
                    callbackErr = err
                    callbackFired = true
                    sem.signal()
                }
            }

            let waitRes = sem.wait(timeout: .now() + 5.0)
            try check(waitRes == .success && callbackFired,
                      "Detached stopAndFinalize completion MUST fire even after caller drops strong reference (clip #\(clipIdx + 1))")
            try check(callbackErr == nil,
                      "Detached stopAndFinalize failed on clip #\(clipIdx + 1): \(callbackErr?.localizedDescription ?? "")")
            try check(finalizingSet.isEmpty, "finalizingSet must be empty immediately after clip #\(clipIdx + 1) finishes")
        }

        // Immediately unlock and list ALL 3 clips without any app restart!
        try v.unlock(password: "multi-clip-test-1234")
        let summaries = v.listSummaries(excludeActiveURLs: finalizingSet)
        try check(summaries.count == 3, "Expected all 3 multi-clip recordings immediately available (got \(summaries.count))")
        for (i, s) in summaries.enumerated() {
            try check(s.cleanlyFinalized, "Clip #\(i + 1) must be cleanly finalized (cleanlyFinalized == true)")
            let rdr = try v.openClipReader(url: s.url)
            try check(rdr.mediaFragmentCount >= 1, "Clip #\(i + 1) must contain >= 1 playable encrypted media fragment")
        }
        v.lock()
    }

    private static func makeMotionSceneVideoBuffer(width: Int, height: Int, lumaFill: UInt8, stripePhase: Int, pts: CMTime) -> CMSampleBuffer? {
        var pbOpt: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any]]
        guard CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            attrs as CFDictionary,
            &pbOpt
        ) == kCVReturnSuccess, let pb = pbOpt else {
            return nil
        }

        CVPixelBufferLockBaseAddress(pb, [])
        if let baseY = CVPixelBufferGetBaseAddressOfPlane(pb, 0) {
            let bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
            memset(baseY, Int32(lumaFill), bpr * height)
            if stripePhase >= 0 {
                // Draw a moving bright vertical band covering ~25% of frame width so motion crosses > 10%
                let ptr = baseY.assumingMemoryBound(to: UInt8.self)
                let bandW = width / 4
                let startX = (stripePhase * 40) % max(1, width - bandW)
                for r in 0..<height {
                    let row = r * bpr
                    for c in startX..<(startX + bandW) {
                        ptr[row + c] = 220
                    }
                }
            }
        }
        if let baseUV = CVPixelBufferGetBaseAddressOfPlane(pb, 1) {
            let bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
            memset(baseUV, 128, bpr * (height / 2))
        }
        CVPixelBufferUnlockBaseAddress(pb, [])

        var fmtDesc: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pb,
            formatDescriptionOut: &fmtDesc
        ) == noErr, let fmt = fmtDesc else {
            return nil
        }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var sb: CMSampleBuffer?
        let st = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pb,
            formatDescription: fmt,
            sampleTiming: &timing,
            sampleBufferOut: &sb
        )
        return st == noErr ? sb : nil
    }

    private static func decodePeakAudioAbs(fromMP4 url: URL) throws -> (samples: Int, peakAbs: Int32) {
        let asset = AVURLAsset(url: url)
        let loadSem = DispatchSemaphore(value: 0)
        var loadedAudioTracks: [AVAssetTrack] = []
        Task {
            loadedAudioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
            loadSem.signal()
        }
        _ = loadSem.wait(timeout: .now() + 5.0)
        try check(!loadedAudioTracks.isEmpty, "Exported MP4 \(url.lastPathComponent) must contain an AAC audio track")

        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: loadedAudioTracks[0], outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ])
        reader.add(out)
        try check(reader.startReading(), "AVAssetReader failed to start on \(url.lastPathComponent)")

        var totalSamples = 0
        var peakAbs: Int32 = 0
        while let sb = out.copyNextSampleBuffer() {
            if let extracted = AudioSampleExtractor.extractMonoPCM16(from: sb) {
                totalSamples += extracted.samples.count
                for s in extracted.samples {
                    let a = abs(Int32(s))
                    if a > peakAbs { peakAbs = a }
                }
            }
        }
        return (totalSamples, peakAbs)
    }

    private static func verifyAppControllerEndToEndMotionStopPlayMultiClip(in rootDir: URL, externalDir: URL) throws {
        // Part A: Verify skewed pre-roll audio clock (+1200s ahead of video PTS) aligns cleanly without stalling!
        let skewDir = rootDir.appendingPathComponent("SkewPreRollVault", isDirectory: true)
        try? FileManager.default.removeItem(at: skewDir)
        let skewVault = VaultManager(customVaultDirectory: skewDir)
        try skewVault.initializeVault(password: "skew-preroll-2026")
        do {
            let cw = try skewVault.createClipWriter(width: 640, height: 360, hasAudio: true)
            let sw = try VaultSegmentWriter(clipWriter: cw, width: 640, height: 360, hasAudio: true)
            let vBase = 500.0
            let aBase = 1700.0 // +1200 seconds ahead of video clock!
            var preV: [PreRollVideoFrame] = []
            var preA: [PreRollAudioChunk] = []
            let yData = Data(repeating: 90, count: 640 * 360)
            let uvData = Data(repeating: 128, count: 640 * 180)
            for i in 0..<24 {
                let t = Double(i) / 30.0
                preV.append(PreRollVideoFrame(
                    width: 640,
                    height: 360,
                    yPlane: yData,
                    uvPlane: uvData,
                    pts: CMTime(seconds: vBase + t, preferredTimescale: 600),
                    captureDate: Date()
                ))
            }
            for i in 0..<8 {
                let t = Double(i) * 0.10
                var pcm = [Int16](repeating: 0, count: 4800)
                for s in 0..<4800 {
                    pcm[s] = Int16((sin(2.0 * Double.pi * 660.0 * Double(s) / 48_000.0) * 0.28 * 32767.0).rounded())
                }
                let pData = pcm.withUnsafeBytes { Data($0) }
                preA.append(PreRollAudioChunk(
                    pcmData: pData,
                    sampleCount: 4800,
                    pts: CMTime(seconds: aBase + t, preferredTimescale: 48_000)
                ))
            }
            sw.appendPreRoll(videoFrames: preV, audioChunks: preA)
            for f in 24..<75 {
                let t = Double(f) / 30.0
                if let vb = makeSyntheticVideoBuffer(width: 640, height: 360, frameIndex: f, pts: CMTime(seconds: vBase + t, preferredTimescale: 600)) {
                    sw.appendVideoSampleBuffer(vb)
                }
                if f % 3 == 0,
                   let ab = makeTonePCMSampleBuffer(startTime: CMTime(seconds: aBase + t, preferredTimescale: 48_000), durationSeconds: 0.10) {
                    sw.appendAudioSampleBuffer(ab)
                }
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.010))
            }
            sw.stopAndFinalizeSynchronously(timeoutSeconds: 4.0)
            try skewVault.unlock(password: "skew-preroll-2026")
            let sums = skewVault.listSummaries()
            try check(sums.count == 1 && sums[0].cleanlyFinalized,
                      "Skewed +1200s pre-roll audio clip must flush and finalize cleanly (got \(sums.count))")
            let expURL = try skewVault.exportClipToDirectory(clipURL: sums[0].url, directoryURL: externalDir)
            let stats = try decodePeakAudioAbs(fromMP4: expURL)
            try check(stats.samples > 48_000 && stats.peakAbs > 2000,
                      "Skewed pre-roll clip must preserve audible audio (samples=\(stats.samples), peak=\(stats.peakAbs))")
            skewVault.lock()
        }

        // Part B: Full AppController E2E -> Arm -> Warmup -> Motion Trigger -> Play All WHILE recording (with 10Hz UI ticks)
        // -> Back-to-back Clip #2 -> Stop -> Immediate (0ms) Play All while finalizing -> Save & Remove from Vault!
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)

        let e2eDir = rootDir.appendingPathComponent("AppControllerE2EVault", isDirectory: true)
        try? FileManager.default.removeItem(at: e2eDir)
        let ctrl = AppController(customVaultDirectory: e2eDir)
        ctrl.buildUIForLifecycleTesting()
        defer { ctrl.teardownUIForLifecycleTesting() }

        let pw = "e2e-controller-pass-2026"
        try ctrl.vault.initializeVault(password: pw)
        ctrl.configureSyntheticCaptureForTesting(width: 640, height: 360, hasAudio: true)

        func pumpMain(seconds: Double, tickUI: Bool = true) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                RunLoop.main.run(until: Date().addingTimeInterval(0.015))
                if tickUI {
                    ctrl.tickUITimerForTesting()
                }
            }
        }

        var timelineSec = 10.0

        func feedFrames(count: Int, moving: Bool, startPhase: Int = 0) {
            for i in 0..<count {
                let vPTS = CMTime(seconds: timelineSec, preferredTimescale: 600)
                if let vb = makeMotionSceneVideoBuffer(
                    width: 640,
                    height: 360,
                    lumaFill: 70,
                    stripePhase: moving ? (startPhase + i) : -1,
                    pts: vPTS
                ) {
                    ctrl.feedSyntheticVideoForTesting(vb)
                }
                if i % 3 == 0 {
                    let aPTS = CMTime(seconds: timelineSec, preferredTimescale: 48_000)
                    if let ab = makeTonePCMSampleBuffer(startTime: aPTS, durationSeconds: 0.10) {
                        ctrl.feedSyntheticAudioForTesting(ab)
                    }
                }
                timelineSec += 1.0 / 30.0
                RunLoop.main.run(until: Date().addingTimeInterval(0.012))
            }
        }

        // --- Clip #1: Arm -> Warmup (motion must NOT trigger yet) -> Motion Trigger -> Play All directly while recording! ---
        ctrl.armForTesting(warmupSeconds: 0.25)
        feedFrames(count: 6, moving: true, startPhase: 0) // ~0.08s during warmup
        try check(!ctrl.isRecordingClipForTesting, "Motion during warmup window must NOT start recording prematurely")

        pumpMain(seconds: 0.24, tickUI: true) // Warmup finishes
        feedFrames(count: 15, moving: true, startPhase: 10) // Crosses >1.25% on >=2 consecutive 10Hz ticks!
        pumpMain(seconds: 0.08, tickUI: true)
        try check(ctrl.isRecordingClipForTesting, "Motion after warmup MUST trigger AppController recording")

        // Record ~1.4s of live video + 660Hz audio
        feedFrames(count: 42, moving: false)

        // Unlock vault while still in Live Camera mode (isInPlayerMode == false) and recording,
        // then IMMEDIATELY invoke Play All while pumping onUITimerTick()!
        // Previously, stopCurrentRecordingClip() + onUITimerTick() re-locked the vault before Play All started!
        try ctrl.vault.unlock(password: pw)
        ctrl.playAllUnlockedForTesting()

        let wait1Deadline = Date().addingTimeInterval(5.0)
        while (ctrl.isRecordingClipForTesting || ctrl.isFinalizingAnyClipForTesting || ctrl.unlockedClipCountForTesting < 1)
                && Date() < wait1Deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            ctrl.tickUITimerForTesting()
        }
        try check(ctrl.vault.isUnlocked, "Vault MUST remain unlocked when Play All seals an active recording")
        try check(ctrl.unlockedClipCountForTesting == 1,
                  "Play All during active recording MUST immediately show Clip #1 (got \(ctrl.unlockedClipCountForTesting))")
        try check(ctrl.currentClipIndexForTesting == 0, "Play All must load Clip #1 at index 0")

        // --- Clip #2: Arm again -> Motion Trigger -> Click STOP -> Immediately (0ms) click Play All while finalizing! ---
        ctrl.armForTesting(warmupSeconds: 0.20)
        try check(!ctrl.vault.isUnlocked, "Re-arming MUST lock the vault")
        pumpMain(seconds: 0.24, tickUI: true)
        feedFrames(count: 15, moving: true, startPhase: 25)
        pumpMain(seconds: 0.08, tickUI: true)
        try check(ctrl.isRecordingClipForTesting, "Second arm cycle MUST trigger Clip #2 recording")
        feedFrames(count: 42, moving: false)

        // Press Stop, then IMMEDIATELY (0ms delay!) unlock & press Play All while Clip #2 is mid-finalization!
        ctrl.disarmAndStopForTesting()
        try ctrl.vault.unlock(password: pw)
        ctrl.playAllUnlockedForTesting()

        let wait2Deadline = Date().addingTimeInterval(5.0)
        while (ctrl.isFinalizingAnyClipForTesting || ctrl.unlockedClipCountForTesting < 2)
                && Date() < wait2Deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            ctrl.tickUITimerForTesting()
        }
        try check(ctrl.vault.isUnlocked, "Vault MUST stay unlocked across Stop -> immediate Play All finalization")
        try check(ctrl.unlockedClipCountForTesting == 2,
                  "Stop -> immediate Play All MUST show BOTH Clip #1 and Clip #2 with zero restart (got \(ctrl.unlockedClipCountForTesting))")

        // --- Save & Remove Clip #1 through AppController and verify audible audio + vault cleanup ---
        let savedClip1URL = try ctrl.saveAndRemoveCurrentClipForTesting(toDirectory: externalDir)
        let audioCheck = try decodePeakAudioAbs(fromMP4: savedClip1URL)
        try check(audioCheck.samples > 40_000 && audioCheck.peakAbs > 2000,
                  "AppController E2E saved clip MUST contain audible recorded audio (samples=\(audioCheck.samples), peak=\(audioCheck.peakAbs))")
        try check(ctrl.unlockedClipCountForTesting == 1,
                  "Save & Remove MUST immediately remove Clip #1 from vault leaving 1 clip (got \(ctrl.unlockedClipCountForTesting))")
    }
}

private final class MockDisplayBrightnessBackend: DisplayBrightnessBackend {
    var currentBrightness: Float

    init(initialBrightness: Float) {
        self.currentBrightness = initialBrightness
    }

    func snapshotBrightnessByDisplay() -> [UInt32: Float] {
        return [1: currentBrightness]
    }

    func setAllDisplaysBrightness(_ level: Float) {
        currentBrightness = max(0.0, min(1.0, level))
    }

    func restoreBrightnessByDisplay(_ saved: [UInt32: Float]) {
        if let v = saved[1] {
            currentBrightness = v
        }
    }
}
