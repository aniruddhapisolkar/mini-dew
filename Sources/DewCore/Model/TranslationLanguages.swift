import Foundation

/// A language offered for translation: name, search keywords, flag.
public struct TranslationLanguage: Hashable, Sendable {
  public let name: String
  /// Its language code as the page-language detector reports it ("nb" for
  /// Norwegian, "zh" for both Chinese entries); nil only for a name typed in that isn't on the list.
  public let code: String?
  public let keywords: String
  public let icon: String

  public init(name: String, code: String? = nil, keywords: String, icon: String) {
    self.name = name
    self.code = code
    self.keywords = keywords
    self.icon = icon
  }

  /// The default preferred language: the system language's English name, "English" → "English (US)".
  public static func defaultPreferred(languageCode: String? = Locale.current.language.languageCode?.identifier) -> String {
    let language = languageCode.flatMap { Locale(identifier: "en").localizedString(forIdentifier: $0) } ?? "English"
    return language == "English" ? "English (US)" : language
  }

  /// Settings › AI's "Translate into" choices: the list, then the language in use when it isn't on it (one typed in the
  /// translator, or the Mac's own language under another name), so the menu shows it checked rather than nothing.
  public static func settingsChoices(current: String) -> [TranslationLanguage] {
    guard !current.isEmpty, !all.contains(where: { $0.name == current }) else { return all }
    return all + [TranslationLanguage(name: current, keywords: "", icon: "🌐")]
  }

