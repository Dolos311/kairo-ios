import Foundation

/// Geometry rules for the floating Space control.
/// Offsets are relative to the top-trailing anchor: x=0 is right aligned,
/// and the minimum x offset places the complete control 12 pt from the left edge.
enum FloatingOrbLayout {
    static func horizontalOffset(_ proposed: CGFloat,
                                 containerWidth: CGFloat,
                                 orbWidth: CGFloat,
                                 inset: CGFloat = 12) -> CGFloat {
        let minimum = -max(0, containerWidth - orbWidth - inset * 2)
        return min(max(proposed, minimum), 0)
    }

    static func snappedHorizontalOffset(_ proposed: CGFloat,
                                        containerWidth: CGFloat,
                                        orbWidth: CGFloat,
                                        inset: CGFloat = 12) -> CGFloat {
        let bounded = horizontalOffset(proposed, containerWidth: containerWidth, orbWidth: orbWidth, inset: inset)
        let minimum = -max(0, containerWidth - orbWidth - inset * 2)
        return bounded < minimum / 2 ? minimum : 0
    }

    /// y is the distance below the top inset, excluding half the orb height.
    static func verticalOffset(_ proposed: CGFloat,
                               containerHeight: CGFloat,
                               orbHeight: CGFloat,
                               inset: CGFloat = 8) -> CGFloat {
        let maximum = max(0, containerHeight - orbHeight - inset * 2)
        return min(max(proposed, 0), maximum)
    }
}
