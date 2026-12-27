import Foundation

/// Encode only the viewer's edits so saves on another device are preserved.
public struct ProfilePreferencesPatch: Encodable, Sendable {
    public enum Icon: Sendable, Equatable {
        case unchanged
        case clear
        case preset(String)
    }

    public var name: String?
    public var icon: Icon = .unchanged
    public var guideTimeFormat: String?
    public var audioLanguage: String?
    public var subtitleMode: String?
    public var subtitleLanguage: String?

    public init() {}

    public var isEmpty: Bool {
        name == nil && icon == .unchanged && guideTimeFormat == nil && audioLanguage == nil &&
            subtitleMode == nil && subtitleLanguage == nil
    }

    private enum CodingKeys: String, CodingKey {
        case name, icon, guideTimeFormat, audioLanguage, subtitleMode, subtitleLanguage
    }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encodeIfPresent(name, forKey: .name)
        // The server distinguishes omitting the icon from explicitly removing it.
        switch icon {
        case .unchanged: break
        case .clear: try fields.encodeNil(forKey: .icon)
        case .preset(let name): try fields.encode(name, forKey: .icon)
        }
        try fields.encodeIfPresent(guideTimeFormat, forKey: .guideTimeFormat)
        try fields.encodeIfPresent(audioLanguage, forKey: .audioLanguage)
        try fields.encodeIfPresent(subtitleMode, forKey: .subtitleMode)
        try fields.encodeIfPresent(subtitleLanguage, forKey: .subtitleLanguage)
    }
}
