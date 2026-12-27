import AppKit

struct DisplayPreferences: Codable, Equatable {
    static let defaultTitleLineSpacing: Double = 4
    static let maximumTitleLineSpacing: Double = 16
    var fontName: String? = nil
    var titleSize: Double = 18
    var titleLineSpacing: Double = Self.defaultTitleLineSpacing
    var bodySize: Double = 15
    var propertySize: Double = 12

    var overallPercent: Double = 115
    var fixedPosition: Bool = true
    // The former 120% appearance is the new 100% baseline.
    var sizeBaselineVersion: Int = 2
    var scale: CGFloat { 1.2 * CGFloat(overallPercent / 100) }
    var propertyRowHeight: CGFloat { max(24, CGFloat(propertySize + 12)) * scale }
    func writerWidth(available: CGFloat) -> CGFloat { min(1078 * scale, available - 48) }

    var scaledTitleLineSpacing: CGFloat { CGFloat(titleLineSpacing) * scale }

    init() {}
    private enum CodingKeys: String, CodingKey { case fontName, titleSize, titleLineSpacing, bodySize, propertySize, overallPercent, fixedPosition, sizeBaselineVersion }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        fontName = try values.decodeIfPresent(String.self, forKey: .fontName)
        titleSize = try values.decodeIfPresent(Double.self, forKey: .titleSize) ?? 20
        titleLineSpacing = try values.decodeIfPresent(Double.self, forKey: .titleLineSpacing) ?? Self.defaultTitleLineSpacing
        bodySize = try values.decodeIfPresent(Double.self, forKey: .bodySize) ?? 15
        propertySize = try values.decodeIfPresent(Double.self, forKey: .propertySize) ?? 12
        overallPercent = try values.decodeIfPresent(Double.self, forKey: .overallPercent) ?? 100
        fixedPosition = try values.decodeIfPresent(Bool.self, forKey: .fixedPosition) ?? true
        if (try values.decodeIfPresent(Int.self, forKey: .sizeBaselineVersion) ?? 1) < 2 {
            overallPercent = 100
        }
        sizeBaselineVersion = 2
    }
    func scaledFont(size: Double) -> NSFont { font(size: size * Double(scale)) }
    func font(size: Double) -> NSFont {
        let size = CGFloat(size)
        return fontName.flatMap { NSFont(name: $0, size: size) } ?? .systemFont(ofSize: size)
    }
    var fontLabel: String { fontName.flatMap { NSFont(name: $0, size: 18)?.displayName } ?? "システム標準" }
    static func load(from preferences: UserDefaults) -> DisplayPreferences {
        guard let data = preferences.data(forKey: "displayPreferences"),
              let value = try? JSONDecoder().decode(Self.self, from: data) else {
            return Self()
        }
        return value.normalized()
    }
    func normalized() -> DisplayPreferences {
        var value = self
        value.titleSize = min(36, max(10, titleSize.isFinite ? titleSize : 18))
        let spacing = titleLineSpacing.isFinite ? titleLineSpacing.rounded() : Self.defaultTitleLineSpacing
        value.titleLineSpacing = min(Self.maximumTitleLineSpacing, max(0, spacing))
        value.bodySize = min(30, max(10, bodySize.isFinite ? bodySize : 15))
        value.propertySize = min(24, max(10, propertySize.isFinite ? propertySize : 12))
        value.overallPercent = min(150, max(75, overallPercent.isFinite ? overallPercent.rounded() : 115))
        return value
    }
    func save(to preferences: UserDefaults) {
        preferences.set(try? JSONEncoder().encode(normalized()), forKey: "displayPreferences")
    }
}
