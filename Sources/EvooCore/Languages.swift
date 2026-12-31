import Foundation

/// What the user speaks and how the output should be written.
public enum DictationLanguage: String, CaseIterable, Codable, Sendable {
    case english
    case hinglish
    case hindi
    // The other languages Parakeet TDT v3 speaks (same model as English, nothing extra to download).
    case spanish
    case french
    case german
    case italian
    case portuguese
    case dutch
    case polish
    case romanian
    case swedish
    case danish
    case finnish
    case hungarian
    case czech
    case slovak
    case slovenian
    case croatian
    case bulgarian
    case greek
    case estonian
    case latvian
    case lithuanian
    case maltese
    case russian
    case ukrainian
    // TinyASR's other languages (one small download per group; see TinyPacks.swift).
    case afrikaans
    case albanian
    case amharic
    case arabic
    case armenian
    case assamese
    case azerbaijani
    case bashkir
    case belarusian
    case bengali
    case bosnian
    case burmese
    case cantonese
    case chineseSimplified
    case chineseTraditional
    case georgian
    case gujarati
    case hebrew
    case icelandic
    case indonesian
    case japanese
    case kannada
    case kazakh
    case khmer
    case korean
    case kurdishKurmanji
    case kurdishSorani
    case kyrgyz
    case lao
    case macedonian
    case malay
    case malayalam
    case marathi
    case mongolian
    case norwegianBokmal
    case norwegianNynorsk
    case odia
    case persian
    case punjabi
    case serbian
    case serbianLatin
    case sinhala
    case tajik
    case tamil
    case tatar
    case telugu
    case thai
    case turkish
    case turkmen
    case urdu
    case uzbek
    case uzbekCyrillic
    case vietnamese

    /// The 24 European languages besides English that the built-in speech model understands.
    public static let european: [DictationLanguage] = [.spanish, .french, .german, .italian, .portuguese, .dutch, .polish, .romanian, .swedish, .danish, .finnish, .hungarian, .czech, .slovak, .slovenian, .croatian, .bulgarian, .greek, .estonian, .latvian, .lithuanian, .maltese, .russian, .ukrainian]

    /// Name in its own script, English name and TinyASR code, for the languages only TinyASR speaks.
    static let tinyOnly: [DictationLanguage: (native: String, english: String, code: String)] = [
        .afrikaans: ("Afrikaans", "Afrikaans", "af"),
        .albanian: ("Shqip", "Albanian", "sq"),
        .amharic: ("አማርኛ", "Amharic", "am"),
        .arabic: ("العربية", "Arabic", "ar"),
        .armenian: ("Հայերեն", "Armenian", "hy"),
        .assamese: ("অসমীয়া", "Assamese", "as"),
        .azerbaijani: ("Azərbaycanca", "Azerbaijani", "az"),
        .bashkir: ("Башҡортса", "Bashkir", "ba"),
        .belarusian: ("Беларуская", "Belarusian", "be"),
        .bengali: ("বাংলা", "Bengali", "bn"),
        .bosnian: ("Bosanski", "Bosnian", "bs"),
        .burmese: ("မြန်မာ", "Burmese", "my"),
        .cantonese: ("粵語", "Cantonese", "yue"),
        .chineseSimplified: ("简体中文", "Chinese, Simplified", "zh-Hans"),
        .chineseTraditional: ("繁體中文", "Chinese, Traditional", "zh-Hant"),
        .georgian: ("ქართული", "Georgian", "ka"),
        .gujarati: ("ગુજરાતી", "Gujarati", "gu"),
        .hebrew: ("עברית", "Hebrew", "he"),
        .icelandic: ("Íslenska", "Icelandic", "is"),
        .indonesian: ("Bahasa Indonesia", "Indonesian", "id"),
        .japanese: ("日本語", "Japanese", "ja"),
        .kannada: ("ಕನ್ನಡ", "Kannada", "kn"),
        .kazakh: ("Қазақша", "Kazakh", "kk"),
        .khmer: ("ខ្មែរ", "Khmer", "km"),
        .korean: ("한국어", "Korean", "ko"),
        .kurdishKurmanji: ("Kurmancî", "Kurdish, Kurmanji", "ku-Kurmanji"),
        .kurdishSorani: ("سۆرانی", "Kurdish, Sorani", "ku-Sorani"),
        .kyrgyz: ("Кыргызча", "Kyrgyz", "ky"),
        .lao: ("ລາວ", "Lao", "lo"),
        .macedonian: ("Македонски", "Macedonian", "mk"),
        .malay: ("Bahasa Melayu", "Malay", "ms"),
        .malayalam: ("മലയാളം", "Malayalam", "ml"),
        .marathi: ("मराठी", "Marathi", "mr"),
        .mongolian: ("Монгол", "Mongolian", "mn"),
        .norwegianBokmal: ("Norsk bokmål", "Norwegian, Bokmål", "no-Bokmål"),
        .norwegianNynorsk: ("Norsk nynorsk", "Norwegian, Nynorsk", "no-Nynorsk"),
        .odia: ("ଓଡ଼ିଆ", "Odia", "or"),
        .persian: ("فارسی", "Persian", "fa"),
        .punjabi: ("ਪੰਜਾਬੀ", "Punjabi", "pa"),
        .serbian: ("Српски", "Serbian", "sr"),
        .serbianLatin: ("Srpski (latinica)", "Serbian, Latin", "sr_latn"),
        .sinhala: ("සිංහල", "Sinhala", "si"),
        .tajik: ("Тоҷикӣ", "Tajik", "tg"),
        .tamil: ("தமிழ்", "Tamil", "ta"),
        .tatar: ("Татарча", "Tatar", "tt"),
        .telugu: ("తెలుగు", "Telugu", "te"),
        .thai: ("ไทย", "Thai", "th"),
        .turkish: ("Türkçe", "Turkish", "tr"),
        .turkmen: ("Türkmençe", "Turkmen", "tk"),
        .urdu: ("اردو", "Urdu", "ur"),
        .uzbek: ("Oʻzbekcha", "Uzbek", "uz-Latn"),
        .uzbekCyrillic: ("Ўзбекча", "Uzbek, Cyrillic", "uz-Cyrl"),
        .vietnamese: ("Tiếng Việt", "Vietnamese", "vi"),
    ]

