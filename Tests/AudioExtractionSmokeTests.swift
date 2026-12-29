import AppKit
import AVFoundation

@main
struct AudioExtractionSmokeTests {
    struct Failure: Error, CustomStringConvertible { let description: String }
    static func require(_ value: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !value() { throw Failure(description: message) }
    }
    @MainActor
    static func main() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Miroc-extraction-tests-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--fixture" {
            try await makeFixture(URL(fileURLWithPath: CommandLine.arguments[2]), folder: folder)
            return
        }
        let sourceURL = folder.appendingPathComponent("two-tracks.mov")
        try await makeFixture(sourceURL, folder: folder)
        let service = AudioExtractionService()
        let source = try await service.inspect(sourceURL)
        var legacySource = try JSONSerialization.jsonObject(with: JSONEncoder().encode(source)) as! [String: Any]
        legacySource.removeValue(forKey: "identity")
        let compatibleSource = try JSONDecoder().decode(ExtractionSource.self, from: JSONSerialization.data(withJSONObject: legacySource))
        try require(compatibleSource.tracks.count == 2, "Backward compatible source cache identity")
        try require(source.tracks.count == 2 && abs(source.duration - 3) < 0.02, "Inspect every audio track")
        try require(source.tracks.allSatisfy { $0.channels == 2 && $0.sampleRate == 48000 }, "Audio stream metadata")
        var project = AudioExtractionProject(name: "Extraction", source: source)
        project.settings.start = 0.4; project.settings.end = 2.6
        project.selectedTrackIDs = Set(source.tracks.map(\.id)); project.previewTrackID = source.tracks[0].id
        project.outputName = "extracted"
        let wave = try await service.waveform(project, trackID: source.tracks[0].id, cache: folder.appendingPathComponent("wave.json"))
        try require(wave.count == 2 && wave[0].count == 16384 && wave[0].max()! > 0.15, "Real stereo waveform")
        let cachedWave = try await service.waveform(project, trackID: source.tracks[0].id, cache: folder.appendingPathComponent("wave.json"))
        try require(cachedWave == wave, "Waveform cache reuse")
        print("Check passthrough and separate track output")
        let copied = try await service.extract(project, directory: folder, cache: folder.appendingPathComponent("cache")) { _ in }
        try require(copied.count == 2 && copied[0].lastPathComponent == "extracted-track-1.m4a", "Multitrack naming")
        for url in copied {
            let info = try await service.inspect(url)
            try require(info.tracks.count == 1 && info.tracks[0].codec == source.tracks[0].codec && abs(info.duration - 2.2) < 0.08, "Passthrough codec and trimmed duration")
        }
        let firstBytes = try Data(contentsOf: copied[0])
        let secondBytes = try Data(contentsOf: copied[1])
        try FileManager.default.removeItem(at: copied[1])
        try FileManager.default.createDirectory(at: copied[1], withIntermediateDirectories: false)
        var replacement = project; replacement.settings.end = 1.5
        do {
            _ = try await service.extract(replacement, directory: folder, cache: folder.appendingPathComponent("cache")) { _ in }
            throw Failure(description: "Unwritable second destination accepted")
        } catch is Failure { throw Failure(description: "Unwritable second destination accepted") } catch {}
        try require(try Data(contentsOf: copied[0]) == firstBytes, "Multitrack failure did not restore previous output")
        try FileManager.default.removeItem(at: copied[1]); try secondBytes.write(to: copied[1])
        print("Check WAV fades and exact selected track")
        project.selectedTrackIDs = [source.tracks[1].id]
        project.settings.format = .wav; project.settings.fadeIn = true; project.settings.fadeOut = true
        project.settings.fadeInDuration = 0.5; project.settings.fadeOutDuration = 0.5
        project.settings.sampleRate = 44100; project.settings.channels = 1
        project.outputName = "fades"
        let faded = try await service.extract(project, directory: folder, cache: folder.appendingPathComponent("cache")) { _ in }
        let file = try AVAudioFile(forReading: faded[0])
        try require(file.fileFormat.sampleRate == 44100 && file.fileFormat.channelCount == 1, "Resampling and mono")
        try require(abs(Double(file.length) / 44100 - 2.2) < 0.015, "Sample accurate decoded trim")
        let audio = try samples(faded[0])
        let startRMS = rms(Array(audio.prefix(2205)))
        let middleRMS = rms(Array(audio[44100..<46305]))
        let endRMS = rms(Array(audio.suffix(2205)))
        try require(startRMS < middleRMS * 0.15 && endRMS < middleRMS * 0.15, "Fade endpoints")
        print("Check EBU R128 normalization and processed preview")
        project.settings.normalize = true; project.settings.targetLUFS = -23
        project.settings.format = .copy
        try require(project.settings.effectiveFormat == .aac, "Processing must leave pure demux")
        project.outputName = "normalized"
        let normalized = try await service.extract(project, directory: folder, cache: folder.appendingPathComponent("cache")) { _ in }
        let normalizedInfo = try await service.inspect(normalized[0])
        try require(normalizedInfo.tracks[0].codec == "aac", "Processing automatically encodes AAC")
        var loudness = ConversionLoudnessMeter(channels: 1)
        try await ConversionService().audioPCM(normalized[0], rate: 48000, channels: 1, control: ConversionControl()) { buffer, _ in loudness.process(buffer) }
        let loudnessError = abs(20 * log10(Double(loudness.gain(target: -23, peakDB: 0))))
        try require(loudnessError < 0.5, "R128 target mismatch: \(loudnessError) LU")
        let preview = try await service.preview(project, trackID: source.tracks[1].id, cache: folder.appendingPathComponent("cache"))
        try require(preview.fileURL != nil && preview.offset == 0.4, "Audition includes processed range")
        if let url = preview.fileURL { try? FileManager.default.removeItem(at: url) }
        print("Check ALAC and bundled MP3 encoding")
        project.settings.normalize = false; project.settings.fadeIn = false; project.settings.fadeOut = false
        for format in [ExtractionFormat.alac, .mp3] {
            project.settings.format = format; project.outputName = format.rawValue
            let urls = try await service.extract(project, directory: folder, cache: folder.appendingPathComponent("cache")) { _ in }
            let info = try await service.inspect(urls[0])
            try require(info.tracks[0].codec == (format == .alac ? "alac" : ".mp3"), "Output codec \(format)")
        }
        print("Check PCM stream copy and output replacement")
        let pcm = try await service.inspect(folder.appendingPathComponent("tone-0.wav"))
        var pcmProject = AudioExtractionProject(name: "PCM", source: pcm)
        pcmProject.selectedTrackIDs = [pcm.tracks[0].id]; pcmProject.settings.start = 0.5; pcmProject.settings.end = 2.5
        pcmProject.outputName = "pcm-copy"
        let pcmCopy = try await service.extract(pcmProject, directory: folder, cache: folder.appendingPathComponent("cache")) { _ in }
        let pcmInfo = try await service.inspect(pcmCopy[0])
        try require(pcmInfo.tracks[0].codec == "lpcm" && abs(pcmInfo.duration - 2) < 0.01, "PCM copy in audio-only MOV")
        pcmProject.settings.end = 1.5
        _ = try await service.extract(pcmProject, directory: folder, cache: folder.appendingPathComponent("cache")) { _ in }
        let replaced = try await service.inspect(pcmCopy[0])
        try require(abs(replaced.duration - 1) < 0.01, "Existing output replacement")
        print("Check source protection, invalid settings and cancellation")
        project.settings.format = .copy; project.outputName = "two-tracks.mov"
        var pcmSource = source; pcmSource.tracks[1].codec = "lpcm"; project.source = pcmSource
        do { _ = try ExtractionFiles.destinations(project, directory: folder); throw Failure(description: "Source overwrite accepted") }
        catch is ExtractionError {}
        project.source = source; project.outputName = "cancelled"
        let cancelled = Task { try await service.extract(project, directory: folder, cache: folder.appendingPathComponent("cache")) { _ in } }
        cancelled.cancel()
        do { _ = try await cancelled.value; throw Failure(description: "Cancellation ignored") } catch is CancellationError {}
        try require(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("cancelled.m4a").path), "Cancellation committed output")
        var invalid = project; invalid.settings.end = 100
        do { _ = try await service.extract(invalid, directory: folder, cache: folder.appendingPathComponent("cache")) { _ in }; throw Failure(description: "Invalid range accepted") } catch is ExtractionError {}
        try require(!ExtractionFiles.validName("../escape"), "Unsafe filename accepted")
        print("Check project autosave, restore, missing media and delete")
        let paths = AudioExtractionPaths(projects: folder.appendingPathComponent("projects"), caches: folder.appendingPathComponent("project-caches"))
        let store = AudioExtractionProjectStore(paths: paths)
        let first = try store.create(name: "One"); let second = try store.create(name: "Two")
        let model = store.model(for: first.id)!
        model.load(sourceURL)
        while model.busy { try await Task.sleep(for: .milliseconds(20)) }
        try require(model.error == nil && model.source?.tracks.count == 2, "Project import")
        model.update { $0.start = 0.25; $0.end = 2.5; $0.fadeIn = true }
        model.toggleTrack(source.tracks[1].id); model.setOutputName("saved")
        try store.rename(first.id, to: "Renamed"); store.close(first.id)
        let restored = AudioExtractionProjectStore(paths: paths)
        let saved = restored.projects.first { $0.id == first.id }!
        try require(saved.name == "Renamed" && saved.settings.start == 0.25 && saved.settings.fadeIn && saved.selectedTrackIDs.count == 2 && saved.outputName == "saved", "Project restoration")
        try require(restored.projects.first { $0.id == second.id }?.source == nil, "Project independence")
        try FileManager.default.copyItem(at: sourceURL, to: folder.appendingPathComponent("moved.mov"))
        try FileManager.default.removeItem(at: sourceURL)
        let missingModel = restored.model(for: first.id)!
        try require(missingModel.missing && missingModel.settings.fadeIn, "Missing source preserves edits")
        missingModel.load(folder.appendingPathComponent("moved.mov"), relocating: true)
        while missingModel.busy { try await Task.sleep(for: .milliseconds(20)) }
        try require(!missingModel.missing && missingModel.settings.start == 0.25, "Missing source relocation")
        try await restored.delete(first.id)
        try require(!FileManager.default.fileExists(atPath: paths.directory(first.id).path), "Project deletion")
        try require(FileManager.default.fileExists(atPath: copied[0].path), "Deletion removed exported audio")
        print("PASS: multitrack metadata, stereo waveform/cache, passthrough trim, separate output, WAV/resampling/mono, fades, R128/AAC fallback, processed preview, ALAC/MP3, source protection, cancellation and project lifecycle")
    }

    static func makeFixture(_ url: URL, folder: URL) async throws {
        let composition = AVMutableComposition()
        for number in 0..<2 {
            let audioURL = folder.appendingPathComponent("tone-\(number).wav")
            let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
            let file = try AVAudioFile(forWriting: audioURL, settings: format.settings)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 144000)!
            buffer.frameLength = 144000
            for channel in 0..<2 {
                for frame in 0..<144000 {
                    buffer.floatChannelData![channel][frame] = Float(sin(Double(frame) * 2 * .pi * Double(440 + number * 440) / 48000) * 0.2)
                }
            }
            try file.write(from: buffer); file.close()
            let asset = AVURLAsset(url: audioURL)
            let track = try await asset.loadTracks(withMediaType: .audio)[0]
            let output = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!
            try output.insertTimeRange(CMTimeRange(start: .zero, duration: CMTime(seconds: 3, preferredTimescale: 48000)), of: track, at: .zero)
            output.extendedLanguageTag = number == 0 ? "en" : "zh"
        }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let reader = try AVAssetReader(asset: composition)
        var streams: [(AVAssetReaderTrackOutput, AVAssetWriterInput)] = []
        for track in try await composition.loadTracks(withMediaType: .audio) {
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMIsFloatKey: false, AVLinearPCMBitDepthKey: 16])
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 192000])
            input.extendedLanguageTag = track.extendedLanguageTag
            reader.add(output); writer.add(input); streams.append((output, input))
        }
        guard writer.startWriting(), reader.startReading() else { throw writer.error ?? reader.error ?? Failure(description: "Fixture start") }
        writer.startSession(atSourceTime: .zero)
        var done = Set<Int>()
        while done.count < streams.count {
            for (index, stream) in streams.enumerated() where !done.contains(index) && stream.1.isReadyForMoreMediaData {
                if let sample = stream.0.copyNextSampleBuffer() {
                    guard stream.1.append(sample) else { throw writer.error ?? Failure(description: "Fixture encoding") }
                } else { stream.1.markAsFinished(); done.insert(index) }
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? Failure(description: "Fixture finish") }
    }
    static func samples(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: buffer)
        return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
    }
    static func rms(_ values: [Float]) -> Double { sqrt(values.reduce(0) { $0 + Double($1 * $1) } / Double(max(1, values.count))) }
}
