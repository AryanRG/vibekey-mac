// On-device speech helper for Vibe Key Agent Navigator.
// Strictly enforces:
// - Dedicated AU05 USB microphone capture (never alters macOS default input,
//   never falls back to built-in mic)
// - On-device Apple Speech recognition (no cloud uploads)
// - Zero permission prompts outside the explicit `authorize` subcommand
import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import Speech

private func authStatusString(_ status: AVAuthorizationStatus) -> String {
    switch status {
    case .authorized: return "authorized"
    case .notDetermined: return "notDetermined"
    case .denied: return "denied"
    case .restricted: return "restricted"
    @unknown default: return "unknown"
    }
}

private func speechStatusString(_ status: SFSpeechRecognizerAuthorizationStatus) -> String {
    switch status {
    case .authorized: return "authorized"
    case .notDetermined: return "notDetermined"
    case .denied: return "denied"
    case .restricted: return "restricted"
    @unknown default: return "unknown"
    }
}

private struct BundleInfo {
    let bundleId: String?
    let hasMicUsageDescription: Bool
    let hasSpeechUsageDescription: Bool

    var hasUsageDescriptions: Bool {
        hasMicUsageDescription && hasSpeechUsageDescription
    }
}

private func inspectBundle() -> BundleInfo {
    let info = Bundle.main.infoDictionary ?? [:]
    let bundleId = Bundle.main.bundleIdentifier
    let micDesc = (info["NSMicrophoneUsageDescription"] as? String)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let speechDesc = (info["NSSpeechRecognitionUsageDescription"] as? String)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return BundleInfo(
        bundleId: bundleId,
        hasMicUsageDescription: !micDesc.isEmpty,
        hasSpeechUsageDescription: !speechDesc.isEmpty
    )
}

private struct AU05InputDevice {
    let deviceID: AudioDeviceID
    let uid: String
    let name: String
    let modelUID: String
    let channels: Int
}

private enum AU05DiscoveryResult {
    case absent
    case ambiguous([AU05InputDevice])
    case unique(AU05InputDevice)
}

private func getAllAudioDevices() -> [AudioDeviceID] {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var dataSize: UInt32 = 0
    let sizeStatus = AudioObjectGetPropertyDataSize(
        AudioObjectID(kAudioObjectSystemObject),
        &address,
        0,
        nil,
        &dataSize
    )
    guard sizeStatus == noErr, dataSize > 0 else {
        return []
    }
    let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
    var devices = [AudioDeviceID](repeating: 0, count: count)
    let dataStatus = AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject),
        &address,
        0,
        nil,
        &dataSize,
        &devices
    )
    guard dataStatus == noErr else {
        return []
    }
    return devices
}

private func getAudioDeviceInputChannelCount(_ deviceID: AudioDeviceID) -> Int {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyStreamConfiguration,
        mScope: kAudioDevicePropertyScopeInput,
        mElement: kAudioObjectPropertyElementMain
    )
    var dataSize: UInt32 = 0
    let sizeStatus = AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize)
    guard sizeStatus == noErr, dataSize > 0 else {
        return 0
    }
    let rawPtr = UnsafeMutableRawPointer.allocate(
        byteCount: Int(dataSize),
        alignment: MemoryLayout<AudioBufferList>.alignment
    )
    defer { rawPtr.deallocate() }

    let dataStatus = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, rawPtr)
    guard dataStatus == noErr else {
        return 0
    }
    let bufferListPtr = rawPtr.bindMemory(to: AudioBufferList.self, capacity: 1)
    let buffers = UnsafeMutableAudioBufferListPointer(bufferListPtr)
    var totalChannels = 0
    for buffer in buffers {
        totalChannels += Int(buffer.mNumberChannels)
    }
    return totalChannels
}

private func isAudioDeviceAlive(_ deviceID: AudioDeviceID) -> Bool {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyDeviceIsAlive,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var alive: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &alive)
    return status == noErr && alive != 0
}

private func getAudioDeviceTransportType(_ deviceID: AudioDeviceID) -> UInt32 {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyTransportType,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var transport: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transport)
    return status == noErr ? transport : 0
}

