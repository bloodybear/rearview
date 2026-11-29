import Foundation

import Testing
@testable import Rearview

struct EnglishSentencePolicyTests {
    @Test func sentencesAndSourcePriority() {
        #expect(EnglishSentencePolicy.accepts("Please select a window to continue.", direction: .japaneseToKorean))
        #expect(!EnglishSentencePolicy.accepts("Please select a window 日", direction: .japaneseToKorean))
        #expect(!EnglishSentencePolicy.accepts("Please select a window 한", direction: .koreanToJapanese))
        #expect(!EnglishSentencePolicy.accepts("Sign in", direction: .japaneseToKorean))
        #expect(!EnglishSentencePolicy.accepts("", direction: .japaneseToKorean))
    }
    @Test func excludedTokensDoNotQualifyAsSentences() {
        for source in ["https://example.com/please/select/window", "www.example.com please", "person@example.com please", "@username please", "12345 ..."] {
            #expect(!EnglishSentencePolicy.accepts(source, direction: .japaneseToKorean))
        }
        #expect(EnglishSentencePolicy.accepts("Please select a window (@username) https://example.com", direction: .japaneseToKorean))
        #expect(!EnglishSentencePolicy.accepts("Please select a window @名前", direction: .japaneseToKorean))
    }
}

extension EnglishSentencePolicyTests {
    @Test func boundariesAndOtherLatinLanguages() {
        #expect(EnglishSentencePolicy.accepts("abcd efgh ijkl", direction: .japaneseToKorean))
        #expect(!EnglishSentencePolicy.accepts("abcd efgh ijk", direction: .japaneseToKorean))
        #expect(!EnglishSentencePolicy.accepts("abcdefgh ijkl", direction: .japaneseToKorean))
        #expect(EnglishSentencePolicy.accepts("abcd efgh ijkl αβγ", direction: .japaneseToKorean))
        #expect(!EnglishSentencePolicy.accepts("abcd efgh ijkl αβγδ", direction: .japaneseToKorean))
        #expect(EnglishSentencePolicy.accepts("Veuillez choisir une fenêtre.", direction: .japaneseToKorean))
        for japanese in ["日", "ｱ", "𠮷", "カ", "あ"] {
            #expect(EnglishSentencePolicy.classify("Please select a window " + japanese,
                direction:.japaneseToKorean,enabled:true) == .primary)
        }
        #expect(EnglishSentencePolicy.classify("Please select a window 한",direction:.koreanToJapanese,enabled:true) == .primary)
        #expect(EnglishSentencePolicy.classify("Please select a window",direction:.japaneseToKorean,enabled:false) == .excluded)
        for text in ["first.last@example.com.", "(123@long.subdomain.example.com)", "'@very-long-user-name'", "HTTPS://EXAMPLE.COM/hello/world"] {
            #expect(!EnglishSentencePolicy.accepts(text,direction:.japaneseToKorean))
        }
        #expect(EnglishSentencePolicy.classify("Please select a window",direction:.japaneseToKorean,enabled:true,
            visionLanguages:[Locale.Language(identifier:"ja")]) == .english)
    }

    @Test func defaultOffPersistenceResetAndLocalization() {
        let name = "rearview.english.tests.\(UUID())"
        let defaults = UserDefaults(suiteName:name)!
        defer { defaults.removePersistentDomain(forName:name) }
        #expect(!EnglishTranslationPreference.load(from:defaults))
        EnglishTranslationPreference.save(true,to:defaults)
        #expect(EnglishTranslationPreference.load(from:defaults))
        AppSettings.reset(to:defaults)
        #expect(!EnglishTranslationPreference.load(from:defaults))
        #expect(!ToolbarHotKey.defaultValue(for:.translateEnglish).isEnabled)
        for language in [AppDisplayLanguage.english,.japanese] {
            #expect(L10n.hasTranslation(for:"영어 문장도 번역",language:language))
            #expect(L10n.hasTranslation(for:"영어 중심 문장을 현재 목표 언어로 번역합니다. 원문 외 텍스트 보호가 켜져 있어도 적용하며, 코드 블록의 보호 정책은 유지합니다.",language:language))
        }
    }

    @Test func releaseEligibilityPerformance() {
#if !DEBUG
        let corpus = [
            String(repeating:"Please select a window. ",count:435),
            String(repeating:"abcdefghijklmnop ",count:588) + "日",
            String(repeating:"1234 https://example.com/name @person ",count:270)
        ]
        var checksum = 0
        for (index,text) in corpus.enumerated() {
            var off: [Double] = [], on: [Double] = []
            for _ in 0..<200 {
                for enabled in [false,true] {
                    let start = DispatchTime.now().uptimeNanoseconds
                    let result = EnglishSentencePolicy.classify(text,direction:.japaneseToKorean,enabled:enabled)
                    let milliseconds = Double(DispatchTime.now().uptimeNanoseconds-start)/1_000_000
                    if enabled { on.append(milliseconds) } else { off.append(milliseconds) }
                    checksum += result == .english ? 1 : 0
                }
            }
            let off95 = off.sorted()[190], on95 = on.sorted()[190]
            print("ENGLISH_ELIGIBILITY_BENCH case=\(index) scalars=\(text.unicodeScalars.count) offP95ms=\(off95) onP95ms=\(on95) deltaMs=\(on95-off95)")
            #expect(on95 - off95 <= 1.0)
        }
        #expect(checksum == 200)
#endif
    }
}
