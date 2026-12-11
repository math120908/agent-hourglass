import SwiftUI

/// Column math for the Home card list: one column on compact width (iPhone, narrow iPad windows),
/// two or three on regular width, with each card held to a readable width.
enum HomeGridLayout {
    static let horizontalPadding: CGFloat = 16
    static let minCardWidth: CGFloat = 340
    static let maxCardWidth: CGFloat = 520
    static let maxColumns = 3

    /// Columns for a container `width` wide (padding included); compact width is always one.
    static func columns(width: CGFloat, sizeClass: UserInterfaceSizeClass?, spacing: CGFloat) -> Int {
        guard sizeClass == .regular else { return 1 }
        // Width is unmeasured on the first frame; start at two so iPad doesn't flash one wide column.
        guard width > 0 else { return 2 }
        let content = width - 2 * horizontalPadding
        let fit = Int(((content + spacing) / (minCardWidth + spacing)).rounded(.down))
        return min(max(fit, 1), maxColumns)
    }

    /// Widest the padded content may grow for `columns` cards, so cards stop short of absurd widths.
    static func maxContentWidth(columns: Int, spacing: CGFloat) -> CGFloat {
        let n = CGFloat(max(columns, 1))
        return n * maxCardWidth + (n - 1) * spacing + 2 * horizontalPadding
    }
}
