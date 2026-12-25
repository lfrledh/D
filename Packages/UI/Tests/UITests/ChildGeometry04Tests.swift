import Foundation
import Testing
@testable import UI

/// Deterministic proposals only. Hosted button positions and accessibility
/// require the separate, live layout checks for each owning page.
struct ChildGeometry04Tests {
    typealias Panel = WorkbenchChildPanelSize
    private let windows = [
        CGSize(width: 1024, height: 580), CGSize(width: 1080, height: 580),
        CGSize(width: 1280, height: 820), CGSize(width: 1920, height: 1080),
        CGSize(width: 660, height: 420)
    ]

    @Test func contentDrivenCategoriesScaleBeforeCapping() {
        #expect(Panel() == .read)
        let widths: [(Panel, CGFloat)] = [(.ask, 360), (.form, 460), (.read, 640)]
        for window in windows {
            for font: CGFloat in [12, 13, 28] {
                for (category, base) in widths {
                    for height: CGFloat in [128, 580, 8_000] {
                        let result = category.resolve(in: window, content: .init(width: 5_000, height: height), fontSize: font)
                        let width = min(window.width - 48, base * font / 13)
                        #expect(abs(result.width - width) < 0.001)
                        #expect(result.height == min(window.height - 48, height))
                        let frame = Panel.frame(in: .init(origin: .zero, size: window), size: result)
                        #expect(frame.minX >= 24 && frame.maxX <= window.width - 24)
                        #expect(frame.minY >= 24 && frame.maxY <= window.height - 24)
                    }
                }
            }
        }
    }

    @Test func browserAndSelfTitledSettingsUseTheSameWindowLimits() {
        for window in windows {
            let result = Panel.browse.resolve(in: window)
            #expect(Panel.settings.resolve(in: window) == result)
            #expect(result.width == min(window.width - 48, min(1200, max(720, window.width * 0.82))))
            #expect(result.height == min(window.height - 48, min(860, max(480, window.height * 0.86))))
        }
        #expect(Panel.browse.resolve(in: .init(width: 660, height: 420)) == .init(width: 612, height: 372))
        #expect(Panel.browse.resolve(in: .init(width: 1920, height: 1080)) == .init(width: 1200, height: 860))
    }

    @Test func portraitLandscapeAndSquareMediaFitWithoutStretching() {
        for window in windows {
            for picture in [CGSize(width: 9, height: 16), .init(width: 16, height: 9), .init(width: 1, height: 1)] {
                let result = Panel.media.resolve(in: window, content: picture)
                let ratio = picture.width / picture.height
                #expect(result == Panel.media.resolve(in: window, content: .zero, mediaAspectRatio: ratio))
                #expect(abs(result.width / result.height - ratio) < 0.001)
                #expect(result.width <= min(window.width * 0.86, window.width - 48))
                #expect(result.height <= min(window.height * 0.86, window.height - 48))
            }
            #expect(Panel.media.resolve(in: window, content: .zero, mediaAspectRatio: .nan) == Panel.media.resolve(in: window))
        }
    }

    @Test func actionsShareSpaceAndStackWhenLabelsNeedMoreRoom() {
        let pair = Panel.ask.actionSlots(count: 2, widest: 120, available: 336)
        #expect(!pair.stacked && pair.width == 164)
        let form = Panel.form.actionSlots(count: 2, widest: 110, available: 436)
        #expect(!form.stacked && form.width == 110)
        let narrow = Panel.ask.actionSlots(count: 2, widest: 180, available: 310)
        #expect(narrow.stacked && narrow.width == 310)
        let triple = Panel.ask.actionSlots(count: 3, widest: 110, available: 336)
        #expect(triple.stacked && triple.width == 336)
    }

    @Test func growingAndShrinkingKeepTopUnlessFooterWouldOverflow() {
        let bounds = CGRect(x: 0, y: 0, width: 1024, height: 580)
        let start = Panel.frame(in: bounds, size: .init(width: 460, height: 152))
        let taller = Panel.frame(in: bounds, size: .init(width: 460, height: 290), top: start.minY)
        let shorter = Panel.frame(in: bounds, size: .init(width: 460, height: 116), top: taller.minY)
        #expect(taller.minY == start.minY && shorter.minY == start.minY)
        let full = Panel.frame(in: bounds, size: Panel.form.resolve(in: bounds.size), top: shorter.minY)
        #expect(full.minY == 24 && full.maxY == bounds.maxY - 24)
        let dragged = Panel.frame(in: bounds, size: full.size, dragged: .init(x: -50, y: 800))
        #expect(dragged.minX == 8 && dragged.maxY == bounds.maxY - 8)
    }

    @MainActor @Test func popoversFitContentAndAvoidTheirTriggersOnShortWindows() {
        let area = CGRect(x: 8, y: 8, width: 1008, height: 564)
        let window = CGSize(width: 1024, height: 580)
        let compact = CGSize(width: 206, height: 110)
        #expect(Panel.popover.resolve(in: window, content: compact) == compact)
        let filters = Panel.popover.resolve(in: window, content: .init(width: 400, height: 580))
        #expect(filters == CGSize(width: 360, height: 532))
        for trigger in [CGRect(x: 12, y: 12, width: 32, height: 28),
                        CGRect(x: 973, y: 538, width: 32, height: 28),
                        CGRect(x: 464, y: 278, width: 96, height: 28)] {
            for size in [compact, filters] {
                let frame = Panel.popoverFrame(size: size, anchor: trigger, area: area)
                #expect(area.contains(frame))
                #expect(!trigger.intersects(frame))
                #expect(frame.size == size)
            }
        }
    }
}
