import Foundation

/// 界面文案统一入口。key 用英文原文，值放在 Resources/*.lproj/Localizable.strings。
/// 缺失翻译时回退到 key 本身（`value:` 参数），不会出现空字符串。
func L(_ key: String) -> String {
    NSLocalizedString(key, tableName: nil, bundle: .main, value: key, comment: "")
}
