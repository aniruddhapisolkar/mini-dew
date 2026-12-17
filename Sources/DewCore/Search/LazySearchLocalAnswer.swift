import Foundation

/// Answers worked out on the Mac as the person types: sums and
/// percentages, units, the time in a city, and days until a date. No model and no network, so they show in private
/// browsing too. Each reads only text that is unmistakably its kind; anything else is nil and the bar is unchanged:
/// the Answer row is the one ⏎ copies, so a wrong answer is worse than none.
public struct LazySearchLocalAnswer: Equatable, Sendable {
  public enum Kind: Sendable { case sum, percentage, unit, time, days, currency }
  /// What a unit conversion measures.
  public enum Measure: Sendable { case length, mass, temperature, volume, speed }

  public var kind: Kind
  /// What the row shows: the answer.
  public var value: String
  /// What it answers, as read ("15% of 240", "1 cup in fl oz").
  public var question: String
  /// What Copy puts on the clipboard.
  public var copyText: String
  /// A unit conversion's measure (nil for the other kinds).
  public var measure: Measure?
  /// What VoiceOver reads when it isn't the answer and its question: a conversion names its rates' source and day.
  public var spoken: String?
  /// A conversion's rates, cited ("Converted with rates from the European Central Bank, November 12, 2026"), as VoiceOver says it.
  public var note: String?
  /// The same credit for the row's ⓘ, as plain words: `note`, or the words `creditLinks` link where a license asks for
  /// one. Nothing in it is markdown, so the rates server's words are shown as they are.
  public var credit: String? { creditWords ?? note }
  var creditWords: String?
  /// The app's own links in `credit`: its words and their address. Only these are links, never an address in the
  /// server's words.
  public var creditLinks: [CreditLink] = []

  /// A link the app puts in a credit (a license's, where it asks for one).
  public struct CreditLink: Equatable, Sendable {
    public var words: String
    public var url: URL
    public init(words: String, url: URL) { self.words = words; self.url = url }
  }

  /// A credit as the ⓘ shows it: its words as they are, with each of the app's links on its words (the last place they
  /// appear, so a source's name that says them too stays text).
  public static func creditText(_ credit: String, links: [CreditLink]) -> AttributedString {
    var text = AttributedString(credit)
    for link in links {
      if let range = text.range(of: link.words, options: .backwards) { text[range].link = link.url }
    }
    return text
  }

  public init(kind: Kind, value: String, question: String, copyText: String, measure: Measure? = nil, spoken: String? = nil,
              note: String? = nil) {
    self.kind = kind; self.value = value; self.question = question; self.copyText = copyText; self.measure = measure
    self.spoken = spoken; self.note = note
  }

  /// The row's SF Symbol, from the kind of answer: a function for sums, percent, a ruler, scale, thermometer, drop or
  /// gauge for units, a globe for a city's time (the clock is History's filter in the field), a calendar for days until,
  /// and arrows around a dollar for a currency conversion.
  public var symbol: String {
    switch kind {
    case .sum: return "function"
    case .percentage: return "percent"
    case .unit:
      switch measure {
      case .mass: return "scalemass"
      case .temperature: return "thermometer.medium"
      case .volume: return "drop"
      case .speed: return "gauge.with.needle"
      case .length, nil: return "ruler"
      }
    case .time: return "globe"
    case .days: return "calendar"
    case .currency: return "dollarsign.arrow.circlepath"
    }
  }