    /// Languages Evoo gets from TinyASR alone, Hindi (in Devanagari) included.
    public static let tiny: [DictationLanguage] = allCases.filter { $0 == .hindi || tinyOnly[$0] != nil }

    /// The TinyASR pack for this language, if there is one (Maltese and Hinglish have none).
    public var tinyPack: TinyPack? { self == .hinglish ? nil : TinyPack.pack(for: code) }

    public var title: String {
        switch self {
        case .english: "English"
        case .hinglish: "Hinglish"
        case .hindi: "Hindi (देवनागरी)"
        case .spanish: "Español (Spanish)"
        case .french: "Français (French)"
        case .german: "Deutsch (German)"
        case .italian: "Italiano (Italian)"
        case .portuguese: "Português (Portuguese)"
        case .dutch: "Nederlands (Dutch)"
        case .polish: "Polski (Polish)"
        case .romanian: "Română (Romanian)"
        case .swedish: "Svenska (Swedish)"
        case .danish: "Dansk (Danish)"
        case .finnish: "Suomi (Finnish)"
        case .hungarian: "Magyar (Hungarian)"
        case .czech: "Čeština (Czech)"
        case .slovak: "Slovenčina (Slovak)"
        case .slovenian: "Slovenščina (Slovenian)"
        case .croatian: "Hrvatski (Croatian)"
        case .bulgarian: "Български (Bulgarian)"
        case .greek: "Ελληνικά (Greek)"
        case .estonian: "Eesti (Estonian)"
        case .latvian: "Latviešu (Latvian)"
        case .lithuanian: "Lietuvių (Lithuanian)"
        case .maltese: "Malti (Maltese)"
        case .russian: "Русский (Russian)"
        case .ukrainian: "Українська (Ukrainian)"
        default: Self.tinyOnly[self].map { "\($0.native) (\($0.english))" } ?? rawValue
        }
    }

    /// The language's English name ("Spanish").
    public var englishName: String {
        switch self {
        case .english: "English"
        case .hinglish: "Hinglish"
        case .hindi: "Hindi"
        case .spanish: "Spanish"
        case .french: "French"
        case .german: "German"
        case .italian: "Italian"
        case .portuguese: "Portuguese"
        case .dutch: "Dutch"
        case .polish: "Polish"
        case .romanian: "Romanian"
        case .swedish: "Swedish"
        case .danish: "Danish"
        case .finnish: "Finnish"
        case .hungarian: "Hungarian"
        case .czech: "Czech"
        case .slovak: "Slovak"
        case .slovenian: "Slovenian"
        case .croatian: "Croatian"
        case .bulgarian: "Bulgarian"
        case .greek: "Greek"
        case .estonian: "Estonian"
        case .latvian: "Latvian"
        case .lithuanian: "Lithuanian"
        case .maltese: "Maltese"
        case .russian: "Russian"
        case .ukrainian: "Ukrainian"
        default: Self.tinyOnly[self]?.english ?? rawValue
        }
    }

