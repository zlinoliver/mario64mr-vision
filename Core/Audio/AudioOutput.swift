import AVFAudio
import Foundation
import Synchronization

/// Lock-free SPSC ring buffer for interleaved stereo Float32 audio frames.
public final class AudioRingBuffer: @unchecked Sendable {
    public let capacityFrames: Int
    private let mask: Int
    private let storage: UnsafeMutablePointer<Float>
    private let readIndex = Atomic<UInt64>(0)
    private let writeIndex = Atomic<UInt64>(0)
    private let underruns = Atomic<UInt64>(0)

    public init(capacityFrames: Int = 16384) {
        precondition(capacityFrames > 0 && (capacityFrames & (capacityFrames - 1)) == 0,
                     "capacityFrames must be a power of 2")
        self.capacityFrames = capacityFrames
        self.mask = capacityFrames - 1
        self.storage = UnsafeMutablePointer<Float>.allocate(capacity: capacityFrames * 2)
        self.storage.initialize(repeating: 0, count: capacityFrames * 2)
    }

    deinit {
        storage.deallocate()
    }

    public var bufferedFrames: Int32 {
        let w = writeIndex.load(ordering: .acquiring)
        let r = readIndex.load(ordering: .acquiring)
        return Int32(w &- r)
    }

    public var underrunCount: UInt64 {
        underruns.load(ordering: .relaxed)
    }

    /// Producer (logic thread): push interleaved Int16 stereo samples (`sampleCount = 2 * frames`).
    public func push(interleavedInt16 ptr: UnsafePointer<Int16>, sampleCount: Int) {
        let frameCount = sampleCount / 2
        guard frameCount > 0 else { return }

        let r = readIndex.load(ordering: .acquiring)
        let w = writeIndex.load(ordering: .relaxed)
        let freeFrames = capacityFrames - Int(w &- r)
        let toWrite = min(frameCount, freeFrames)
        guard toWrite > 0 else { return }

        let scale: Float = 1.0 / 32768.0
        for i in 0..<toWrite {
            let dstIdx = (Int(w &+ UInt64(i)) & mask) * 2
            storage[dstIdx] = Float(ptr[i * 2]) * scale
            storage[dstIdx + 1] = Float(ptr[i * 2 + 1]) * scale
        }
        writeIndex.store(w &+ UInt64(toWrite), ordering: .releasing)
    }

    /// Consumer (audio render thread): pull stereo frames into planar Float32 buffers.
    public func pull(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frameCount: Int) {
        let w = writeIndex.load(ordering: .acquiring)
        let r = readIndex.load(ordering: .relaxed)
        let available = Int(w &- r)
        let toRead = min(frameCount, available)

        for i in 0..<toRead {
            let srcIdx = (Int(r &+ UInt64(i)) & mask) * 2
            left[i] = storage[srcIdx]
            right[i] = storage[srcIdx + 1]
        }
        if toRead < frameCount {
            for i in toRead..<frameCount {
                left[i] = 0
                right[i] = 0
            }
            underruns.wrappingAdd(1, ordering: .relaxed)
        }
        readIndex.store(r &+ UInt64(toRead), ordering: .releasing)
    }
}

/// 32 kHz stereo audio playback backed by `AVAudioEngine` + `AVAudioSourceNode`.
public final class AudioOutput: @unchecked Sendable {
    public let ringBuffer = AudioRingBuffer(capacityFrames: 16384)
    private let engine = AVAudioEngine()
    private var sourceNode: AVAudioSourceNode?
    private var started = false

    public init() {}

    public var bufferedFrames: Int32 {
        ringBuffer.bufferedFrames
    }

    public var underrunCount: UInt64 {
        ringBuffer.underrunCount
    }

    public func start() {
        guard !started else { return }

        #if os(visionOS) || os(iOS)
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default)
            try session.setPreferredIOBufferDuration(0.010)
            try session.setActive(true)
            NSLog("[audio] AVAudioSession active: %.0f Hz, %d ch", session.sampleRate, session.outputNumberOfChannels)
        } catch {
            NSLog("[audio] AVAudioSession setup failed: \(error)")
        }
        #endif

        guard let format = AVAudioFormat(standardFormatWithSampleRate: 32000.0, channels: 2) else {
            NSLog("[audio] Failed to create 32 kHz stereo AVAudioFormat")
            return
        }

        let ring = self.ringBuffer
        let node = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            if abl.count >= 2,
               let leftPtr = abl[0].mData?.assumingMemoryBound(to: Float.self),
               let rightPtr = abl[1].mData?.assumingMemoryBound(to: Float.self) {
                ring.pull(left: leftPtr, right: rightPtr, frameCount: Int(frameCount))
            } else if abl.count == 1,
                      let interleaved = abl[0].mData?.assumingMemoryBound(to: Float.self) {
                // Fallback if host ever asks for interleaved
                var leftTmp = [Float](repeating: 0, count: Int(frameCount))
                var rightTmp = [Float](repeating: 0, count: Int(frameCount))
                ring.pull(left: &leftTmp, right: &rightTmp, frameCount: Int(frameCount))
                for i in 0..<Int(frameCount) {
                    interleaved[i * 2] = leftTmp[i]
                    interleaved[i * 2 + 1] = rightTmp[i]
                }
            }
            return noErr
        }

        // A previous failed start (e.g. session activation failing while launched in the background)
        // must not leave a node attached: two source nodes would both drain the ring buffer at 2x rate,
        // causing constant underruns and crackling.
        if let stale = sourceNode {
            engine.detach(stale)
            sourceNode = nil
        }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        engine.prepare()

        do {
            try engine.start()
            self.sourceNode = node
            self.started = true
            NSLog("[audio] AVAudioEngine started (32000 Hz stereo)")
        } catch {
            engine.detach(node)
            NSLog("[audio] AVAudioEngine start failed: \(error)")
        }
    }

    public func stop() {
        guard started else { return }
        engine.stop()
        if let node = sourceNode {
            engine.detach(node)
            sourceNode = nil
        }
        started = false
    }
}
