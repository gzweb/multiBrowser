import Foundation

/// Generated once per environment. The identifier is for the manager only.
struct BrowserFingerprint: Codable, Equatable {
    enum Scheme: String, Codable { case light, dark }
    let id: UUID
    let width: Int
    let height: Int
    let scheme: Scheme

    static func generate() -> BrowserFingerprint {
        // Desktop window sizes in logical pixels, independent of the current display.
        let width = Int.random(in: 1120...1440)
        let height = Int.random(in: 700...min(900, width * 3 / 4))
        return BrowserFingerprint(id: UUID(), width: width, height: height, scheme: Bool.random() ? .light : .dark)
    }

    func validate() throws {
        guard (800...4096).contains(width), (600...2160).contains(height) else {
            throw Notice("环境指纹中的窗口尺寸无效。")
        }
    }
}

/// Only the approximate region is stored. Never retain the response or the exit IP.
struct ProxyRegion: Codable, Equatable {
    let country: String
    let timeZone: String
    let language: String
    let latitude: Double
    let longitude: Double

    var languages: String { language + "," + language.prefix(while: { $0 != "-" }) }

    init(country: String, timeZone: String, latitude: Double, longitude: Double) throws {
        self.country = country.uppercased()
        self.timeZone = timeZone
        guard (-90...90).contains(latitude), (-180...180).contains(longitude),
              Self.validCountry(self.country) else { throw Notice("代理地区数据无效。") }
        // Ask the system's CLDR data for the likely language of the territory.
        let locale = Locale.Language(identifier: "und-" + self.country).maximalIdentifier
        let code = locale.prefix(while: { $0 != "-" })
        language = (code == "und" ? "en" : String(code)) + "-" + self.country
        self.latitude = (latitude * 10).rounded() / 10
        self.longitude = (longitude * 10).rounded() / 10
        try validate()
    }

    private static func validCountry(_ country: String) -> Bool {
        country.utf8.count == 2 && country.utf8.allSatisfy { (65...90).contains($0) } &&
            Locale.Region.isoRegions.contains(Locale.Region(country))
    }

    func validate() throws {
        let code = language.prefix(while: { $0 != "-" })
        guard Self.validCountry(country), (2...3).contains(code.count),
              code.utf8.allSatisfy({ (97...122).contains($0) }), language == String(code) + "-" + country,
              timeZone == "UTC" || (timeZone.contains("/") && TimeZone(identifier: timeZone) != nil),
              (-90...90).contains(latitude), (-180...180).contains(longitude) else {
            throw Notice("代理的时区、语言或位置无效。")
        }
    }
}

extension ProxyRegion {
    /// A second provider may place the same exit in a neighbouring town.
    func agrees(with other: ProxyRegion) -> Bool {
        guard country == other.country, timeZone == other.timeZone, language == other.language else { return false }
        let radians = Double.pi / 180
        let a = pow(sin((latitude - other.latitude) * radians / 2), 2)
              + cos(latitude * radians) * cos(other.latitude * radians)
              * pow(sin((longitude - other.longitude) * radians / 2), 2)
        return 12742 * asin(sqrt(min(1, max(0, a)))) <= 100
    }
}
