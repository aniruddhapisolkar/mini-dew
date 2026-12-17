import Foundation

/// Currency conversions among Lazy Search's answers on the Mac: "5 usd in
/// eur", "€20 to yen", "20 euros in dollars", from the day's table Dew keeps on the Mac (`CurrencyRates`). Nothing typed
/// leaves the Mac. As with every answer, a wrong one is worse than none: a name that could be more than one currency
/// ("kr", or "dollars" on a Mac set to a region with its own dollar) and a currency the table lacks get no answer.
extension LazySearchLocalAnswer {
  /// A currency's names and symbols as people type them: `main` is what it means, unless the Mac's region uses one of
  /// `also` or `conflicts` (a Canadian's "$" is CAD, a Taiwanese "$" TWD), which it means then, or nothing when the
  /// table lacks it (a Jamaican "$"). No `main`: it needs the region to say which ("dinars").
  struct CurrencyName {
    var main: String?
    var also: [String] = []
    var conflicts: [String] = []
  }

  static let otherDollars = ["TWD", "JMD", "TTD", "BSD", "BBD", "BZD", "FJD", "LRD", "NAD", "SRD", "GYD", "KYD", "XCD", "BMD", "SBD"]
  static let otherPesos = ["ARS", "CLP", "COP", "CUP", "DOP", "UYU"]
  static let dollar = CurrencyName(main: "USD", also: ["CAD", "AUD", "NZD", "SGD", "HKD"], conflicts: otherDollars)
  /// "$" is also the peso's sign: Mexico's (in the table) and Argentina's, Chile's… (not; about 1000× off in Argentina).
  static let dollarSign = CurrencyName(main: "USD", also: dollar.also + ["MXN"], conflicts: otherDollars + otherPesos)
  static let pound = CurrencyName(main: "GBP", conflicts: ["EGP", "LBP", "SYP", "SDG", "SSP", "GIP", "FKP"])
  static let rupee = CurrencyName(main: "INR", conflicts: ["PKR", "LKR", "NPR", "MUR", "SCR"])
  static let peso = CurrencyName(main: "MXN", also: ["PHP"], conflicts: otherPesos)
  // Several currencies, none the obvious one: only where the region says which.
  static let dirham = CurrencyName(also: ["AED", "MAD"])
  static let riyal = CurrencyName(also: ["SAR", "QAR", "OMR", "YER", "IRR"])
  static let dinar = CurrencyName(also: ["KWD", "BHD", "JOD", "IQD", "DZD", "TND", "RSD", "LYD"])
  static let shilling = CurrencyName(also: ["KES", "TZS", "UGX", "SOS"])
  static let krone = CurrencyName(also: ["NOK", "DKK"])

