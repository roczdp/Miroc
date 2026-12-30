import Foundation

enum NavigationDestination: Hashable {
    case tool(MediaTool)
    case settings
}

enum MediaTool: String, CaseIterable, Identifiable {
    case videoToGIF, audiobook, videoConverter, audioConverter, imageConverter
    case sizeControlledExport, finishedVideoEdit, audioExtraction, subtitlesAndTracks, trim
    case textToSpeech, ocr, ringtone
    case audioSource, systemAudio, recordingExport, recordings
    case offlineTranscription

    var id: Self { self }

    static let standalone: [Self] = [.videoToGIF, .audiobook]

    var titleKey: String {
        switch self {
        case .videoToGIF: "Video to GIF"
        case .audiobook: "Audiobook Packager"
        case .videoConverter: "Video Format Converter"
        case .audioConverter: "Audio Format Converter"
        case .imageConverter: "Image Format Converter"
        case .sizeControlledExport: "Export & Size Control"
        case .finishedVideoEdit: "Finished Video Editing"
        case .audioExtraction: "Audio Extraction"
        case .subtitlesAndTracks: "Subtitles & Audio Tracks"
        case .trim: "Trim Audio & Video"
        case .textToSpeech: "Text to Speech"
        case .ocr: "Extract Text (OCR)"
        case .ringtone: "Ringtone Maker"
        case .audioSource: "Audio Source"
        case .systemAudio: "System Audio"
        case .recordingExport: "Export Recordings"
        case .recordings: "Recording Library"
        case .offlineTranscription: "Offline Transcription"
        }
    }

    var descriptionKey: String {
        switch self {
        case .videoToGIF: "Turn video keyframes into lightweight, expressive GIFs."
        case .audiobook: "Bring narration and chapters together in an audiobook."
        case .videoConverter: "Convert videos into the format you need."
        case .audioConverter: "Convert audio into the format you need."
        case .imageConverter: "Convert images into the format you need."
        case .sizeControlledExport: "Export videos within a target file size."
        case .finishedVideoEdit: "Trim, crop, and adjust a finished video in one focused workspace."
        case .audioExtraction: "Extract, trim, and refine audio tracks from your media."
        case .subtitlesAndTracks: "Manage subtitles and audio tracks in your media."
        case .trim: "Trim audio and video to keep the moments that matter."
        case .textToSpeech: "Give your words a voice with text to speech."
        case .ocr: "Extract text from images and video frames."
        case .ringtone: "Turn a favorite sound into a personal ringtone."
        case .audioSource: "Choose a microphone or another audio input for recording."
        case .systemAudio: "Capture the audio playing on your Mac."
        case .recordingExport: "Export your recordings in a range of audio formats."
        case .recordings: "Keep your recordings organized and easy to find."
        case .offlineTranscription: "Turn speech into text locally, without an internet connection."
        }
    }

    var symbol: String {
        switch self {
        case .videoToGIF: "photo.on.rectangle.angled"
        case .audiobook: "book.closed"
        case .videoConverter: "film"
        case .audioConverter: "waveform"
        case .imageConverter: "photo"
        case .sizeControlledExport: "externaldrive.badge.checkmark"
        case .finishedVideoEdit: "film.stack"
        case .audioExtraction: "waveform"
        case .subtitlesAndTracks: "captions.bubble"
        case .trim: "scissors"
        case .textToSpeech: "text.bubble"
        case .ocr: "text.viewfinder"
        case .ringtone: "bell.badge"
        case .audioSource: "mic"
        case .systemAudio: "speaker.wave.2"
        case .recordingExport: "square.and.arrow.up"
        case .recordings: "waveform.path"
        case .offlineTranscription: "text.quote"
        }
    }

    var group: ToolGroup? {
        ToolGroup.allCases.first { $0.tools.contains(self) }
    }
}

enum ToolGroup: String, CaseIterable, Identifiable {
    case conversion, editing, smartTools, recording, transcription

    var id: Self { self }

    static let workspaces: [Self] = [.editing, .smartTools, .recording, .transcription]

    var titleKey: String {
        switch self {
        case .conversion: "Format Converter"
        case .editing: "Edit & Adjust"
        case .smartTools: "Smart Tools"
        case .recording: "Recording"
        case .transcription: "Speech to Text"
        }
    }

    var symbol: String {
        switch self {
        case .conversion: "arrow.triangle.2.circlepath"
        case .editing: "slider.horizontal.3"
        case .smartTools: "sparkles"
        case .recording: "record.circle"
        case .transcription: "waveform"
        }
    }

    var tools: [MediaTool] {
        switch self {
        case .conversion: [.videoConverter, .audioConverter, .imageConverter]
        case .editing: [.finishedVideoEdit, .sizeControlledExport, .audioExtraction, .subtitlesAndTracks, .trim]
        case .smartTools: [.textToSpeech, .ocr, .ringtone]
        case .recording: [.audioSource, .systemAudio, .recordingExport, .recordings]
        case .transcription: [.offlineTranscription]
        }
    }
}
