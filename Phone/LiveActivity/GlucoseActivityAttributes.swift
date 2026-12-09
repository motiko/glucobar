import ActivityKit
import GlucoBarCore

/// The GlucoBar Live Activity. The type name is part of the Relay's push-to-start payload
/// (LiveActivityPush.attributesType); don't rename it.
struct GlucoseActivityAttributes: ActivityAttributes {
    typealias ContentState = LiveGlance
}