private func getAudioDeviceStringProperty(
    _ deviceID: AudioDeviceID,
    selector: AudioObjectPropertySelector
) -> String? {
    var address = AudioObjectPropertyAddress(
        mSelector: selector,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var cfStr: Unmanaged<CFString>? = nil
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    let status = withUnsafeMutablePointer(to: &cfStr) { ptr in
        AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, ptr)
    }
    guard status == noErr, let unmanaged = cfStr else {
        return nil
    }
    return unmanaged.takeRetainedValue() as String
}

private func discoverAU05Input() -> AU05DiscoveryResult {
    var matches: [AU05InputDevice] = []
    for deviceID in getAllAudioDevices() {
        let channels = getAudioDeviceInputChannelCount(deviceID)
        guard channels > 0 else { continue }
        guard isAudioDeviceAlive(deviceID) else { continue }
        let transport = getAudioDeviceTransportType(deviceID)
        guard transport == kAudioDeviceTransportTypeUSB else { continue }
        let modelUID = getAudioDeviceStringProperty(deviceID, selector: kAudioDevicePropertyModelUID) ?? ""
        guard modelUID.uppercased().contains("FFF1:00DD") else { continue }
        let uid = getAudioDeviceStringProperty(deviceID, selector: kAudioDevicePropertyDeviceUID) ?? ""
        guard !uid.isEmpty else { continue }
        let name = getAudioDeviceStringProperty(deviceID, selector: kAudioDevicePropertyDeviceNameCFString) ?? ""
        matches.append(
            AU05InputDevice(
                deviceID: deviceID,
                uid: uid,
                name: name,
                modelUID: modelUID,
                channels: channels
            )
        )
    }

    if matches.isEmpty {
        return .absent
    } else if matches.count == 1 {
        return .unique(matches[0])
    } else {
        return .ambiguous(matches)
    }
}

private func normalizeLocaleID(_ raw: String) -> String {
    let base = raw.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: true).first.map(String.init) ?? raw
    return base.replacingOccurrences(of: "_", with: "-").trimmingCharacters(in: .whitespacesAndNewlines)
}

private func candidateLocaleIDs(requested: String?) -> [String] {
    if let req = requested?.trimmingCharacters(in: .whitespacesAndNewlines),
       !req.isEmpty,
       req.lowercased() != "auto" {
        return [normalizeLocaleID(req)]
    }

    var seen = Set<String>()
    var ordered: [String] = []
    func add(_ id: String) {
        let norm = normalizeLocaleID(id)
        if !norm.isEmpty && !seen.contains(norm) {
            seen.insert(norm)
            ordered.append(norm)
        }
    }

    add(Locale.current.identifier)
    add("en-IN")
    add("en-US")
    add("en-GB")

    let supported = SFSpeechRecognizer.supportedLocales()
        .map { normalizeLocaleID($0.identifier) }
        .sorted()
    for id in supported where id.lowercased().hasPrefix("en-") {
        add(id)
    }
    for id in supported {
        add(id)
    }
    return ordered
}

private struct LocaleSelection {
    let recognizer: SFSpeechRecognizer?
    let locale: String?
    let onDevice: Bool
    let isAvailable: Bool
}

private func selectOnDeviceRecognizer(requested: String?) -> LocaleSelection {
    var fallbackOnDevice: (SFSpeechRecognizer, String, Bool)? = nil
    var fallbackAny: String? = nil

    for id in candidateLocaleIDs(requested: requested) {
        guard let rec = SFSpeechRecognizer(locale: Locale(identifier: id)) else {
            continue
        }
        if fallbackAny == nil {
            fallbackAny = id
        }
        if rec.supportsOnDeviceRecognition {
            if rec.isAvailable {
                return LocaleSelection(
                    recognizer: rec,
                    locale: id,
                    onDevice: true,
                    isAvailable: true
                )
            }
            if fallbackOnDevice == nil {
                fallbackOnDevice = (rec, id, false)
            }
        }
    }

    if let fb = fallbackOnDevice {
        return LocaleSelection(
            recognizer: fb.0,
            locale: fb.1,
            onDevice: true,
            isAvailable: fb.2
        )
    }

    return LocaleSelection(
        recognizer: nil,
        locale: fallbackAny,
        onDevice: false,
        isAvailable: false
    )
}