  /// The answer for `text`, if it's a sum, a percentage, a unit conversion, a currency conversion (from `rates`, the
  /// day's table kept on the Mac), a city's time or days until a date.
  public static func answer(for text: String, now: Date = Date(), timeZone: TimeZone = .current, locale: Locale = .current,
                            rates: CurrencyRates? = nil) -> LazySearchLocalAnswer? {
    var q = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
    guard !q.isEmpty, q.count <= 80 else { return nil }
    for lead in ["what is ", "what's ", "whats ", "calculate ", "convert ", "how much is "] where q.hasPrefix(lead) { q = String(q.dropFirst(lead.count)) }
    if q.hasSuffix("?") { q = String(q.dropLast()).trimmingCharacters(in: .whitespaces) }
    if q.hasSuffix("=") { q = String(q.dropLast()).trimmingCharacters(in: .whitespaces) }
    for (word, symbol) in [(" times ", "*"), (" multiplied by ", "*"), (" x ", "*"), (" plus ", "+"), (" minus ", "-"),
                           (" divided by ", "/"), (" over ", "/")] where q.contains(word) {
      q = q.replacingOccurrences(of: word, with: symbol)
    }
    if let answer = cityTime(q, now: now, locale: locale) ?? daysUntil(q, now: now, timeZone: timeZone) { return answer }
    // Numbers as the Mac's region writes them: "1,5" is one and a half in Germany, "1,500" fifteen hundred in the US.
    guard let numeric = normalizedNumbers(q, locale: locale) else { return nil }
    return percentOf(numeric, locale: locale) ?? arithmetic(numeric, original: q, locale: locale)
      ?? currency(numeric, rates: rates, locale: locale, now: now) ?? units(numeric, locale: locale)
  }

  // MARK: Numbers

  /// A number as the row shows it, never with digits it doesn't hold: a Double keeps about 15 significant digits (3^40
  /// would print …929,000 for …928,801). From 10^15 on, or under a millionth, in scientific notation with 10
  /// significant digits ("1.215766546E19", "1E-7"). Otherwise whole numbers in full and up to 6 places after the point
  /// (2 from 1,000 on), within 15 significant digits ("1,024", "0.666667").
  static func format(_ value: Double, locale: Locale) -> String {
    let formatter = NumberFormatter()
    formatter.locale = locale
    let magnitude = abs(value)
    if magnitude >= 1e15 || (magnitude > 0 && magnitude < 1e-6) {
      formatter.numberStyle = .scientific
      formatter.usesSignificantDigits = true
      formatter.maximumSignificantDigits = 10
    } else {
      formatter.numberStyle = .decimal
      formatter.usesGroupingSeparator = true
      if magnitude >= 1 {
        let wholeDigits = Int(log10(magnitude)) + 1
        formatter.maximumFractionDigits = max(0, min(magnitude >= 1000 ? 2 : 6, 15 - wholeDigits))
      } else {
        formatter.usesSignificantDigits = true
        formatter.maximumSignificantDigits = 6
      }
    }
    return formatter.string(from: NSNumber(value: value)) ?? String(value)
  }

  /// `q` with the region's grouping marks taken out of numbers and its decimal mark made a ".", or nil when a mark is
  /// ambiguous ("1,5" in the US, "1.5" in Germany: neither a group of three nor the decimal mark).
  static func normalizedNumbers(_ q: String, locale: Locale) -> String? {
    let decimal = locale.decimalSeparator ?? ".", grouping = locale.groupingSeparator ?? ","
    var s = q
    if !grouping.isEmpty, grouping != decimal, !grouping.allSatisfy(\.isWhitespace) {
      let mark = NSRegularExpression.escapedPattern(for: grouping)
      // A grouping mark between a digit and exactly three digits.
      s = s.replacingOccurrences(of: "(?<=[0-9])\(mark)(?=[0-9]{3}(?![0-9]))", with: "", options: .regularExpression)
      if s.range(of: "[0-9]\(mark)[0-9]", options: .regularExpression) != nil { return nil }
    }
    if decimal != "." {
      if s.range(of: "[0-9]\\.[0-9]", options: .regularExpression) != nil { return nil }   // "." isn't a decimal mark here
      s = s.replacingOccurrences(of: decimal, with: ".")
    }
    return s
  }

  /// "15% of 240", "15 percent of 240".
  static func percentOf(_ q: String, locale: Locale) -> LazySearchLocalAnswer? {
    let parts = q.replacingOccurrences(of: " percent", with: "%").components(separatedBy: "% of ")
    guard parts.count == 2, let p = Double(parts[0].trimmingCharacters(in: .whitespaces)),
          let n = Arithmetic.evaluate(parts[1]) else { return nil }
    let value = p / 100 * n
    let shown = format(value, locale: locale)
    return LazySearchLocalAnswer(kind: .percentage, value: shown, question: "\(format(p, locale: locale))% of \(format(n, locale: locale))",
                                 copyText: shown)
  }