  static let currencyNames: [String: CurrencyName] = {
    var names: [String: CurrencyName] = [:]
    func add(_ name: CurrencyName, _ words: [String]) { for word in words { names[word] = name } }
    func add(_ code: String, _ words: [String]) { add(CurrencyName(main: code), words) }
    add(dollarSign, ["$"])
    add(dollar, ["dollar", "dollars", "buck", "bucks"])
    add("USD", ["us$", "us dollar", "us dollars", "american dollar", "american dollars"])
    add("CAD", ["c$", "ca$", "cad$", "canadian dollar", "canadian dollars"])
    add("AUD", ["a$", "au$", "australian dollar", "australian dollars", "aussie dollar", "aussie dollars"])
    add("NZD", ["nz$", "new zealand dollar", "new zealand dollars"])
    add("SGD", ["s$", "singapore dollar", "singapore dollars"])
    add("HKD", ["hk$", "hong kong dollar", "hong kong dollars"])
    add("EUR", ["€", "euro", "euros"])
    add(pound, ["£", "pound", "pounds", "quid"])
    add("GBP", ["sterling", "pound sterling", "pounds sterling", "british pound", "british pounds"])
    add(CurrencyName(main: "JPY", also: ["CNY"]), ["¥"])
    add("JPY", ["yen", "japanese yen"])
    add("CNY", ["yuan", "renminbi", "rmb", "chinese yuan"])
    add(rupee, ["₹", "rupee", "rupees", "rs"])
    add("INR", ["indian rupee", "indian rupees"])
    add(CurrencyName(main: "KRW", conflicts: ["KPW"]), ["₩", "won"])
    add("KRW", ["korean won", "south korean won"])
    // The CFA, CFP, Congolese, Guinean, Rwandan, Burundian, Djiboutian and Comorian francs aren't in the table.
    add(CurrencyName(main: "CHF", conflicts: ["XOF", "XAF", "XPF", "CDF", "GNF", "RWF", "BIF", "DJF", "KMF"]), ["franc", "francs"])
    add("CHF", ["swiss franc", "swiss francs"])
    add("BRL", ["r$", "real", "reais", "brazilian real", "brazilian reais"])
    add(peso, ["peso", "pesos"])
    add("MXN", ["mexican peso", "mexican pesos"])
    add("PHP", ["₱", "philippine peso", "philippine pesos"])
    add(CurrencyName(also: ["SEK", "NOK", "DKK", "ISK"]), ["kr"])
    add(CurrencyName(main: "SEK", also: ["ISK"]), ["krona"])
    add("SEK", ["kronor", "swedish krona", "swedish kronor"])
    add(krone, ["krone", "kroner"])
    add("NOK", ["norwegian krone", "norwegian kroner"])
    add("DKK", ["danish krone", "danish kroner"])
    add("PLN", ["zł", "zloty", "zlotys", "złoty", "polish zloty"])
    add(CurrencyName(main: "TRY", conflicts: ["LBP", "SYP"]), ["lira"])
    add("TRY", ["₺", "turkish lira"])
    add("ZAR", ["rand", "south african rand"])
    add("THB", ["฿", "baht", "thai baht"])
    add("MYR", ["ringgit", "malaysian ringgit"])
    add("IDR", ["rupiah", "indonesian rupiah"])
    add("ILS", ["₪", "shekel", "shekels", "nis", "israeli shekel", "israeli shekels"])
    add("HUF", ["forint", "forints", "hungarian forint"])
    add("CZK", ["kč", "koruna", "czech koruna"])
    add("RON", ["leu", "lei", "romanian leu"])
    // The currencies from the pegs, the National Bank of Kazakhstan and HMRC.
    add(dirham, ["dirham", "dirhams", "dhs"])
    add("AED", ["uae dirham", "uae dirhams", "emirati dirham", "emirati dirhams"])
    add("MAD", ["moroccan dirham", "moroccan dirhams"])
    add(riyal, ["riyal", "riyals", "rial", "rials"])
    add("SAR", ["saudi riyal", "saudi riyals"])
    add("QAR", ["qatari riyal", "qatari riyals"])
    add("OMR", ["omani rial", "omani rials"])
    add(dinar, ["dinar", "dinars"])
    add("KWD", ["kuwaiti dinar", "kuwaiti dinars"])
    add("BHD", ["bahraini dinar", "bahraini dinars"])
    add("JOD", ["jordanian dinar", "jordanian dinars"])
    add(shilling, ["shilling", "shillings"])
    add("KES", ["kenyan shilling", "kenyan shillings"])
    add("TWD", ["nt$", "new taiwan dollar", "new taiwan dollars", "taiwan dollar", "taiwan dollars"])
    add("VND", ["₫", "dong", "vietnamese dong"])
    add("PKR", ["pakistani rupee", "pakistani rupees"])
    add("LKR", ["sri lankan rupee", "sri lankan rupees"])
    add("BDT", ["৳", "taka"])
    add("KZT", ["₸", "tenge"])
    add("NGN", ["₦", "naira"])
    add("GHS", ["₵", "cedi", "cedis"])
    add("UAH", ["₴", "hryvnia", "hryvnias", "hryvnya"])
    add("EGP", ["egyptian pound", "egyptian pounds"])
    add("ARS", ["argentine peso", "argentine pesos", "argentinian peso", "argentinian pesos"])
    add("CLP", ["chilean peso", "chilean pesos"])
    add("COP", ["colombian peso", "colombian pesos"])
    add("PEN", ["s/", "sol", "soles", "peruvian sol", "peruvian soles"])
    add("GEL", ["₾", "lari"])
    add("AMD", ["֏", "dram", "drams"])
    add("MMK", ["kyat", "kyats"])
    add("XOF", ["cfa franc", "cfa francs"])
    return names
  }()

