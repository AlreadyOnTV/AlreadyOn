// Track numbers belong to a single file. A manual Off is distinct from
// letting the profile choose again when the same airing is retuned.
struct TrackSelection {
    private(set) var audio: (index: Int, file: Int64)?
    private var subtitle: (index: Int?, file: Int64)?

    mutating func chooseAudio(_ index: Int?, file: Int64) {
        audio = index.map { ($0, file) }
        subtitle = nil
    }

    mutating func chooseSubtitle(_ index: Int?, file: Int64) {
        subtitle = (index, file)
    }

    mutating func reconcile(_ stream: TunedStream, profile: Profile) -> Int? {
        if let choice = audio, choice.file != stream.mediaFileId ||
            stream.audioTracks?.contains(where: { $0.id == choice.index }) != true {
            audio = nil
        }
        if let choice = subtitle, choice.file == stream.mediaFileId {
            guard let index = choice.index else { return nil }
            if stream.subtitles?.contains(where: { $0.id == index }) == true { return index }
        }
        subtitle = nil
        return stream.preferredSubtitle(for: profile)
    }
}
