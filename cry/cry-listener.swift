// Reads 16 kHz mono s16le PCM on stdin and prints one JSON line per analysis window:
//   {"cry":0.93,"db":-31.2}
// cry = confidence of Apple's built-in "baby_crying" sound class, db = loudness of the latest half second (dBFS).
// Build: swiftc -O cry-listener.swift -o ../bin/cry-listener
import AVFoundation
import SoundAnalysis

let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
var db = -100.0

final class Observer: NSObject, SNResultsObserving {
    func request(_ request: SNRequest, didProduce result: SNResult) {
        guard let r = result as? SNClassificationResult else { return }
        let cry = r.classification(forIdentifier: "baby_crying")?.confidence ?? 0
        print(String(format: "{\"cry\":%.3f,\"db\":%.1f}", cry, db))
        fflush(stdout)
    }
    func request(_ request: SNRequest, didFailWithError error: Error) {
        FileHandle.standardError.write("cry-listener: \(error)\n".data(using: .utf8)!)
        exit(1)
    }
}

let request = try SNClassifySoundRequest(classifierIdentifier: .version1)
request.windowDuration = CMTime(seconds: 1.5, preferredTimescale: 1000)
request.overlapFactor = 0.5
let analyzer = SNAudioStreamAnalyzer(format: format)
let observer = Observer()
try analyzer.add(request, withObserver: observer)

let chunk = 8000  // samples, half a second
var position: AVAudioFramePosition = 0
while true {
    let data = FileHandle.standardInput.readData(ofLength: chunk * 2)
    let n = data.count / 2
    if n == 0 { break }
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n))!
    buffer.frameLength = AVAudioFrameCount(n)
    let out = buffer.floatChannelData![0]
    var sum = 0.0
    data.withUnsafeBytes { raw in
        let samples = raw.bindMemory(to: Int16.self)
        for i in 0..<n {
            let v = Float(samples[i]) / 32768
            out[i] = v
            sum += Double(v * v)
        }
    }
    db = 10 * log10(max(sum / Double(n), 1e-10))
    analyzer.analyze(buffer, atAudioFramePosition: position)
    position += AVAudioFramePosition(n)
}
analyzer.completeAnalysis()