  /// Preferences › Advanced "Preferred Language" choices (old order).
  public static let all: [TranslationLanguage] = [
    TranslationLanguage(name: "Afrikaans", code: "af", keywords: "south african af", icon: "🇿🇦"),
    TranslationLanguage(name: "Albanian", code: "sq", keywords: "shqip shqipëri", icon: "🇦🇱"),
    TranslationLanguage(name: "Arabic", code: "ar", keywords: "arabic ar saudi egyptian", icon: "🇸🇦"),
    TranslationLanguage(name: "Armenian", code: "hy", keywords: "armenian hayastan", icon: "🇦🇲"),
    TranslationLanguage(name: "Azerbaijani", code: "az", keywords: "azerbaijani azərbaycan", icon: "🇦🇿"),
    TranslationLanguage(name: "Basque", code: "eu", keywords: "euskara basque country", icon: "🇪🇸"),
    TranslationLanguage(name: "Belarusian", code: "be", keywords: "belarusian беларусь", icon: "🇧🇾"),
    TranslationLanguage(name: "Bengali", code: "bn", keywords: "bengali bangladesh", icon: "🇧🇩"),
    TranslationLanguage(name: "Bihari", code: "bh", keywords: "bihari bih", icon: "🇮🇳"),
    TranslationLanguage(name: "Bulgarian", code: "bg", keywords: "bulgarian българия", icon: "🇧🇬"),
    TranslationLanguage(name: "Catalan", code: "ca", keywords: "catalan català", icon: "🇪🇸"),
    TranslationLanguage(name: "Cebuano", code: "ceb", keywords: "cebuano visayan", icon: "🇵🇭"),
    TranslationLanguage(name: "Croatian", code: "hr", keywords: "croatian hrvatski", icon: "🇭🇷"),
    TranslationLanguage(name: "Czech", code: "cs", keywords: "czech český", icon: "🇨🇿"),
    TranslationLanguage(name: "Chinese", code: "zh", keywords: "chinese zh cn mandarin", icon: "🇨🇳"),
    TranslationLanguage(name: "Chinese (Traditional)", code: "zh", keywords: "chinese traditional taiwan", icon: "🇹🇼"),
    TranslationLanguage(name: "Danish", code: "da", keywords: "danish dansk", icon: "🇩🇰"),
    TranslationLanguage(name: "Dhivehi", code: "dv", keywords: "dhivehi maldivian", icon: "🇲🇻"),
    TranslationLanguage(name: "Dutch", code: "nl", keywords: "dutch nederlands", icon: "🇳🇱"),
    TranslationLanguage(name: "English (UK)", code: "en", keywords: "english en gb british", icon: "🇬🇧"),
    TranslationLanguage(name: "English (US)", code: "en", keywords: "english en us american", icon: "🇺🇸"),
    TranslationLanguage(name: "Estonian", code: "et", keywords: "estonian eesti", icon: "🇪🇪"),
    TranslationLanguage(name: "Finnish", code: "fi", keywords: "finnish suomi", icon: "🇫🇮"),
    TranslationLanguage(name: "French", code: "fr", keywords: "french français", icon: "🇫🇷"),
    TranslationLanguage(name: "Galician", code: "gl", keywords: "galician galego", icon: "🇪🇸"),
    TranslationLanguage(name: "Ganda", code: "lg", keywords: "ganda luganda", icon: "🇺🇬"),
    TranslationLanguage(name: "Georgian", code: "ka", keywords: "georgian ქართული", icon: "🇬🇪"),
    TranslationLanguage(name: "German", code: "de", keywords: "german deutsch", icon: "🇩🇪"),
    TranslationLanguage(name: "Greek", code: "el", keywords: "greek ελληνικά", icon: "🇬🇷"),
    TranslationLanguage(name: "Gujarati", code: "gu", keywords: "gujarati ગુજરાતી", icon: "🇮🇳"),
    TranslationLanguage(name: "Haitian Creole", code: "ht", keywords: "haitian creole kreyòl", icon: "🇭🇹"),
    TranslationLanguage(name: "Hebrew", code: "he", keywords: "hebrew עברית", icon: "🇮🇱"),
    TranslationLanguage(name: "Hindi", code: "hi", keywords: "hindi हिंदी", icon: "🇮🇳"),
    TranslationLanguage(name: "Hmong", code: "hmn", keywords: "hmong hmoob", icon: "🇨🇳"),
    TranslationLanguage(name: "Hungarian", code: "hu", keywords: "hungarian magyar", icon: "🇭🇺"),
    TranslationLanguage(name: "Icelandic", code: "is", keywords: "icelandic íslenska", icon: "🇮🇸"),
    TranslationLanguage(name: "Indonesian", code: "id", keywords: "indonesian bahasa", icon: "🇮🇩"),
    TranslationLanguage(name: "Inuktitut", code: "iu", keywords: "inuktitut ᐃᓄᒃᑎᑐᑦ", icon: "🇨🇦"),
    TranslationLanguage(name: "Irish", code: "ga", keywords: "irish gaeilge", icon: "🇮🇪"),
    TranslationLanguage(name: "Italian", code: "it", keywords: "italian italiano", icon: "🇮🇹"),
    TranslationLanguage(name: "Javanese", code: "jv", keywords: "javanese basa jawa", icon: "🇮🇩"),
    TranslationLanguage(name: "Japanese", code: "ja", keywords: "japanese 日本語", icon: "🇯🇵"),
    TranslationLanguage(name: "Kannada", code: "kn", keywords: "kannada ಕನ್ನಡ", icon: "🇮🇳"),
    TranslationLanguage(name: "Khmer", code: "km", keywords: "khmer ភាសាខ្មែរ", icon: "🇰🇭"),
    TranslationLanguage(name: "Kinyarwanda", code: "rw", keywords: "kinyarwanda rwanda", icon: "🇷🇼"),
    TranslationLanguage(name: "Korean", code: "ko", keywords: "korean 한국어", icon: "🇰🇷"),
    TranslationLanguage(name: "Laothian", code: "lo", keywords: "laothian lao", icon: "🇱🇦"),
    TranslationLanguage(name: "Latvian", code: "lv", keywords: "latvian latviešu", icon: "🇱🇻"),
    TranslationLanguage(name: "Limbu", code: "lif", keywords: "limbu ᤐᤠᤴᤒᤢᤰ", icon: "🇳🇵"),
    TranslationLanguage(name: "Lithuanian", code: "lt", keywords: "lithuanian lietuvių", icon: "🇱🇹"),
    TranslationLanguage(name: "Macedonian", code: "mk", keywords: "macedonian македонски", icon: "🇲🇰"),
    TranslationLanguage(name: "Malay", code: "ms", keywords: "malay bahasa melayu", icon: "🇲🇾"),
    TranslationLanguage(name: "Malayalam", code: "ml", keywords: "malayalam മലയാളം", icon: "🇮🇳"),
    TranslationLanguage(name: "Maltese", code: "mt", keywords: "maltese malti", icon: "🇲🇹"),
    TranslationLanguage(name: "Marathi", code: "mr", keywords: "marathi मराठी", icon: "🇮🇳"),
    TranslationLanguage(name: "Moroccan Darija", code: "ary", keywords: "arabic morocco darija algeria", icon: "🇲🇦"),
    TranslationLanguage(name: "Nepali", code: "ne", keywords: "nepali नेपाली", icon: "🇳🇵"),
    TranslationLanguage(name: "Norwegian", code: "nb", keywords: "norwegian norsk", icon: "🇳🇴"),
    TranslationLanguage(name: "Oriya", code: "or", keywords: "oriya ଓଡ଼ିଆ", icon: "🇮🇳"),
    TranslationLanguage(name: "Persian", code: "fa", keywords: "persian farsi فارسی", icon: "🇮🇷"),
    TranslationLanguage(name: "Polish", code: "pl", keywords: "polish polski", icon: "🇵🇱"),
    TranslationLanguage(name: "Portuguese", code: "pt", keywords: "portuguese português", icon: "🇵🇹"),
    TranslationLanguage(name: "Punjabi", code: "pa", keywords: "punjabi ਪੰਜਾਬੀ", icon: "🇮🇳"),
    TranslationLanguage(name: "Romanian", code: "ro", keywords: "romanian română", icon: "🇷🇴"),
    TranslationLanguage(name: "Russian", code: "ru", keywords: "russian русский", icon: "🇷🇺"),
    TranslationLanguage(name: "Scots Gaelic", code: "gd", keywords: "scots gaelic gàidhlig", icon: "🏴󠁧󠁢󠁳󠁣󠁴󠁿"),
    TranslationLanguage(name: "Serbian", code: "sr", keywords: "serbian српски", icon: "🇷🇸"),
    TranslationLanguage(name: "Sinhalese", code: "si", keywords: "sinhalese සිංහල", icon: "🇱🇰"),
    TranslationLanguage(name: "Slovak", code: "sk", keywords: "slovak slovenský", icon: "🇸🇰"),
    TranslationLanguage(name: "Slovenian", code: "sl", keywords: "slovenian slovenski", icon: "🇸🇮"),
    TranslationLanguage(name: "Spanish", code: "es", keywords: "spanish español", icon: "🇪🇸"),
    TranslationLanguage(name: "Swahili", code: "sw", keywords: "swahili kiswahili", icon: "🇰🇪"),
    TranslationLanguage(name: "Swedish", code: "sv", keywords: "swedish svenska", icon: "🇸🇪"),
    TranslationLanguage(name: "Tagalog", code: "tl", keywords: "tagalog filipino", icon: "🇵🇭"),
    TranslationLanguage(name: "Tamil", code: "ta", keywords: "tamil தமிழ்", icon: "🇮🇳"),
    TranslationLanguage(name: "Telugu", code: "te", keywords: "telugu తెలుగు", icon: "🇮🇳"),
    TranslationLanguage(name: "Thai", code: "th", keywords: "thai ไทย", icon: "🇹🇭"),
    TranslationLanguage(name: "Turkish", code: "tr", keywords: "turkish türkçe", icon: "🇹🇷"),
    TranslationLanguage(name: "Ukrainian", code: "uk", keywords: "ukrainian українська", icon: "🇺🇦"),
    TranslationLanguage(name: "Urdu", code: "ur", keywords: "urdu اردو", icon: "🇵🇰"),
    TranslationLanguage(name: "Vietnamese", code: "vi", keywords: "vietnamese tiếng việt", icon: "🇻🇳"),
    TranslationLanguage(name: "Welsh", code: "cy", keywords: "welsh cymraeg", icon: "🏴󠁧󠁢󠁷󠁬󠁳󠁿"),
    TranslationLanguage(name: "Yiddish", code: "yi", keywords: "yiddish ייִדיש", icon: "🕎")
  ]
}