  /// A sum: two numbers with an operator between them (+ − × ÷ * / ^), brackets, and "%" after a number (a hundredth;
  /// "200 + 10%" is 220, as Calculator has it). `original` is the text before its numbers were normalized.
  static func arithmetic(_ q: String, original: String, locale: Locale) -> LazySearchLocalAnswer? {
    let allowed = CharacterSet(charactersIn: "0123456789.+-*/×÷^%() ")
    guard q.unicodeScalars.allSatisfy(allowed.contains),
          // Two numbers with a binary operator between them: not "15%", "2026", "-3".
          q.range(of: #"[0-9.)%]\s*[-+*/×÷^]\s*[-+(]*\s*[0-9.(]"#, options: .regularExpression) != nil,
          // Not a phone number: "+44 20 7946 0958", "415 555 1234", "555-1234", "1-800-555-1234".
          !q.hasPrefix("+"), original.range(of: #"[0-9]\s+[0-9]"#, options: .regularExpression) == nil,
          !q.allSatisfy({ $0.isNumber || $0 == "-" }),
          // A date or a fraction someone searches: "1/2", "11/10/2026".
          !q.allSatisfy({ $0.isNumber || $0 == "/" }),
          let value = Arithmetic.evaluate(q), value.isFinite else { return nil }
    let shown = format(value, locale: locale)
    return LazySearchLocalAnswer(kind: .sum, value: shown, question: original.replacingOccurrences(of: "*", with: "×"), copyText: shown)
  }

  /// A small recursive-descent reader for sums (no NSExpression: it raises on bad input). Binding, loosest first: + −,
  /// × ÷, unary minus, ^ (so −2^2 is −4), "%".
  enum Arithmetic {
    static func evaluate(_ text: String) -> Double? {
      var reader = Reader(chars: Array(text.filter { !$0.isWhitespace }))
      guard let value = reader.sum(), reader.index == reader.chars.count else { return nil }
      return value
    }

    struct Reader {
      let chars: [Character]
      var index = 0
      var peek: Character? { index < chars.count ? chars[index] : nil }

      mutating func sum() -> Double? {
        guard var value = term()?.value else { return nil }
        while let c = peek, c == "+" || c == "-" {
          index += 1
          guard let rhs = term() else { return nil }
          // A share added or taken off is of what's there: 200 + 10% is 220.
          let amount = rhs.isShare ? value * rhs.value : rhs.value
          value = c == "+" ? value + amount : value - amount
        }
        return value
      }

      /// A product. `isShare`: a single number with "%".
      mutating func term() -> (value: Double, isShare: Bool)? {
        guard let first = unary() else { return nil }
        var value = first.value, single = true
        while let c = peek, "*/×÷".contains(c) {
          index += 1
          single = false
          guard let rhs = unary()?.value else { return nil }
          if c == "/" || c == "÷" { guard rhs != 0 else { return nil }; value /= rhs } else { value *= rhs }
        }
        return (value, single && first.isShare)
      }

      mutating func unary() -> (value: Double, isShare: Bool)? {
        if peek == "-" { index += 1; return unary().map { (-$0.value, $0.isShare) } }
        if peek == "+" { index += 1; return unary() }
        return power()
      }

      mutating func power() -> (value: Double, isShare: Bool)? {
        guard let base = postfix() else { return nil }
        if peek == "^" {
          index += 1
          guard let exponent = unary()?.value else { return nil }
          return (pow(base.value, exponent), false)
        }
        return base
      }

      mutating func postfix() -> (value: Double, isShare: Bool)? {
        guard let value = atom() else { return nil }
        if peek == "%" { index += 1; return (value / 100, true) }
        return (value, false)
      }

      mutating func atom() -> Double? {
        if peek == "(" {
          index += 1
          guard let value = sum(), peek == ")" else { return nil }
          index += 1
          return value
        }
        let start = index
        while let c = peek, c.isNumber || c == "." { index += 1 }
        guard index > start else { return nil }
        return Double(String(chars[start..<index]))
      }
    }
  }

  // MARK: Units

  /// Unit names people type, to Foundation's units. Gallons, pints and fluid ounces are the US ones (Foundation's
  /// `gallons`, `pints`, `fluidOunces`); a cup is the US customary 8 fl oz.
  static let unitNames: [String: Dimension] = {
    var names: [String: Dimension] = [:]
    func add(_ unit: Dimension, _ words: [String]) { for word in words { names[word] = unit } }
    add(UnitLength.millimeters, ["mm", "millimeter", "millimeters", "millimetre", "millimetres"])
    add(UnitLength.centimeters, ["cm", "centimeter", "centimeters", "centimetre", "centimetres"])
    // lint: spelling-ok words people type
    add(UnitLength.meters, ["m", "meter", "meters", "metre", "metres"])
    add(UnitLength.kilometers, ["km", "kilometer", "kilometers", "kilometre", "kilometres"])
    add(UnitLength.inches, ["in", "inch", "inches", "\""])
    add(UnitLength.feet, ["ft", "foot", "feet", "'"])
    add(UnitLength.yards, ["yd", "yard", "yards"])
    add(UnitLength.miles, ["mi", "mile", "miles"])
    add(UnitMass.grams, ["g", "gram", "grams"])
    add(UnitMass.kilograms, ["kg", "kilo", "kilos", "kilogram", "kilograms"])
    add(UnitMass.pounds, ["lb", "lbs", "pound", "pounds"])
    add(UnitMass.ounces, ["oz", "ounce", "ounces"])
    add(UnitMass.stones, ["st", "stone", "stones"])
    add(UnitTemperature.celsius, ["c", "°c", "celsius", "degrees c", "degrees celsius"])
    add(UnitTemperature.fahrenheit, ["f", "°f", "fahrenheit", "degrees f", "degrees fahrenheit"])
    add(UnitTemperature.kelvin, ["k", "kelvin"])
    add(UnitVolume.milliliters, ["ml", "milliliter", "milliliters", "millilitre", "millilitres"])
    // lint: spelling-ok words people type
    add(UnitVolume.liters, ["l", "liter", "liters", "litre", "litres"])
    // The US customary cup (8 fl oz): what recipes mean. Foundation's `cups` is the 240 mL legal cup.
    add(UnitVolume(symbol: "cup", converter: UnitConverterLinear(coefficient: 0.2365882365)), ["cup", "cups"])
    add(UnitVolume.tablespoons, ["tbsp", "tablespoon", "tablespoons"])
    add(UnitVolume.teaspoons, ["tsp", "teaspoon", "teaspoons"])
    add(UnitVolume.fluidOunces, ["fl oz", "floz", "fluid ounce", "fluid ounces"])
    add(UnitVolume.gallons, ["gal", "gallon", "gallons"])
    add(UnitVolume.pints, ["pt", "pint", "pints"])
    add(UnitSpeed.kilometersPerHour, ["km/h", "kmh", "kph"])
    add(UnitSpeed.milesPerHour, ["mph", "mi/h"])
    return names
  }()

  /// "5 km in miles", "72 f to c", "5 in to cm", "how many ounces in a cup" (ounces of a cup's volume: fluid ounces).
  static func units(_ q: String, locale: Locale) -> LazySearchLocalAnswer? {
    var amount: Double, from: String, to: String
    if q.hasPrefix("how many ") {
      // "how many <to> in|are in (a|an|one|<n>) <from>"
      let rest = q.dropFirst("how many ".count)
      let parts = rest.components(separatedBy: " in ")
      guard parts.count == 2 else { return nil }
      to = parts[0].replacingOccurrences(of: " are", with: "").trimmingCharacters(in: .whitespaces)
      var tail = parts[1].trimmingCharacters(in: .whitespaces)
      amount = 1
      for article in ["a ", "an ", "one "] where tail.hasPrefix(article) { tail = String(tail.dropFirst(article.count)) }
      if let space = tail.firstIndex(of: " "), let n = Double(tail[..<space]) { amount = n; tail = String(tail[tail.index(after: space)...]) }
      from = tail
    } else {
      // "<n> <from> in|to|as <to>": the last of them ("5 in to cm": inches to centimetres).
      guard let separator = [" in ", " to ", " as "].compactMap({ q.range(of: $0, options: .backwards) }).max(by: { $0.lowerBound < $1.lowerBound })
      else { return nil }
      let left = q[..<separator.lowerBound].trimmingCharacters(in: .whitespaces)
      to = q[separator.upperBound...].trimmingCharacters(in: .whitespaces)
      let digits = left.prefix { $0.isNumber || $0 == "." || $0 == "-" }
      guard let n = Double(digits) else { return nil }
      amount = n
      from = left.dropFirst(digits.count).trimmingCharacters(in: .whitespaces)
    }
    guard var fromUnit = unitNames[from], var toUnit = unitNames[to] else { return nil }
    // Ounces of a volume are fluid ounces.
    if fromUnit is UnitVolume, toUnit == UnitMass.ounces { toUnit = UnitVolume.fluidOunces }
    if toUnit is UnitVolume, fromUnit == UnitMass.ounces { fromUnit = UnitVolume.fluidOunces }
    guard kind(of: fromUnit) != nil, kind(of: fromUnit) == kind(of: toUnit) else { return nil }
    let converted = Measurement(value: amount, unit: fromUnit).converted(to: toUnit)
    let formatter = MeasurementFormatter()
    formatter.locale = locale
    formatter.unitOptions = .providedUnit
    formatter.unitStyle = .medium
    formatter.numberFormatter.maximumFractionDigits = 2
    let shown = formatter.string(from: converted)
    let asked = formatter.string(from: Measurement(value: amount, unit: fromUnit))
    return LazySearchLocalAnswer(kind: .unit, value: shown, question: asked,
                                 copyText: formatter.numberFormatter.string(from: NSNumber(value: converted.value)) ?? shown,
                                 measure: kind(of: toUnit))
  }

  /// Which kind of measure a unit is (Foundation's own units are private subclasses, so their types don't compare).
  static func kind(of unit: Dimension) -> Measure? {
    if unit is UnitLength { return .length }
    if unit is UnitMass { return .mass }
    if unit is UnitTemperature { return .temperature }
    if unit is UnitVolume { return .volume }
    if unit is UnitSpeed { return .speed }
    return nil
  }

  // MARK: Time

  /// The cities a time zone is named after ("tokyo" → Asia/Tokyo, "new york" → America/New_York), plus common ones that
  /// share another's zone or that the system's list names otherwise (Kolkata is "Asia/Calcutta" on some systems).
  static let cities: [String: String] = {
    var map: [String: String] = [:]
    for id in TimeZone.knownTimeZoneIdentifiers {
      guard let city = id.split(separator: "/").last, id.contains("/") else { continue }
      map[city.replacingOccurrences(of: "_", with: " ").lowercased()] = id
    }
    let extra = ["san francisco": "America/Los_Angeles", "seattle": "America/Los_Angeles", "boston": "America/New_York",
                 "washington": "America/New_York", "miami": "America/New_York", "austin": "America/Chicago",
                 "dallas": "America/Chicago", "beijing": "Asia/Shanghai", "kolkata": "Asia/Kolkata", "calcutta": "Asia/Kolkata",
                 "mumbai": "Asia/Kolkata", "delhi": "Asia/Kolkata", "new delhi": "Asia/Kolkata", "bangalore": "Asia/Kolkata",
                 "bengaluru": "Asia/Kolkata", "munich": "Europe/Berlin", "barcelona": "Europe/Madrid", "milan": "Europe/Rome",
                 "osaka": "Asia/Tokyo", "kyoto": "Asia/Tokyo", "sf": "America/Los_Angeles", "nyc": "America/New_York",
                 "la": "America/Los_Angeles"]
    map.merge(extra) { _, new in new }
    return map
  }()

  /// How the row names a city typed as an abbreviation.
  static let cityNames = ["sf": "San Francisco", "la": "Los Angeles", "nyc": "New York"]

  /// "time in tokyo", "what time is it in new york", "tokyo time".
  static func cityTime(_ q: String, now: Date, locale: Locale) -> LazySearchLocalAnswer? {
    var city: String?
    for lead in ["time in ", "what time is it in ", "time is it in ", "current time in ", "the time in "] where q.hasPrefix(lead) {
      city = String(q.dropFirst(lead.count))
    }
    if city == nil, q.hasSuffix(" time") { city = String(q.dropLast(" time".count)) }
    guard let name = city?.trimmingCharacters(in: .whitespaces), let id = cities[name],
          let zone = TimeZone(identifier: id) ?? (id == "Asia/Kolkata" ? TimeZone(identifier: "Asia/Calcutta") : nil) else { return nil }
    let time = DateFormatter()
    time.locale = locale
    time.timeZone = zone
    time.dateStyle = .none
    time.timeStyle = .short
    let day = DateFormatter()
    day.locale = locale
    day.timeZone = zone
    day.setLocalizedDateFormatFromTemplate("EEEE")
    let shown = time.string(from: now)
    let place = cityNames[name] ?? name.split(separator: " ").map { $0.capitalized }.joined(separator: " ")
    return LazySearchLocalAnswer(kind: .time, value: shown, question: "\(place) · \(day.string(from: now))", copyText: shown)
  }

  /// "days until christmas", "days until new year", "days until 14 february" / "february 14". No answer for a day the
  /// year doesn't have (February 29 outside a leap year, February 30).
  static func daysUntil(_ q: String, now: Date, timeZone: TimeZone) -> LazySearchLocalAnswer? {
    var rest: Substring
    if q.hasPrefix("days until ") { rest = q.dropFirst("days until ".count) }
    else if q.hasPrefix("how many days until ") { rest = q.dropFirst("how many days until ".count) }
    else if q.hasPrefix("days till ") { rest = q.dropFirst("days till ".count) }
    else { return nil }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    let today = calendar.startOfDay(for: now)
    let year = calendar.component(.year, from: today)
    var month: Int?, dayOfMonth: Int?, label: String
    let named: [String: (Int, Int)] = ["christmas": (12, 25), "christmas day": (12, 25), "new year": (1, 1), "new years": (1, 1),
                                       "new year's": (1, 1), "new year's day": (1, 1), "halloween": (10, 31), "valentine's day": (2, 14),
                                       "valentines day": (2, 14)]
    if let (m, d) = named[String(rest)] {
      month = m; dayOfMonth = d; label = String(rest).capitalized
    } else {
      let months = ["january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december"]
      let words = rest.split(separator: " ").map(String.init)
      guard words.count == 2 else { return nil }
      if let m = months.firstIndex(where: { $0.hasPrefix(words[0]) && words[0].count >= 3 }), let d = Int(words[1]) { month = m + 1; dayOfMonth = d }
      else if let d = Int(words[0]), let m = months.firstIndex(where: { $0.hasPrefix(words[1]) && words[1].count >= 3 }) { month = m + 1; dayOfMonth = d }
      label = rest.split(separator: " ").map { $0.capitalized }.joined(separator: " ")
    }
    guard let month, let dayOfMonth else { return nil }
    // That day this year, else next year's; only if the calendar has it (no rolling February 30 into March).
    func date(in year: Int) -> Date? {
      guard let date = calendar.date(from: DateComponents(year: year, month: month, day: dayOfMonth)),
            calendar.component(.month, from: date) == month, calendar.component(.day, from: date) == dayOfMonth else { return nil }
      return date
    }
    guard let thisYear = date(in: year) else { return nil }
    var target = thisYear
    if target < today { guard let next = date(in: year + 1) else { return nil }; target = next }
    let days = calendar.dateComponents([.day], from: today, to: target).day ?? 0
    let shown = days == 0 ? "Today" : days == 1 ? "1 day" : "\(days) days"
    return LazySearchLocalAnswer(kind: .days, value: shown, question: "until \(label)", copyText: days == 0 ? "0" : "\(days)")
  }
}