private func emitJSON(_ object: [String: Any], exitCode: Int32 = 0) -> Never {
    if let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
       let str = String(data: data, encoding: .utf8) {
        FileHandle.standardOutput.write(Data((str + "\n").utf8))
    } else {
        FileHandle.standardOutput.write(Data("{\"ok\":false,\"error\":\"json_encode_failed\"}\n".utf8))
    }
    exit(exitCode)
}

private func buildCheckPayload(requestedLocale: String? = nil) -> [String: Any] {
    let bundle = inspectBundle()
    let audioStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    let speechStatus = SFSpeechRecognizer.authorizationStatus()
    let audioStr = authStatusString(audioStatus)
    let speechStr = speechStatusString(speechStatus)
    let selection = selectOnDeviceRecognizer(requested: requestedLocale)
    let discovery = discoverAU05Input()

    let au05InputPresent: Bool
    let au05InputAmbiguous: Bool
    let au05InputUid: Any
    let au05InputName: Any
    let au05InputModelUid: Any

    switch discovery {
    case .absent:
        au05InputPresent = false
        au05InputAmbiguous = false
        au05InputUid = NSNull()
        au05InputName = NSNull()
        au05InputModelUid = NSNull()
    case .ambiguous:
        au05InputPresent = true
        au05InputAmbiguous = true
        au05InputUid = NSNull()
        au05InputName = NSNull()
        au05InputModelUid = NSNull()
    case .unique(let device):
        au05InputPresent = true
        au05InputAmbiguous = false
        au05InputUid = device.uid
        au05InputName = device.name
        au05InputModelUid = device.modelUID
    }

    let reason: String
    if !bundle.hasUsageDescriptions {
        reason = "missing_usage_descriptions"
    } else if audioStatus == .denied || audioStatus == .restricted ||
        speechStatus == .denied || speechStatus == .restricted {
        reason = "permission_denied"
    } else if audioStatus != .authorized {
        reason = "audio_permission_required"
    } else if speechStatus != .authorized {
        reason = "speech_permission_required"
    } else if !selection.onDevice || !selection.isAvailable {
        reason = "on_device_unavailable"
    } else if au05InputAmbiguous {
        reason = "au05_mic_ambiguous"
    } else if !au05InputPresent {
        reason = "au05_mic_absent"
    } else {
        reason = "ready"
    }

    let available = bundle.hasUsageDescriptions &&
        audioStatus == .authorized &&
        speechStatus == .authorized &&
        selection.onDevice &&
        selection.isAvailable &&
        au05InputPresent &&
        !au05InputAmbiguous

    return [
        "available": available,
        "bundleId": bundle.bundleId ?? NSNull(),
        "hasMicUsageDescription": bundle.hasMicUsageDescription,
        "hasSpeechUsageDescription": bundle.hasSpeechUsageDescription,
        "audioAuth": audioStr,
        "speechAuth": speechStr,
        "onDevice": selection.onDevice,
        "locale": selection.locale ?? NSNull(),
        "isAvailable": selection.isAvailable,
        "au05InputPresent": au05InputPresent,
        "au05InputAmbiguous": au05InputAmbiguous,
        "au05InputUid": au05InputUid,
        "au05InputName": au05InputName,
        "au05InputModelUid": au05InputModelUid,
        "reason": reason,
    ]
}

private func runCheck() -> Never {
    let payload = buildCheckPayload()
    emitJSON(payload, exitCode: 0)
}

