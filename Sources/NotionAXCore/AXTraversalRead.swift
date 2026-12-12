import ApplicationServices
import Foundation

/// The shared CFArray is immutable and contains only immutable attribute
/// names. No AX handles, observed values or capture state are shared.
private struct TraversalAttributes: @unchecked Sendable {
    let names: [String]
    let attributes: CFArray
    let diagnostic: String

    init(_ names: [String]) {
        self.names = names
        attributes = names.map { $0 as NSString } as CFArray
        diagnostic = names.joined(separator: "+")
    }

    static let identity = Self(["AXRole", "AXDOMClassList", "AXSubrole"])
    static let collapsed = Self(["AXTitle", "AXValue"])
    static let geometry = Self(["AXPosition", "AXSize"])
    static let group = Self(geometry.names + ["AXChildren"])
    static let text = Self(group.names + ["AXValue"])
    static let titled = Self(text.names + ["AXTitle"])
}

private func traversalAttributes(
    _ element: AXUIElement, _ batch: TraversalAttributes, context: AXMultipleReadContext, tracksGeometry: Bool = false
) throws -> [Any]? {
    try context.cancellation?.check()
    var raw: CFArray?
    let result = context.read(element, batch.attributes, [], &raw, tracksGeometry: tracksGeometry)
    recordAXResult(batch.diagnostic, result, cache: context.cache, metrics: context.metrics)
    guard result == .success, let values = raw as? [Any], values.count == batch.names.count else { return nil }
    return values
}

/// Only initial traversal is batched. A role and any math ancestry are known
/// before this read. Temporal probes continue to request coordinates directly.
struct AXTraversalRead {
    enum Layout {
        case geometry, group, text, titled

        static func select(role: String, classes: [String], visibleFirst: Bool, diagnostic: Bool,
                           parentIsTiny: Bool = false) -> Self {
            // Leave all possible pruning and partial-cache boundaries alone.
            // A text node outside the viewport may not need its value at all.
            guard !diagnostic else { return .geometry }
            switch role {
            // Collapsed wrappers often nest. Use the parent's size only to
            // prefetch attributes. Each child still needs its own geometry.
            case "AXGroup" where !AXBranchPruning.isBlock(classes): return parentIsTiny ? .titled : .group
            case "AXStaticText" where !visibleFirst: return parentIsTiny ? .titled : .text
            case "AXButton", "AXPopUpButton", "AXRadioButton": return .titled
            default: return .geometry
            }
        }

        var names: [String] { batch.names }
        fileprivate var batch: TraversalAttributes {
            switch self {
            case .geometry: return .geometry
            case .group: return .group
            case .text: return .text
            case .titled: return .titled
            }
        }
    }

    // Groups collapsed against a viewport edge retain their original title
    // and value observations even though they do not provide usable text.
    static func collapsedGroupText(_ element: AXUIElement, context: AXMultipleReadContext) throws
        -> (title: String?, value: String?) {
        let fields = try traversalAttributes(element, .collapsed, context: context)
        return (fields?[0] as? String, fields?[1] as? String)
    }

    private(set) var frame: CGRect?
    private(set) var children: [AXUIElement]?
    private(set) var value: String?
    private(set) var title: String?

    init(_ element: AXUIElement, context: AXMultipleReadContext, layout: Layout) throws {
        let values = try traversalAttributes(element, layout.batch, context: context, tracksGeometry: true)
        self.init(layout: layout, values: values, observation: context.tracker?.last, tracker: context.tracker) { get(element, $0) }
    }

    // AX can succeed for a list but return per-attribute errors. Retry only
    // missing parts, at the normal use site for title, text and descendants.
    init(layout: Layout, values: [Any]?, observation: AXCoordinateObservation?,
         tracker: AXCoordinateTracking? = AXCoordinateTracking.current, fallback: (String) -> CFTypeRef?) {
        let fields = values?.count == layout.names.count ? values : nil
        if let fields {
            if fields.count > 2 { children = fields[2] as? [AXUIElement] }
            if fields.count > 3 { value = fields[3] as? String }
            if fields.count > 4 { title = fields[4] as? String }
        }
        func attribute(_ raw: CFTypeRef?, _ type: AXValueType) -> AXValue? {
            guard let raw, CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
            let value = raw as! AXValue
            return AXValueGetType(value) == type ? value : nil
        }
        let batched = attribute(fields?[0] as CFTypeRef?, .cgPoint)
        let position = batched ?? attribute(fallback("AXPosition"), .cgPoint)
        let positionObservation = batched == nil ? tracker?.last : observation
        let size = attribute(fields?[1] as CFTypeRef?, .cgSize) ?? attribute(fallback("AXSize"), .cgSize)
        tracker?.last = positionObservation
        var point = CGPoint.zero, extent = CGSize.zero
        if let position, let size, AXValueGetValue(position, .cgPoint, &point), AXValueGetValue(size, .cgSize, &extent) {
            frame = CGRect(origin: point, size: extent)
        }
    }
}

/// Determine ownership before asking for any bounds. Chromium exposes most
/// wrappers as groups. One round trip returns their role and math/layout tags.
struct AXTraversalIdentity {
    let role: String
    let classes: [String]
    let subrole: String?

    init(_ element: AXUIElement, context: AXMultipleReadContext) throws {
        let values = try traversalAttributes(element, .identity, context: context)
        self.init(values: values) { get(element, $0) }
    }

    init(values: [Any]?, fallback: (String) -> CFTypeRef?) {
        let fields = values?.count == 3 ? values : nil
        let name = fields?[0] as? String ?? ""
        role = name.isEmpty ? fallback("AXRole") as? String ?? "" : name
        guard role == "AXGroup" else {
            classes = []
            subrole = nil
            return
        }
        // AX can report success with an error in just one slot. Missing
        // subroles are normal, but a transient failure could conceal math.
        func tag<T>(_ index: Int, _ key: String) -> T? {
            if !name.isEmpty, let field = fields?[index] {
                if let tag = field as? T { return tag }
                if field is NSNull { return nil }
                if CFGetTypeID(field as CFTypeRef) == AXValueGetTypeID() {
                    var error = AXError.success
                    if AXValueGetValue(field as! AXValue, .axError, &error),
                       error == .attributeUnsupported || error == .noValue { return nil }
                }
            }
            return fallback(key) as? T
        }
        classes = tag(1, "AXDOMClassList") ?? []
        subrole = tag(2, "AXSubrole")
    }
}
