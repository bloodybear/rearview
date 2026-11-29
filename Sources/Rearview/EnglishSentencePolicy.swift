import Foundation

/// Eligibility only: never removes or rewrites text submitted for translation.
enum TranslationSource: String, Codable, Sendable { case primary, english, excluded }

enum EnglishSentencePolicy {
    static func classify(_ text: String, direction: TranslationDirection, enabled: Bool,
                         visionLanguages: [Locale.Language]? = nil) -> TranslationSource {
        guard enabled else {
            return LanguageProtector.containsSourceLanguage(text, direction: direction, visionLanguages: visionLanguages)
                ? .primary : .excluded
        }
        return scan(text, direction: direction)
    }
    static func accepts(_ text: String, direction: TranslationDirection) -> Bool {
        scan(text, direction: direction) == .english
    }
    private static func scan(_ text: String, direction: TranslationDirection) -> TranslationSource {
        var hasJapanese = false
        var letters = 0, latin = 0, words = 0
        var tokenLetters = 0, tokenLatin = 0, tokenWords = 0
        var inWord = false, excluded = false, started = false
        var prefix: UInt64 = 0, prefixCount = 0
        var atSeen = false, emailLocal = false, localPresent = false, emailValid = false, domainLetters = 0, domainDot = false
        func flush() {
            if !excluded && !emailValid {
                letters += tokenLetters; latin += tokenLatin; words += tokenWords
            }
            tokenLetters = 0; tokenLatin = 0; tokenWords = 0
            inWord = false; excluded = false; started = false
            prefix = 0; prefixCount = 0
            atSeen = false; emailLocal = false; localPresent = false; emailValid = false; domainLetters = 0; domainDot = false
        }
        for scalar in text.unicodeScalars {
            let v = scalar.value
            // Check source scripts even inside tokens excluded from ratio calculations.
            if v >= 128 && (scalar.properties.isIdeographic
                || (0x3040...0x30FF).contains(v) || (0x31F0...0x31FF).contains(v)
                || (0xFF66...0xFF9F).contains(v) || (0x1AFF0...0x1B16F).contains(v)) {
                if direction == .japaneseToKorean { return .primary }
                hasJapanese = true
            }
            if direction == .koreanToJapanese && LanguageProtector.isHangul(scalar) { return .primary }
            if v == 32 || (9...13).contains(v) || (v >= 128 && scalar.properties.isWhitespace) { flush(); continue }
            if !started {
                if v == 40 || v == 91 || v == 123 || v == 34 || v == 39 { continue }
                started = true
                if v == 64 { excluded = true }
            }
            if prefixCount < 8 {
                let lower = (65...90).contains(v) ? v + 32 : v
                prefix = (prefix << 8) | UInt64(lower < 128 ? lower : 0)
                prefixCount += 1
                if (prefixCount == 4 && prefix == 0x7777772e)
                    || (prefixCount == 7 && prefix == 0x687474703a2f2f)
                    || (prefixCount == 8 && prefix == 0x68747470733a2f2f) { excluded = true }
            }
            let asciiLetter = (65...90).contains(v) || (97...122).contains(v)
            let alphabetic = v < 128 ? asciiLetter : scalar.properties.isAlphabetic
            if v == 64 { atSeen = true; emailLocal = localPresent }
            else if atSeen {
                if v == 46 && domainLetters > 0 { domainDot = true; domainLetters = 0 }
                else if alphabetic || (48...57).contains(v) {
                    domainLetters += 1
                    if emailLocal && domainDot { emailValid = true }
                }
            }
            if !atSeen && (alphabetic || (48...57).contains(v)) { localPresent = true }
            let isLatin = asciiLetter || ((0x00C0...0x024F).contains(v) && alphabetic)
            if alphabetic {
                tokenLetters += 1
                if isLatin { tokenLatin += 1; if !inWord { tokenWords += 1 } }
                inWord = isLatin
            } else if v < 128 || scalar.properties.generalCategory != .nonspacingMark {
                inWord = false
            }
        }
        flush()
        return !hasJapanese && latin >= 12 && words >= 3 && latin * 5 >= letters * 4 ? .english : .excluded
    }
}
