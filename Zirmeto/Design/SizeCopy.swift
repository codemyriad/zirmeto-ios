import Foundation
import ZirmetoEngine
import ZirmetoNotebook

/// A size in the shown language by the shared rule (`SizeText`: "443 MB", "1,2 GB" in Italian, "458 Ko" in French),
/// with the units of the Notices table. The model download screen and the On-device models rows use it.
enum SizeCopy {
    static func text(_ bytes: Int64, locale: Locale) -> String {
        switch SizeText(bytes: bytes) {
        case .kilobytes(let kb): String(localized: "\(kb) KB", table: "Notices", comment: "A size under 1 MB")
        case .megabytes(let mb): String(localized: "\(mb) MB", table: "Notices")
        case .gigabyteTenths(let tenths):
            String(localized: "\((Double(tenths) / 10).formatted(.number.precision(.fractionLength(1)).locale(locale))) GB",
                   table: "Notices")
        }
    }
    /// Rounded-up decimal transfer total for the model download offer (D-1662: e.g. 390 MB for all three models,
    /// 28 MB when only voice recognition is missing), using the localized units of the Notices table.
    static func transfer(_ size: ModelDownloadPlan.TransferSize, locale: Locale) -> String {
        switch size {
        case .kilobytes(let kb): String(localized: "\(kb) KB", table: "Notices", comment: "A size under 1 MB")
        case .megabytes(let mb): String(localized: "\(mb) MB", table: "Notices")
        case .gigabyteTenths(let tenths):
            String(localized: "\((Double(tenths) / 10).formatted(.number.precision(.fractionLength(1)).locale(locale))) GB",
                   table: "Notices")
        }
    }

}