    /// ISO 639-1 code ("es"). Hinglish is decoded as Hindi and romanized.
    public var code: String {
        switch self {
        case .english: "en"
        case .hinglish, .hindi: "hi"
        case .spanish: "es"
        case .french: "fr"
        case .german: "de"
        case .italian: "it"
        case .portuguese: "pt"
        case .dutch: "nl"
        case .polish: "pl"
        case .romanian: "ro"
        case .swedish: "sv"
        case .danish: "da"
        case .finnish: "fi"
        case .hungarian: "hu"
        case .czech: "cs"
        case .slovak: "sk"
        case .slovenian: "sl"
        case .croatian: "hr"
        case .bulgarian: "bg"
        case .greek: "el"
        case .estonian: "et"
        case .latvian: "lv"
        case .lithuanian: "lt"
        case .maltese: "mt"
        case .russian: "ru"
        case .ukrainian: "uk"
        default: Self.tinyOnly[self]?.code ?? rawValue
        }
    }

    /// Language hint passed to Whisper.
    public var whisperCode: String { code }

    /// Parakeet TDT v3 covers 25 European languages — not Hindi.
    public var parakeetSupported: Bool {
        self == .english || Self.european.contains(self)
    }

    /// Where Parakeet v3 makes fewer word errors than TinyASR (FLEURS, both models' own published figures: English
    /// 4.9% against 7.8%, Dutch 7.5% against 11.3%). In the other 17 languages they share TinyASR does better,
    /// from Swedish (15.1% against 14.5%) to Latvian (22.8% against 6.8%).
    public var parakeetIsMoreAccurate: Bool {
        [.english, .spanish, .french, .german, .italian, .portuguese, .dutch].contains(self) || tinyPack == nil
    }

    /// Evoo's rules (self-corrections, fillers, numbers, lists, spoken commands) and the AI polish are written for
    /// English. In other languages they'd misfire ("no" is a correction cue in English, a normal word in
    /// Spanish), so those get the speech model's own text, with your names fixed.
    public var usesEnglishRules: Bool {
        self == .english || self == .hinglish
    }

    /// Extra instruction for the refinement model.
    var outputInstruction: String {
        switch self {
        case .english:
            "Write the result in English."
        case .hinglish:
            """
            The speaker mixes Hindi and English (Hinglish). Write Hindi words in Roman (Latin) script \
            the way people type in chat, e.g. "kal milte hain". Never use Devanagari. Keep English words in English.
            """
        case .hindi:
            "Write the result in Hindi using Devanagari script. Keep English technical words as they are."
        default:
            "Write the result in \(englishName)."
        }
    }
}

public enum ASREngineID: String, CaseIterable, Codable, Sendable {
    case parakeet
    case whisper
    /// The Hinglish add-on (Whisper fine-tuned to write Roman Hinglish).
    case hinglish
    case tiny

    public var title: String {
        switch self {
        case .parakeet: "Parakeet TDT v3 (fastest, English + EU)"
        case .whisper: "Whisper large-v3 turbo (multilingual)"
        case .hinglish: "Hinglish add-on (Whisper, fine-tuned)"
        case .tiny: "TinyASR (smallest and fastest, 75 languages)"
        }
    }

    public var license: String {
        switch self {
        case .parakeet: "NVIDIA Parakeet TDT 0.6B v3 — CC-BY-4.0"
        case .whisper: "OpenAI Whisper — MIT"
        case .hinglish: "Oriserve Whisper-Hindi2Hinglish — Apache-2.0"
        case .tiny: "Telegram TinyASR — Apache-2.0"
        }
    }
}

public enum EnginePreference: String, CaseIterable, Codable, Sendable {
    case automatic
    case parakeet
    case whisper
    /// TinyASR for every language it speaks, English included.
    case tiny

    public var title: String {
        switch self {
        case .automatic: "Automatic (by language)"
        case .parakeet: ASREngineID.parakeet.title
        case .whisper: ASREngineID.whisper.title
        case .tiny: ASREngineID.tiny.title
        }
    }

    public func resolve(for language: DictationLanguage) -> ASREngineID {
        if self == .whisper { return .whisper }
        if language == .hinglish { return self == .parakeet ? .whisper : .hinglish }
        if self == .parakeet || (self == .automatic && language.parakeetIsMoreAccurate), language.parakeetSupported {
            return .parakeet
        }
        return language.tinyPack != nil ? .tiny : language.parakeetSupported ? .parakeet : .whisper
    }
}