  /// The currency `name` means here, if the table has it: an ISO code the table has ("usd"), else a name or symbol, read
  /// through the Mac's region where it could be more than one.
  static func currencyCode(_ name: String, rates: CurrencyRates, locale: Locale) -> String? {
    let word = name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    let upper = word.uppercased()
    if upper.count == 3, upper.allSatisfy(\.isLetter), rates.rate(upper) != nil { return upper }
    guard let named = currencyNames[word] else { return nil }
    let region = locale.currency?.identifier
    let code: String?
    // The region's own currency of that name when it's one (the table having it, else no answer: a Taiwanese "$" is
    // TWD), else the name's usual one.
    if let region, region == named.main || named.also.contains(region) || named.conflicts.contains(region) {
      code = region
    } else {
      code = named.main
    }
    return code.flatMap { rates.rate($0) != nil ? $0 : nil }
  }

  /// "5 usd in eur", "€20 to yen", "20 eur to $", "1,500 yen in usd" (numbers already in "." form,
  /// `normalizedNumbers`). The amount and its currency on the left, in either order; in, to, into or as; a currency on
  /// the right.
  static func currency(_ q: String, rates: CurrencyRates?, locale: Locale, now: Date) -> LazySearchLocalAnswer? {
    guard let rates, let match = currencyPattern.firstMatch(in: q, range: NSRange(q.startIndex..., in: q)),
          let leftRange = Range(match.range(at: 1), in: q), let rightRange = Range(match.range(at: 2), in: q) else { return nil }
    let left = String(q[leftRange]), right = String(q[rightRange]).trimmingCharacters(in: .whitespaces)
    guard let number = amountPattern.firstMatch(in: left, range: NSRange(left.startIndex..., in: left)),
          let numberRange = Range(number.range, in: left), let amount = Double(left[numberRange]), amount < 1e15 else { return nil }
    let name = (String(left[..<numberRange.lowerBound]) + " " + String(left[numberRange.upperBound...]))
      .trimmingCharacters(in: .whitespaces)
    guard !name.isEmpty, !name.contains(where: \.isNumber), let from = currencyCode(name, rates: rates, locale: locale),
          let to = currencyCode(right, rates: rates, locale: locale), from != to,
          let conversion = rates.conversion(amount, from: from, to: to), conversion.value.isFinite, conversion.value < 1e15
    else { return nil }
    let converted = conversion.value, cited = conversion.cited
    // The sources the conversion used (`CurrencyRates.conversion`), and their oldest day. Rates too old for their kind
    // (a month for a day's, 40 days for a month's; a Mac offline that long) answer nothing: the date on the row wouldn't
    // make them right.
    for (_, source) in cited {
      guard let day = CurrencyRates.day(source.date), now.timeIntervalSince(day) < Self.maxAge(source) else { return nil }
    }
    guard let day = cited.compactMap({ CurrencyRates.day($0.source.date) }).min() else { return nil }

    let money = NumberFormatter()
    money.locale = locale
    money.numberStyle = .currency
    money.currencyCode = to
    money.roundingMode = .halfUp
    let digits = money.maximumFractionDigits
    // Nothing that rounds to zero ("1 idr in jpy" at no digits): "¥0" reads as worthless, not as small.
    let unit = pow(10, Double(digits))
    guard (converted * unit).rounded(.toNearestOrAwayFromZero) >= 1 else { return nil }
    let plain = NumberFormatter()
    plain.locale = locale
    plain.numberStyle = .decimal
    plain.usesGroupingSeparator = false
    plain.minimumFractionDigits = digits
    plain.maximumFractionDigits = digits
    plain.roundingMode = .halfUp
    let asked = NumberFormatter()
    asked.locale = locale
    asked.numberStyle = .decimal
    asked.maximumFractionDigits = 2
    asked.roundingMode = .halfUp
    guard let shown = money.string(from: NSNumber(value: converted)), let copy = plain.string(from: NSNumber(value: converted)),
          let amountShown = asked.string(from: NSNumber(value: amount)) else { return nil }

    // The row says only what was asked ("20 USD"); "rates from Nov 2" too when the rates are more than 3 days old (kept
    // offline), a weekend's Friday rates on Monday not counting; with the year when it isn't this one. The source and
    // its day are cited by the row's ⓘ and to VoiceOver (the ECB asks to be cited).
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    let age = calendar.dateComponents([.day], from: calendar.startOfDay(for: day), to: calendar.startOfDay(for: now)).day ?? 0
    let sameYear = calendar.component(.year, from: day) == calendar.component(.year, from: now)
    let short = DateFormatter(), long = DateFormatter()
    for formatter in [short, long] {
      formatter.locale = locale
      formatter.timeZone = calendar.timeZone
    }
    short.setLocalizedDateFormatFromTemplate(sameYear ? "dMMM" : "dMMMy")
    long.setLocalizedDateFormatFromTemplate("dMMMMy")
    let typed = "\(amountShown) \(from)"
    let question = age > Self.staleAfterDays ? "\(typed) · rates from \(short.string(from: day))" : typed
    // "Converted with rates from the European Central Bank, November 12, 2026, and the Central Bank of the UAE's peg of
    // 3.6725 AED to the US dollar": each source as it names itself (the table's own with "the"), a peg without a day.
    // "Converted with": a conversion is a figure worked out from the source's, and the ECB's terms (the BCEAO's and
    // the CBB's too) ask for a modified figure to say so.
    let named = cited.map { key, source -> String in
      let name = key == rates.source ? "the \(source.name)" : source.name
      if CurrencyRates.isPeg(key) { return name }
      return "\(name), \(CurrencyRates.day(source.date).map { long.string(from: $0) } ?? source.date)"
    }
    // Then each cited source's notice, as its license asks (HMRC's OGL v3.0 statement), its own full stop dropped: the
    // spoken text ends the note with one.
    let notices = cited.compactMap { $0.source.notice }.map { $0.hasSuffix(".") ? String($0.dropLast()) : $0 }
    let note = (["Converted with rates from " + named.joined(separator: ", and ")] + notices).joined(separator: ". ")
    // The ⓘ's credit: the same words, and the license's link where it asks for one ("where possible", OGL v3.0's terms:
    // HMRC's). The ECB's, Kazakhstan's and the pegs' ask for their names only. The server's words stay plain words; the
    // link is the app's own, on the license's name, to a web address.
    var links: [LazySearchLocalAnswer.CreditLink] = []
    let linked = cited.compactMap { side -> String? in
      guard let notice = side.source.notice else { return nil }
      let text = notice.hasSuffix(".") ? String(notice.dropLast()) : notice
      guard let url = side.source.licenseURL.flatMap(Self.licenseURL) else { return text }
      let license = "Open Government Licence v3.0"
      links.append(LazySearchLocalAnswer.CreditLink(words: text.contains(license) ? license : "license", url: url))
      return text.contains(license) ? text : "\(text) (license)"
    }
    var answer = LazySearchLocalAnswer(kind: .currency, value: shown, question: question, copyText: copy,
                                       spoken: "\(shown), \(question). \(note).", note: note)
    let credit = (["Converted with rates from " + named.joined(separator: ", and ")] + linked).joined(separator: ". ")
    if credit != note { answer.creditWords = credit }
    answer.creditLinks = links
    return answer
  }

  /// A license's address for its link: http or https with a host only.
  static func licenseURL(_ text: String) -> URL? {
    guard let url = URL(string: text), let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
          url.host?.isEmpty == false else { return nil }
    return url
  }

  /// Older rates answer nothing: 30 days for a day's rates, 40 for a month's (HMRC's), whose day is its 1st.
  static let maxAge: TimeInterval = 30 * 24 * 60 * 60
  static func maxAge(_ source: CurrencyRates.Source) -> TimeInterval {
    source.cadence == "monthly" ? 40 * 24 * 60 * 60 : maxAge
  }
  /// Rates more days old than this say their day on the row.
  static let staleAfterDays = 3

  /// The amount and its currency, then in, to, into or as, then a currency.
  static let currencyPattern = try! NSRegularExpression(pattern: "^(.{1,30}?)\\s+(?:in|to|into|as)\\s+([^0-9]{1,30})$")
  static let amountPattern = try! NSRegularExpression(pattern: "[0-9]+(?:\\.[0-9]+)?")
}
