import Foundation

/// TinyASR's language packs (Telegram, Apache-2.0): one ~32 MB speech model per small group of languages,
/// downloaded the first time one of its languages is used.
public struct TinyPack: Sendable, Equatable {
    public let name: String
    /// The codes the pack knows its languages by.
    public let codes: [String]
    public let bytes: Int
    public let sha256: String

    init(_ name: String, _ codes: [String], _ bytes: Int, _ sha256: String) {
        (self.name, self.codes, self.bytes, self.sha256) = (name, codes, bytes, sha256)
    }

    /// The exact version the library in Vendor/ was built from and tested with.
    static let base = "https://raw.githubusercontent.com/dkaraush/tinyasr/c2e03f26442ab2e4b9e14c3919a85eede2f86d84/models"

    public var url: URL { URL(string: "\(Self.base)/\(name).tzf.gz")! }
    public var file: URL { Self.folder.appendingPathComponent("\(name).tzf") }

    public static var folder: URL { ModelPaths.root.appendingPathComponent("tinyasr", isDirectory: true) }
    /// Finds where speech starts and ends (Silero VAD, MIT): shared by every pack.
    public static let vad = TinyPack("silero_vad", [], 1936861, "4f4fd094f7d05a852d037c5c190c91fd2c0b87047f4f788da63ad7322e7fbc13")
    public static var vadURL: URL { URL(string: "\(base)/silero_vad.onnx.gz")! }
    public static var vadFile: URL { folder.appendingPathComponent("silero_vad.onnx") }

