import Foundation

/// Shared by the live collector and the standalone evaluation collector.
public enum AXTextRecoveryPolicy {
    // Comparison only: never use this string to index a native marker range.
    public static func withoutEmbeddedObjects(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{FFFC}", with: "")
    }

    private static func normalized(_ text: String) -> String {
        withoutEmbeddedObjects(text).components(separatedBy: .whitespacesAndNewlines).joined()
    }

    public static func coversTitle(_ title: String, recovered: [String]) -> Bool {
        let expected = normalized(title)
        return !expected.isEmpty && normalized(recovered.joined()).contains(expected)
    }

    static func isTitleFragment(_ text: String, of title: String) -> Bool {
        let fragment = normalized(text), expected = normalized(title)
        return !fragment.isEmpty && fragment != expected && expected.contains(fragment)
    }

    // A combined replacement must account for the entire label in document
    // order. Never include neighbouring controls or unrelated descendant text.
    static func matchesSplitTitle(_ title: String, recovered: [String]) -> Bool {
        let expected = normalized(title)
        return !expected.isEmpty && normalized(recovered.joined()) == expected
    }

    /// Retain independent leaves and their raw probes, even when one fails.
    public static func leafFallback(_ leaves: [[String: Any]], observed: String) -> [String: Any] {
        let leaves = leaves.map { value -> [String:Any] in
            var leaf = value
            let text = leaf["lineSourceText"] as? String ?? ""
            if text.isEmpty { leaf["lineRangeStatus"] = "native_source_empty" }
            else if leaf["lineRangeStatus"] as? String == "complete_unverified",
                    leaf["coveredUTF16Length"] as? Int != text.utf16.count {
                leaf["lineRangeStatus"] = "partial_leaf_fallback"
            }
            return leaf
        }
        var lines: [[String: Any]] = [], offset = 0
        for leaf in leaves {
            for var line in leaf["lineRanges"] as? [[String: Any]] ?? [] {
                line["rangeStart"] = offset + (line["rangeStart"] as? Int ?? 0)
                lines.append(line)
            }
            offset += (leaf["lineSourceText"] as? String ?? "").utf16.count
        }
        let complete = !leaves.isEmpty && leaves.allSatisfy {
            let text = $0["lineSourceText"] as? String ?? ""
            return !text.isEmpty && $0["lineRangeStatus"] as? String == "complete_unverified"
                && $0["coveredUTF16Length"] as? Int == text.utf16.count
        }
        let source = leaves.map { $0["lineSourceText"] as? String ?? "" }.joined()
        return ["lineMethod":"native-leaf-fallback", "lineSourceText":source,
                "lineRangeStatus":complete ? "complete_unverified" : "partial_leaf_fallback",
                "lineRanges":lines, "leafFallbackUnits":leaves,
                "coveredUTF16Length":lines.reduce(0) { $0 + ($1["rangeLength"] as? Int ?? 0) },
                "totalUTF16Length":offset,
                "sourceComparison":["expected":source,"observed":observed,
                    "equalWithoutEmbeddedObjects":withoutEmbeddedObjects(source).utf16.elementsEqual(withoutEmbeddedObjects(observed).utf16)]]
    }
}
