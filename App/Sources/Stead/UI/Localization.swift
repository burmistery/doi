import Foundation

/// Перевод строки по таблице `Localizable.strings` выбранной в iOS локали
/// (Настройки → Stead → Язык). Для русского языка ключ совпадает с текстом,
/// поэтому непереведённая строка остаётся русской.
func loc(_ key: String) -> String {
    NSLocalizedString(key, comment: "")
}

/// Перевод строки-формата с подстановкой аргументов.
func loc(_ key: String, _ arguments: CVarArg...) -> String {
    String(format: NSLocalizedString(key, comment: ""), arguments: arguments)
}
