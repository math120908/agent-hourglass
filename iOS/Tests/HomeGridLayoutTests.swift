import SwiftUI
import Testing
@testable import AgentHourglass

struct HomeGridLayoutTests {
    @Test func compactWidthIsAlwaysOneColumn() {
        #expect(HomeGridLayout.columns(width: 402, sizeClass: .compact, spacing: 10) == 1)
        #expect(HomeGridLayout.columns(width: 1376, sizeClass: .compact, spacing: 10) == 1)
        #expect(HomeGridLayout.columns(width: 1376, sizeClass: nil, spacing: 10) == 1)
    }

    @Test func regularWidthFitsTwoToThreeColumns() {
        #expect(HomeGridLayout.columns(width: 744, sizeClass: .regular, spacing: 10) == 2)  // iPad mini portrait
        #expect(HomeGridLayout.columns(width: 1032, sizeClass: .regular, spacing: 10) == 2)  // iPad Pro 13 portrait
        #expect(HomeGridLayout.columns(width: 1133, sizeClass: .regular, spacing: 10) == 3)  // iPad mini landscape
        #expect(HomeGridLayout.columns(width: 1376, sizeClass: .regular, spacing: 10) == 3)  // iPad Pro 13 landscape
        #expect(HomeGridLayout.columns(width: 3000, sizeClass: .regular, spacing: 10) == 3)
    }

    @Test func narrowRegularWindowFallsBackToOneColumn() {
        #expect(HomeGridLayout.columns(width: 600, sizeClass: .regular, spacing: 10) == 1)
    }

    @Test func unmeasuredWidthStartsAtTwoOnRegular() {
        #expect(HomeGridLayout.columns(width: 0, sizeClass: .regular, spacing: 10) == 2)
        #expect(HomeGridLayout.columns(width: 0, sizeClass: .compact, spacing: 10) == 1)
    }

    @Test func maxContentWidthCapsEachCard() {
        let one: CGFloat = 520 + 32
        let three: CGFloat = 3 * 520 + 2 * 10 + 32
        #expect(HomeGridLayout.maxContentWidth(columns: 1, spacing: 10) == one)
        #expect(HomeGridLayout.maxContentWidth(columns: 3, spacing: 10) == three)
    }
}
