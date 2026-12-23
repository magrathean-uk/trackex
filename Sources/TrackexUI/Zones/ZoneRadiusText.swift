import Foundation

/// A zone's radius in words, the same in the zone list, the editor and first run. It follows the region as every
/// distance does (`DayFormat`), but finer: a tenth of a mile is too coarse to judge a circle around a home. The
/// stored radius and the slider's step stay in metres.
public enum ZoneRadiusText {
    private enum Unit {
        case metres, kilometres, yards, feet, miles

        var metres: Double {
            switch self {
            case .metres: 1
            case .kilometres: 1000
            case .yards: 0.9144
            case .feet: 0.3048
            case .miles: 1609.344
            }
        }

        var symbol: String {
            switch self {
            case .metres: "m"
            case .kilometres: "km"
            case .yards: "yd"
            case .feet: "ft"
            case .miles: "mi"
            }
        }

        var words: (one: String, many: String) {
            switch self {
            case .metres: ("metre", "metres")
            case .kilometres: ("kilometre", "kilometres")
            case .yards: ("yard", "yards")
            case .feet: ("foot", "feet")
            case .miles: ("mile", "miles")
            }
        }
    }

    /// "150 m" and "1.5 km", in the UK "164 yd" and "0.93 mi", in the US "492 ft" and "0.93 mi".
    public static func short(_ metres: Double, locale: Locale = .autoupdatingCurrent) -> String {
        let (number, unit) = value(metres, locale)
        return "\(number) \(unit.symbol)"
    }

    /// `short` in words, for VoiceOver: "150 metres", "1 kilometre", "492 feet".
    public static func spoken(_ metres: Double, locale: Locale = .autoupdatingCurrent) -> String {
        let (number, unit) = value(metres, locale)
        return "\(number) \(number == "1" ? unit.words.one : unit.words.many)"
    }

    /// The small unit in whole numbers below a thousand of it, then the large one with at most two decimals.
    private static func value(_ metres: Double, _ locale: Locale) -> (String, Unit) {
        let small: Unit = switch locale.measurementSystem {
        case .us: .feet
        case .uk: .yards
        default: .metres
        }
        let count = (metres / small.metres).rounded()
        if count < 1000 {
            return (count.formatted(.number.precision(.fractionLength(0)).locale(locale)), small)
        }
        let large: Unit = small == .metres ? .kilometres : .miles
        return ((metres / large.metres).formatted(.number.precision(.fractionLength(0...2)).locale(locale)), large)
    }
}
