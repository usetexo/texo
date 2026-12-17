import Foundation

///
///
/// ```text
/// ```
///
///
public func isMeasuredViewport(
    columns: UInt16,
    rows: UInt16,
    cellWidthPixels: UInt32,
    cellHeightPixels: UInt32
) -> Bool {
    columns > 0 && rows > 0 && cellWidthPixels > 0 && cellHeightPixels > 0
}
