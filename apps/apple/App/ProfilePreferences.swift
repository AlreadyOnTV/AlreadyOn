import AlreadyOnCore
import Foundation

// Both settings screens summarize the server-owned profile in the viewer’s locale.
extension Profile {
    var clockDescription: String {
        switch guideTimeFormat {
        case "24h": return "24-hour"
        case "12h-padded": return "12-hour with leading zero"
        default: return "12-hour"
        }
    }

    var audioDescription: String { language(preferredAudioLanguage) }

    private func language(_ code: String) -> String {
        Locale.current.localizedString(forLanguageCode: code) ?? code
    }

    var subtitleDescription: String {
        let name = language(subtitleLanguage ?? "en")
        switch effectiveSubtitleMode {
        case "always": return "\(name) · Always"
        case "other_audio": return "\(name) · Other audio languages"
        default: return "Off"
        }
    }
}