private func runAuthorize() -> Never {
    let bundle = inspectBundle()
    if !bundle.hasUsageDescriptions {
        emitJSON([
            "ok": false,
            "available": false,
            "reason": "missing_usage_descriptions",
            "error": "Bundle is missing NSMicrophoneUsageDescription or NSSpeechRecognitionUsageDescription",
        ], exitCode: 2)
    }

    let audioStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    if audioStatus == .notDetermined {
        let sem = DispatchSemaphore(value: 0)
        AVCaptureDevice.requestAccess(for: .audio) { _ in
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 60)
    }

    let speechStatus = SFSpeechRecognizer.authorizationStatus()
    if speechStatus == .notDetermined {
        let sem = DispatchSemaphore(value: 0)
        SFSpeechRecognizer.requestAuthorization { _ in
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 60)
    }

    let payload = buildCheckPayload()
    emitJSON(payload, exitCode: 0)
}

private final class ListenState {
    let lock = NSLock()
    var finished = false
    var finalizing = false
    var audioEnded = false
    var latestTranscript = ""
    var hasSpeech = false
    var lastSpeechAt = Date()
    let startedAt = Date()
    var resultPayload: [String: Any]? = nil
    var exitCode: Int32 = 0
}

private struct ListenOptions {
    let timeout: Double
    let silence: Double
    let locale: String
    let expectedUid: String?
}

private func parseListenArgs(_ args: [String]) -> ListenOptions {
    var timeout = 5.0
    var silence = 1.2
    var locale = "auto"
    var expectedUid: String? = nil

    var i = 0
    while i < args.count {
        let arg = args[i]
        switch arg {
        case "--timeout":
            if i + 1 < args.count, let v = Double(args[i + 1]), v > 0, v <= 30 {
                timeout = v
            }
            i += 2
        case "--silence":
            if i + 1 < args.count, let v = Double(args[i + 1]), v >= 0.3, v <= 10 {
                silence = v
            }
            i += 2
        case "--locale":
            if i + 1 < args.count {
                locale = args[i + 1]
            }
            i += 2
        case "--expected-uid":
            if i + 1 < args.count {
                expectedUid = args[i + 1]
            } else {
                expectedUid = ""
            }
            i += 2
        default:
            i += 1
        }
    }
    return ListenOptions(timeout: timeout, silence: silence, locale: locale, expectedUid: expectedUid)
}

private func readBoundAudioUnitDevice(_ audioUnit: AudioUnit) -> AudioDeviceID? {
    var readBackID: AudioDeviceID = 0
    var readBackSize = UInt32(MemoryLayout<AudioDeviceID>.size)
    let getStatus = AudioUnitGetProperty(
        audioUnit,
        kAudioOutputUnitProperty_CurrentDevice,
        kAudioUnitScope_Global,
        0,
        &readBackID,
        &readBackSize
    )
    guard getStatus == noErr else {
        return nil
    }
    return readBackID
}

