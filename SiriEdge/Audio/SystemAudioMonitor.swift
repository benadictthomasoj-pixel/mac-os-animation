import Foundation
import ScreenCaptureKit
import CoreMedia
import CoreAudio
import AudioToolbox
import os.log

private let logger = Logger(subsystem: "com.antigravity.SiriEdge", category: "SystemAudioMonitor")

/// Manages low-overhead native system audio capture for local Music Mode analysis.
/// Uses Core Audio Process Taps on macOS 14.2+ (no Screen Recording permission required),
/// with ScreenCaptureKit fallback on macOS 13.0–14.1.
/// Strictly captures system audio output locally (never microphone, zero recording/storage).
public final class SystemAudioMonitor: NSObject, SCStreamOutput, SCStreamDelegate {
    public static let shared = SystemAudioMonitor()
    
    /// Returns true when system audio capture is available on this OS / permission state.
    public static var isSystemAudioAvailable: Bool {
        if #available(macOS 14.2, *) {
            return true
        }
        return CGPreflightScreenCaptureAccess()
    }
    
    private let audioQueue = DispatchQueue(label: "com.antigravity.SiriEdge.audioQueue", qos: .userInteractive)
    
    // Core Audio Process Tap state (macOS 14.2+)
    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggregateDeviceID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private var monoScratchBuffer: [Float] = Array(repeating: 0.0, count: 8192)
    private var tapChannelCount: UInt32 = 2
    
    // ScreenCaptureKit fallback state (macOS < 14.2)
    private var stream: SCStream?
    
    public private(set) var isMonitoring: Bool = false
    private var isStarting: Bool = false
    
    private override init() {
        super.init()
    }
    
    deinit {
        stopMonitoring()
    }
    
    /// Starts low-cost system audio capture if Music Mode is enabled.
    public func startMonitoring() {
        guard !isMonitoring, !isStarting else { return }
        
        if #available(macOS 14.2, *) {
            startCoreAudioTap()
        } else {
            startScreenCaptureKit()
        }
    }
    
    /// Stops system audio capture and tears down stream/tap for 0% CPU when Music Mode is off.
    public func stopMonitoring() {
        stopCoreAudioTap()
        stopScreenCaptureKit()
    }
    
    // MARK: - Core Audio Process Tap (macOS 14.2+)
    
    @available(macOS 14.2, *)
    private func startCoreAudioTap() {
        isStarting = true
        print("[AUDIO] Starting Core Audio Process Tap")
        
        let tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        tapDesc.muteBehavior = .unmuted
        tapDesc.name = "SiriEdgeSystemAudioTap"
        
        var newTapID: AudioObjectID = kAudioObjectUnknown
        var err = AudioHardwareCreateProcessTap(tapDesc, &newTapID)
        guard err == noErr, newTapID != kAudioObjectUnknown else {
            isStarting = false
            print("[AUDIO] AudioHardwareCreateProcessTap failed: \(err)")
            logger.error("AudioHardwareCreateProcessTap failed: \(err)")
            return
        }
        self.tapID = newTapID
        
        // Query tap UID safely
        var uidUnmanaged: Unmanaged<CFString>?
        var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var uidAddr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        err = withUnsafeMutablePointer(to: &uidUnmanaged) { ptr in
            AudioObjectGetPropertyData(newTapID, &uidAddr, 0, nil, &uidSize, ptr)
        }
        guard err == noErr, let tapUID = uidUnmanaged?.takeRetainedValue() as String? else {
            isStarting = false
            print("[AUDIO] Failed to read kAudioTapPropertyUID: \(err)")
            logger.error("Failed to read kAudioTapPropertyUID: \(err)")
            stopCoreAudioTap()
            return
        }
        
        // Query tap stream format so we know channel count
        var asbd = AudioStreamBasicDescription()
        var asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var fmtAddr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(newTapID, &fmtAddr, 0, nil, &asbdSize, &asbd) == noErr, asbd.mChannelsPerFrame > 0 {
            self.tapChannelCount = asbd.mChannelsPerFrame
        } else {
            self.tapChannelCount = 2
        }
        
        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "SiriEdgeAudioAggregate",
            kAudioAggregateDeviceUIDKey: "com.antigravity.SiriEdge.tap.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapUID,
                    kAudioSubTapDriftCompensationKey: true
                ]
            ]
        ]
        
        var newAggID: AudioObjectID = kAudioObjectUnknown
        err = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &newAggID)
        guard err == noErr, newAggID != kAudioObjectUnknown else {
            isStarting = false
            print("[AUDIO] AudioHardwareCreateAggregateDevice failed: \(err)")
            logger.error("AudioHardwareCreateAggregateDevice failed: \(err)")
            stopCoreAudioTap()
            return
        }
        self.aggregateDeviceID = newAggID
        
        var newIOProcID: AudioDeviceIOProcID?
        err = AudioDeviceCreateIOProcIDWithBlock(&newIOProcID, newAggID, audioQueue) { [weak self] _, inInputData, _, _, _ in
            self?.handleCoreAudioBuffer(inInputData)
        }
        guard err == noErr, let proc = newIOProcID else {
            isStarting = false
            print("[AUDIO] AudioDeviceCreateIOProcIDWithBlock failed: \(err)")
            logger.error("AudioDeviceCreateIOProcIDWithBlock failed: \(err)")
            stopCoreAudioTap()
            return
        }
        self.ioProcID = proc
        
        err = AudioDeviceStart(newAggID, proc)
        isStarting = false
        if err != noErr {
            print("[AUDIO] AudioDeviceStart failed: \(err)")
            logger.error("AudioDeviceStart failed: \(err)")
            stopCoreAudioTap()
            return
        }
        
        self.isMonitoring = true
        print("[AUDIO] Core Audio Process Tap started (channels=\(self.tapChannelCount))")
        logger.info("Core Audio Process Tap started successfully")
    }
    
    private func handleCoreAudioBuffer(_ bufferListPtr: UnsafePointer<AudioBufferList>) {
        let settings = EdgeSettings.shared
        guard settings.isMusicModeEnabled else {
            DispatchQueue.main.async { [weak self] in
                self?.stopMonitoring()
            }
            return
        }
        
        let bufList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: bufferListPtr))
        guard !bufList.isEmpty else { return }
        
        var frameCount = 0
        
        if bufList.count == 1 {
            let buf = bufList[0]
            guard let rawData = buf.mData else { return }
            let channels = max(1, Int(buf.mNumberChannels))
            let totalFloats = Int(buf.mDataByteSize) / MemoryLayout<Float>.size
            frameCount = totalFloats / channels
            guard frameCount > 0 else { return }
            
            ensureScratchCapacity(frameCount)
            let samples = rawData.assumingMemoryBound(to: Float.self)
            
            if channels == 1 {
                for i in 0..<frameCount {
                    monoScratchBuffer[i] = samples[i]
                }
            } else {
                let invChannels = 1.0 / Float(channels)
                for i in 0..<frameCount {
                    var sum: Float = 0.0
                    let base = i * channels
                    for c in 0..<channels {
                        sum += samples[base + c]
                    }
                    monoScratchBuffer[i] = sum * invChannels
                }
            }
        } else {
            // Non-interleaved multi-buffer (e.g. L in bufList[0], R in bufList[1])
            let firstBuf = bufList[0]
            guard let firstData = firstBuf.mData else { return }
            frameCount = Int(firstBuf.mDataByteSize) / MemoryLayout<Float>.size
            guard frameCount > 0 else { return }
            
            ensureScratchCapacity(frameCount)
            let left = firstData.assumingMemoryBound(to: Float.self)
            
            if bufList.count >= 2, let secondData = bufList[1].mData {
                let right = secondData.assumingMemoryBound(to: Float.self)
                let rightFrames = Int(bufList[1].mDataByteSize) / MemoryLayout<Float>.size
                let n = min(frameCount, rightFrames)
                frameCount = n
                for i in 0..<n {
                    monoScratchBuffer[i] = (left[i] + right[i]) * 0.5
                }
            } else {
                for i in 0..<frameCount {
                    monoScratchBuffer[i] = left[i]
                }
            }
        }
        
        AudioEnergyAnalyzer.shared.process(
            samples: monoScratchBuffer,
            count: frameCount,
            reactivityMultiplier: settings.musicReactivityLevel.multiplier,
            beatMultiplier: settings.beatResponseLevel.multiplier
        )
    }
    
    private func ensureScratchCapacity(_ count: Int) {
        if monoScratchBuffer.count < count {
            monoScratchBuffer = Array(repeating: 0.0, count: max(count, 8192))
        }
    }
    
    private func stopCoreAudioTap() {
        let hadTap = (tapID != kAudioObjectUnknown) || (aggregateDeviceID != kAudioObjectUnknown) || (ioProcID != nil)
        
        if aggregateDeviceID != kAudioObjectUnknown, let proc = ioProcID {
            AudioDeviceStop(aggregateDeviceID, proc)
            AudioDeviceDestroyIOProcID(aggregateDeviceID, proc)
        }
        ioProcID = nil
        
        if aggregateDeviceID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = kAudioObjectUnknown
        }
        
        if tapID != kAudioObjectUnknown {
            if #available(macOS 14.2, *) {
                AudioHardwareDestroyProcessTap(tapID)
            }
            tapID = kAudioObjectUnknown
        }
        
        if hadTap {
            isMonitoring = false
            isStarting = false
            audioQueue.async {
                AudioEnergyAnalyzer.shared.reset()
            }
            logger.info("Core Audio Process Tap stopped (0% audio overhead)")
        }
    }
    
    // MARK: - ScreenCaptureKit Fallback (macOS 13.0–14.1)
    
    private func startScreenCaptureKit() {
        guard CGPreflightScreenCaptureAccess() else {
            print("[AUDIO] ScreenCapture access not granted; system audio capture unavailable.")
            logger.info("ScreenCapture access not granted; system audio capture unavailable.")
            return
        }
        
        isStarting = true
        print("[AUDIO] ScreenCaptureKit capture starting")
        
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { [weak self] content, error in
            guard let self = self else { return }
            self.isStarting = false
            
            if let error = error {
                logger.error("Failed to query SCShareableContent: \(error.localizedDescription)")
                return
            }
            
            guard let display = content?.displays.first else {
                logger.error("No active display found for audio capture filter")
                return
            }
            
            let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
            let config = SCStreamConfiguration()
            config.capturesAudio = true
            config.excludesCurrentProcessAudio = true
            config.sampleRate = 16000
            config.channelCount = 1
            config.width = 2
            config.height = 2
            config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
            config.queueDepth = 2
            
            do {
                let newStream = SCStream(filter: filter, configuration: config, delegate: self)
                try newStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: self.audioQueue)
                self.stream = newStream
                
                newStream.startCapture { [weak self] startError in
                    guard let self = self else { return }
                    if let startError = startError {
                        logger.error("SCStream start failed: \(startError.localizedDescription)")
                        self.stream = nil
                        self.isMonitoring = false
                    } else {
                        self.isMonitoring = true
                        logger.info("SystemAudioMonitor (SCK) started successfully")
                    }
                }
            } catch {
                logger.error("SCStream initialization failed: \(error.localizedDescription)")
                self.stream = nil
                self.isMonitoring = false
            }
        }
    }
    
    private func stopScreenCaptureKit() {
        guard stream != nil else { return }
        let oldStream = stream
        self.stream = nil
        self.isMonitoring = false
        self.isStarting = false
        
        oldStream?.stopCapture { [weak self] error in
            if let error = error {
                logger.warning("SCStream stop error: \(error.localizedDescription)")
            }
            self?.audioQueue.async {
                AudioEnergyAnalyzer.shared.reset()
            }
        }
    }
    
    // MARK: - SCStreamOutput
    
    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio else { return }
        
        let settings = EdgeSettings.shared
        guard settings.isMusicModeEnabled else {
            DispatchQueue.main.async { [weak self] in
                self?.stopMonitoring()
            }
            return
        }
        
        AudioEnergyAnalyzer.shared.process(
            sampleBuffer: sampleBuffer,
            reactivityMultiplier: settings.musicReactivityLevel.multiplier,
            beatMultiplier: settings.beatResponseLevel.multiplier
        )
    }
    
    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        logger.warning("SCStream didStopWithError: \(error.localizedDescription)")
        self.stream = nil
        self.isMonitoring = false
        AudioEnergyAnalyzer.shared.reset()
    }
}
