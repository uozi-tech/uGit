import AppKit

/// 给 `addCursorRect(_:cursor:)` 用的矩形：先和可见区求交，只留非空、有限的。
///
/// `addCursorRect` 收到 `CGRect.null`（不相交时的交集，原点无穷大）或无穷大的矩形会断言失败、抛
/// NSInternalInconsistencyException，整个 App 闪退。视图在滚动视图里滚出可见区、还没进可见区
/// （`visibleRect` 为空）、或文字容器按「不折行」开到 `greatestFiniteMagnitude` 宽时都会碰上。
/// 凡是在 `resetCursorRects` 里自己挂矩形的视图都过一遍这里。
enum CursorRects {
    static func clipped(_ rects: [NSRect], to visible: NSRect) -> [NSRect] {
        guard isUsable(visible) else { return [] }
        return rects.compactMap { rect in
            let clipped = rect.intersection(visible)
            return isUsable(clipped) ? clipped : nil
        }
    }

    static func clipped(_ rect: NSRect, to visible: NSRect) -> NSRect? {
        clipped([rect], to: visible).first
    }

    private static func isUsable(_ rect: NSRect) -> Bool {
        !rect.isNull && !rect.isInfinite && !rect.isEmpty
            && rect.origin.x.isFinite && rect.origin.y.isFinite && rect.width.isFinite && rect.height.isFinite
    }
}
