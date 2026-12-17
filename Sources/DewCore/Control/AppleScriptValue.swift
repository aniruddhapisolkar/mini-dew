import Foundation

/// A page script's result, as AppleScript gets it from `execute … javascript`: the JSON
/// `dew js` answers with, as AppleScript's own values. Text is text, a whole number integer (real past 32 bits, as
/// AppleScript has no wider integer), any other number real, true and false booleans, an array a list, an object a
/// record (its keys as the record's user fields, so `foo of result` reads `{foo: 1}`), null and undefined missing value.
public enum AppleScriptValue {
  /// 'usrf': a record's fields under names AppleScript doesn't know (keyASUserRecordFields).
  static let userRecordFields: FourCharCode = 0x7573_7266
  /// 'msng': missing value (cMissingValue).
  static let missingValue: FourCharCode = 0x6D73_6E67

  /// `json` (what `dew js --json` prints) as an AppleScript value; nil when it isn't JSON.
  public static func descriptor(fromJSON json: String) -> NSAppleEventDescriptor? {
    guard let value = try? JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed]) else { return nil }
    return descriptor(for: value)
  }

  /// A value `JSONSerialization` made, as an AppleScript value.
  public static func descriptor(for value: Any) -> NSAppleEventDescriptor {
    switch value {
    case let text as String:
      return NSAppleEventDescriptor(string: text)
    case let number as NSNumber:
      if CFGetTypeID(number) == CFBooleanGetTypeID() { return NSAppleEventDescriptor(boolean: number.boolValue) }
      let double = number.doubleValue
      if double.rounded() == double, abs(double) <= Double(Int32.max) { return NSAppleEventDescriptor(int32: Int32(double)) }
      return NSAppleEventDescriptor(double: double)
    case let array as [Any]:
      let list = NSAppleEventDescriptor.list()
      for (index, item) in array.enumerated() { list.insert(descriptor(for: item), at: index + 1) }
      return list
    case let object as [String: Any]:
      let fields = NSAppleEventDescriptor.list()
      for key in object.keys.sorted() {
        fields.insert(NSAppleEventDescriptor(string: key), at: 0)
        fields.insert(descriptor(for: object[key]!), at: 0)
      }
      let record = NSAppleEventDescriptor.record()
      record.setDescriptor(fields, forKeyword: userRecordFields)
      return record
    default:
      return NSAppleEventDescriptor(typeCode: missingValue)
    }
  }
}