    /// English uses the pack that scored best on Evoo's own tests (64 of 69, against 61 for en-es-it-pt).
    public static let all: [TinyPack] = [
        .init("en-ru-uk", ["en", "ru", "uk"], 33400935, "5215d4e6c90b9c119f1267862d83833ba5b6ea9c28c5df4ebefe4265e26f2f53"),
        .init("en-es-it-pt", ["es", "it", "pt"], 32201841, "7f2dcfcf16abd076769291aff538afa48ae08697c1ec69b90c7b9896f28b2e20"),
        .init("fr-de", ["fr", "de"], 32274593, "bad824503ae2250abab9004e36e863746e540209e01200a2294314e185a6b226"),
        .init("nl-sv-no-da-is-af", ["nl", "sv", "no-Bokmål", "no-Nynorsk", "da", "is", "af"], 38278216, "f3953e13b986071c11fc333ae6d9ca973fc0a67e9364fb5203e4ac7082e8d234"),
        .init("pl-cs-sk", ["pl", "cs", "sk"], 31813790, "571550b959e5214de3d8426db75cf108eda63bb532795200c32f0838fbb91849"),
        .init("ro-sq", ["ro", "sq"], 36809390, "3ded1e7a2330cf38ebabbf1521d90f91ab6f3c32fbf01be009910fc190546d91"),
        .init("hu-fi-et", ["hu", "fi", "et"], 37774766, "1a9748a89206e1dd0d34111d36e9c26e6ce81118da9258287601adcaaebca353"),
        .init("el", ["el"], 35845004, "d3f8672c1908d2bcc34c92ee33b32ea89deea0c0e94559b923d5b4a7f3cc2361"),
        .init("lt-lv", ["lt", "lv"], 36807639, "908d833e27a77289c20ff114b9567e45836d33eb7b79af037df649906b7d6991"),
        .init("bg-sr-hr-bs-sl-mk", ["bg", "sr", "sr_latn", "hr", "bs", "sl", "mk"], 36792926, "633afa5ce0d5f8395bf340c40d74135e8c688e9039d7a29b2f3793ceb1fe55a9"),
        .init("be", ["be"], 36771925, "550c75a2e67f7d9a8f9a294a30d174ea3d4e6823035ce7905581f034c406f744"),
        .init("hi-mr-ur", ["hi", "mr", "ur"], 31845599, "5f537351717b1770462a9d5b5c073e02a8f861b7610afcf517f7b7127cff3840"),
        .init("bn", ["bn"], 35834382, "acf676cdf33b97072f83224a5af7af105f1a4d86d7e448b6a4afc5d387cba791"),
        .init("gu-bn-pa-si-or-as", ["gu", "pa", "si", "or", "as"], 38290793, "5199fb8981ed019731d7baa1b078043607814b9c10ee76f0ef741a4583d9c83d"),
        .init("ta-te-kn-ml", ["ta", "te", "kn", "ml"], 38749394, "650a602c38c3472f0edc7aed79419fa059dc1b8887dc2e49e2333503add04853"),
        .init("fa", ["fa"], 35815700, "aaec798b1752cac92070a21f76ade1eb5773d118990345006f92891978a81514"),
        .init("ar", ["ar"], 31288207, "5fe1ead077de58c3ad899b9ca8f25bf64797872ca8f8a380d41a8ed927e8cbb4"),
        .init("he", ["he"], 37799563, "dcda824d137c690816796803af6dfccaab82beb3a1d9387e446803b12aa2d365"),
        .init("tr-az", ["tr", "az"], 31313514, "84120b4649fa4d0d44888ef149d03cac9e4cdfd895d3dd17739f07cc63c85f67"),
        .init("ku", ["ku-Kurmanji", "ku-Sorani"], 36787172, "9036cad19914bbdef6e57e75632c397bfea8a38fa2c247ac07098deb73e4b04a"),
        .init("am", ["am"], 36730123, "51a75b6df8bdc1b1d220015c5a9849499dfe63b8e1c59b7e9d4fa5777f6bb827"),
        .init("ka-hy", ["ka", "hy"], 36813389, "28977ea8f4dae34968e1bc8f717dc8c34773fdbad97e5991c4fa369e22e5d73b"),
        .init("kk-ky", ["kk", "ky"], 37766871, "8cebf29c2f128fbbeed46a93681f47303dc80d0418a723671ba56fe2c2da1f06"),
        .init("uz", ["uz-Latn", "uz-Cyrl"], 34192850, "525696fb30a35ca5adb5615faec55553f451b9c2aa5401b33fa15bec2ae833b6"),
        .init("tg", ["tg"], 36742404, "33eaf337b15c98673606e8865be06aa5847c329aed16fd623ac80cdf46592785"),
        .init("tk", ["tk"], 36778359, "17c8a03f92f6a80f3d20536fea81b685b8fe801f7b2226c767cf0f27fb27c967"),
        .init("tt-ba", ["tt", "ba"], 37754690, "ef115fb5378a2dfed47504c39383fb64a57561fdc417044e1732a2959b7feb7c"),
        .init("mn", ["mn"], 36715471, "4ad0c074a4996f2e7de27a96504b5967fb53dc218b1c701c7c7b34d87f50f295"),
        .init("zh", ["zh-Hans", "zh-Hant"], 37248441, "5c381dab6ed388ac485c957835e3fe0d67edaebf00c98163b0666dabab478eea"),
        .init("yue", ["yue"], 39728127, "8e7cce5aed5c546930259bb7f0eb5073b72194c2a403775b5b30e00c32fec29e"),
        .init("ja", ["ja"], 38764152, "a45ae9ceefd835f445129186d305162ee40a2c7603b2c8bd762e4a51cbb303d7"),
        .init("ko", ["ko"], 37771646, "90628502ceb88b0d06f7d47a0d01f2a2c5be7ff5df940050c8a58837396a24f0"),
        .init("vi", ["vi"], 36794081, "3181dd5e2382c447fb09e204b90dd43f5cf93d44dab32ee20bb2b162cee139bb"),
        .init("th-lo", ["th", "lo"], 36804890, "eb8454822468b5d6b84846cd51ad92b1714278d435cefb818f8b43de68916e5c"),
        .init("en-km", ["km"], 30127841, "3c967ecf85208ef859f8610084df306b844f01a82f072aeda1413f960774d590"),
        .init("my", ["my"], 35838550, "d0deec7b8c745e5f66424c3b98e745d300b0c5f881372a040216dfcbdffda7ce"),
        .init("id-ms", ["id", "ms"], 31307751, "6182c427226c7ac59e92690fb86cde8414eba8ecb41af1d048bfb19d0e552756"),
    ]

    public static func pack(for code: String) -> TinyPack? { all.first { $0.codes.contains(code) } }
}