private func runListen(args: [String]) -> Never {
    let opts = parseListenArgs(args)

    let bundle = inspectBundle()
    if !bundle.hasUsageDescriptions {
        emitJSON([
            "ok": false,
            "error": "Bundle is missing NSMicrophoneUsageDescription or NSSpeechRecognitionUsageDescription",
            "code": "missing_usage_descriptions",
        ], exitCode: 2)
    }

    let audioStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    if audioStatus != .authorized {
        let code = (audioStatus == .denied || audioStatus == .restricted)
            ? "permission_denied"
            : "audio_permission_required"
        emitJSON(["ok": false, "error": code, "code": code], exitCode: 2)
    }

    let speechStatus = SFSpeechRecognizer.authorizationStatus()
    if speechStatus != .authorized {
        let code = (speechStatus == .denied || speechStatus == .restricted)
            ? "permission_denied"
            : "speech_permission_required"
        emitJSON(["ok": false, "error": code, "code": code], exitCode: 2)
    }

    let selection = selectOnDeviceRecognizer(requested: opts.locale)
    guard let recognizer = selection.recognizer,
          let localeID = selection.locale,
          selection.onDevice,
          selection.isAvailable else {
        emitJSON([
            "ok": false,
            "error": "on_device_unavailable",
            "code": "on_device_unavailable",
        ], exitCode: 2)
    }

    let device: AU05InputDevice
    switch discoverAU05Input() {
    case .absent:
        emitJSON([
            "ok": false,
            "error": "AU05 microphone not connected",
            "code": "au05_mic_absent",
        ], exitCode: 2)
    case .ambiguous:
        emitJSON([
            "ok": false,
            "error": "Multiple AU05 microphones detected",
            "code": "au05_mic_ambiguous",
        ], exitCode: 2)
    case .unique(let matched):
        if let expectedUid = opts.expectedUid, matched.uid != expectedUid {
            emitJSON([
                "ok": false,
                "error": "AU05 microphone UID mismatch",
                "code": "au05_mic_changed",
            ], exitCode: 2)
        }
        device = matched
    }

    let engine = AVAudioEngine()
    let inputNode = engine.inputNode
    guard let audioUnit = inputNode.audioUnit else {
        emitJSON([
            "ok": false,
            "error": "AU05 audio unit unavailable",
            "code": "au05_bind_failed",
        ], exitCode: 2)
    }

    // Explicitly bind ONLY this process's input AUHAL to the AU05 device.
    // Never touch the macOS system default input device.
    var targetDeviceID = device.deviceID
    let setStatus = AudioUnitSetProperty(
        audioUnit,
        kAudioOutputUnitProperty_CurrentDevice,
        kAudioUnitScope_Global,
        0,
        &targetDeviceID,
        UInt32(MemoryLayout<AudioDeviceID>.size)
    )
    guard setStatus == noErr,
          let boundDeviceID = readBoundAudioUnitDevice(audioUnit),
          boundDeviceID == device.deviceID,
          isAudioDeviceAlive(device.deviceID) else {
        emitJSON([
            "ok": false,
            "error": "Failed to bind AU05 input device",
            "code": "au05_bind_failed",
        ], exitCode: 2)
    }

    let format = inputNode.outputFormat(forBus: 0)
    guard format.sampleRate > 0 && format.channelCount > 0 else {
        emitJSON([
            "ok": false,
            "error": "AU05 audio input format unavailable",
            "code": "au05_bind_failed",
        ], exitCode: 2)
    }

    let request = SFSpeechAudioBufferRecognitionRequest()
    request.requiresOnDeviceRecognition = true
    request.shouldReportPartialResults = true

    let state = ListenState()
    var task: SFSpeechRecognitionTask? = nil
    var tapInstalled = false
    var engineStarted = false
    var cleanedUp = false

    var pollTimer: Timer? = nil
    var finalizeTimer: DispatchSourceTimer? = nil
    var usr1Source: DispatchSourceSignal? = nil
    var termSource: DispatchSourceSignal? = nil
    var intSource: DispatchSourceSignal? = nil

    var aliveAddress = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyDeviceIsAlive,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var devicesAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var aliveListenerInstalled = false
    var devicesListenerInstalled = false
    var deviceMonitorBlock: AudioObjectPropertyListenerBlock? = nil

    func cleanup() {
        if cleanedUp {
            return
        }
        cleanedUp = true

        pollTimer?.invalidate()
        pollTimer = nil

        finalizeTimer?.cancel()
        finalizeTimer = nil

        usr1Source?.cancel()
        usr1Source = nil
        termSource?.cancel()
        termSource = nil
        intSource?.cancel()
        intSource = nil

        if let block = deviceMonitorBlock {
            if aliveListenerInstalled {
                var addr = aliveAddress
                _ = AudioObjectRemovePropertyListenerBlock(device.deviceID, &addr, DispatchQueue.main, block)
                aliveListenerInstalled = false
            }
            if devicesListenerInstalled {
                var addr = devicesAddress
                _ = AudioObjectRemovePropertyListenerBlock(
                    AudioObjectID(kAudioObjectSystemObject),
                    &addr,
                    DispatchQueue.main,
                    block
                )
                devicesListenerInstalled = false
            }
            deviceMonitorBlock = nil
        }

        state.lock.lock()
        let needsEndAudio = !state.audioEnded
        state.audioEnded = true
        state.lock.unlock()

        if tapInstalled {
            inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        if engineStarted {
            engine.stop()
            engineStarted = false
        }
        if needsEndAudio {
            request.endAudio()
        }

        task?.cancel()
        task = nil
    }

    func finish(payload: [String: Any], code: Int32) {
        state.lock.lock()
        if state.finished {
            state.lock.unlock()
            return
        }
        state.finished = true
        state.resultPayload = payload
        state.exitCode = code
        state.lock.unlock()

        DispatchQueue.main.async {
            CFRunLoopStop(CFRunLoopGetMain())
        }
    }

    func finishWithCurrentTranscript(fallbackCode: String) {
        state.lock.lock()
        let text = state.latestTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        state.lock.unlock()
        if !text.isEmpty {
            finish(payload: [
                "ok": true,
                "transcript": text,
                "locale": localeID,
                "onDevice": true,
                "deviceUid": device.uid,
            ], code: 0)
        } else {
            finish(payload: [
                "ok": false,
                "error": fallbackCode,
                "code": fallbackCode,
            ], code: 1)
        }
    }

    func verifyAU05UnchangedOrAbort() {
        let alive = isAudioDeviceAlive(device.deviceID)
        let currentDiscovery = discoverAU05Input()
        let stillValid: Bool
        if alive, case .unique(let matched) = currentDiscovery,
           matched.deviceID == device.deviceID,
           matched.uid == device.uid {
            stillValid = true
        } else {
            stillValid = false
        }
        if !stillValid {
            finish(payload: [
                "ok": false,
                "error": "AU05 microphone disconnected or changed during capture",
                "code": "au05_mic_changed",
            ], code: 2)
        }
    }

    // Signals: SIGUSR1 gracefully finalizes; SIGTERM/SIGINT discard immediately.
    signal(SIGUSR1, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    signal(SIGINT, SIG_IGN)

    let sigUsr1 = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
    sigUsr1.setEventHandler {
        state.lock.lock()
        if state.finished || state.finalizing {
            state.lock.unlock()
            return
        }
        state.finalizing = true
        let needsEndAudio = !state.audioEnded
        state.audioEnded = true
        state.lock.unlock()

        if tapInstalled {
            inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        if engineStarted {
            engine.stop()
            engineStarted = false
        }
        if needsEndAudio {
            request.endAudio()
        }

        let graceTimer = DispatchSource.makeTimerSource(queue: .main)
        graceTimer.schedule(deadline: .now() + 0.45)
        graceTimer.setEventHandler {
            finishWithCurrentTranscript(fallbackCode: "no_speech")
        }
        finalizeTimer = graceTimer
        graceTimer.resume()
    }
    usr1Source = sigUsr1
    sigUsr1.resume()

    let sigTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    sigTerm.setEventHandler {
        finish(payload: ["ok": false, "error": "cancelled", "code": "cancelled"], code: 130)
    }
    termSource = sigTerm
    sigTerm.resume()

    let sigInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    sigInt.setEventHandler {
        finish(payload: ["ok": false, "error": "cancelled", "code": "cancelled"], code: 130)
    }
    intSource = sigInt
    sigInt.resume()

    // CoreAudio listeners for device unplug/change during capture.
    let monitorBlock: AudioObjectPropertyListenerBlock = { _, _ in
        verifyAU05UnchangedOrAbort()
    }
    deviceMonitorBlock = monitorBlock

    let aliveAddStatus = AudioObjectAddPropertyListenerBlock(
        device.deviceID,
        &aliveAddress,
        DispatchQueue.main,
        monitorBlock
    )
    if aliveAddStatus == noErr {
        aliveListenerInstalled = true
    } else {
        cleanup()
        emitJSON([
            "ok": false,
            "error": "AU05 microphone disconnected or changed during capture",
            "code": "au05_mic_changed",
        ], exitCode: 2)
    }

    let devicesAddStatus = AudioObjectAddPropertyListenerBlock(
        AudioObjectID(kAudioObjectSystemObject),
        &devicesAddress,
        DispatchQueue.main,
        monitorBlock
    )
    if devicesAddStatus == noErr {
        devicesListenerInstalled = true
    } else {
        cleanup()
        emitJSON([
            "ok": false,
            "error": "Failed to observe CoreAudio device changes",
            "code": "au05_bind_failed",
        ], exitCode: 2)
    }

    inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
        state.lock.lock()
        let ended = state.audioEnded || state.finished
        state.lock.unlock()
        if !ended {
            request.append(buffer)
        }
    }
    tapInstalled = true

    engine.prepare()

    // Re-verify AU05 binding and liveness immediately before starting the engine.
    guard let verifiedDeviceID = readBoundAudioUnitDevice(audioUnit),
          verifiedDeviceID == device.deviceID,
          isAudioDeviceAlive(device.deviceID) else {
        cleanup()
        emitJSON([
            "ok": false,
            "error": "Failed to verify AU05 input binding before capture start",
            "code": "au05_bind_failed",
        ], exitCode: 2)
    }
    if case .unique(let current) = discoverAU05Input(),
       current.deviceID == device.deviceID,
       current.uid == device.uid {
        // Verified uniquely present and unchanged.
    } else {
        cleanup()
        emitJSON([
            "ok": false,
            "error": "AU05 microphone disconnected or changed during capture",
            "code": "au05_mic_changed",
        ], exitCode: 2)
    }

    do {
        try engine.start()
        engineStarted = true
    } catch {
        cleanup()
        emitJSON([
            "ok": false,
            "error": "audio_engine_failed: \(error.localizedDescription)",
            "code": "audio_engine_failed",
        ], exitCode: 2)
    }

    task = recognizer.recognitionTask(with: request) { result, error in
        if let result = result {
            let transcript = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
            if !transcript.isEmpty {
                state.lock.lock()
                if transcript != state.latestTranscript {
                    state.latestTranscript = transcript
                    state.hasSpeech = true
                    state.lastSpeechAt = Date()
                }
                state.lock.unlock()
            }
            if result.isFinal {
                finishWithCurrentTranscript(fallbackCode: "no_speech")
                return
            }
        }
        if let error = error {
            let nsErr = error as NSError
            state.lock.lock()
            let text = state.latestTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            state.lock.unlock()
            if !text.isEmpty {
                finish(payload: [
                    "ok": true,
                    "transcript": text,
                    "locale": localeID,
                    "onDevice": true,
                    "deviceUid": device.uid,
                ], code: 0)
            } else if nsErr.code == 1110 || nsErr.code == 203 || nsErr.code == 1101 {
                finish(payload: ["ok": false, "error": "no_speech", "code": "no_speech"], code: 1)
            } else {
                finish(payload: [
                    "ok": false,
                    "error": error.localizedDescription,
                    "code": "recognition_error",
                ], code: 1)
            }
        }
    }

    pollTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
        let now = Date()
        state.lock.lock()
        let finished = state.finished
        let finalizing = state.finalizing
        let elapsed = now.timeIntervalSince(state.startedAt)
        let hasSpeech = state.hasSpeech
        let sinceSpeech = now.timeIntervalSince(state.lastSpeechAt)
        state.lock.unlock()

        if finished || finalizing {
            return
        }

        if hasSpeech && sinceSpeech >= opts.silence {
            finishWithCurrentTranscript(fallbackCode: "no_speech")
        } else if elapsed >= opts.timeout {
            finishWithCurrentTranscript(fallbackCode: "no_speech")
        }
    }

    state.lock.lock()
    let alreadyFinished = state.finished
    state.lock.unlock()

    if !alreadyFinished {
        CFRunLoopRun()
    }

    state.lock.lock()
    let payload = state.resultPayload ?? ["ok": false, "error": "no_speech", "code": "no_speech"]
    let code = state.exitCode
    state.lock.unlock()

    cleanup()
    emitJSON(payload, exitCode: code)
}

let arguments = Array(CommandLine.arguments.dropFirst())
let command = arguments.first ?? "check"

switch command {
case "check":
    runCheck()
case "authorize":
    runAuthorize()
case "listen":
    runListen(args: Array(arguments.dropFirst()))
default:
    emitJSON([
        "ok": false,
        "error": "unknown_command: \(command)",
        "code": "unknown_command",
    ], exitCode: 2)
}
