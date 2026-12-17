import Foundation

/// Text and attributes can change at different offsets (for example the final
/// paragraph gains spacing when another paragraph arrives). Keep their common
/// prefix instead of discarding the entire message for one changed attribute.
enum AttributedTextPrefix {
    private static func commonUTF16Count(_ a: NSString, _ b: NSString) -> Int {
        if a === b { return a.length }
        let limit = min(a.length, b.length)
        guard limit > 0 else { return 0 }
        let cfA = a as CFString
        let cfB = b as CFString
        if let ptrA = CFStringGetCharactersPtr(cfA), let ptrB = CFStringGetCharactersPtr(cfB) {
            var i = 0
            while i < limit, ptrA[i] == ptrB[i] { i += 1 }
            return i
        }
        let chunkSize = 256
        return withUnsafeTemporaryAllocation(of: UniChar.self, capacity: chunkSize * 2) { buffer in
            let bufA = buffer.baseAddress!
            let bufB = bufA + chunkSize
            var offset = 0
            while offset < limit {
                let count = min(chunkSize, limit - offset)
                CFStringGetCharacters(cfA, CFRange(location: offset, length: count), bufA)
                CFStringGetCharacters(cfB, CFRange(location: offset, length: count), bufB)
                if memcmp(bufA, bufB, count * MemoryLayout<UniChar>.stride) == 0 {
                    offset += count
                    continue
                }
                for k in 0..<count where bufA[k] != bufB[k] {
                    return offset + k
                }
                offset += count
            }
            return limit
        }
    }

    static func count(_ old: NSAttributedString, _ new: NSAttributedString) -> Int {
        if old === new { return old.length }
        let a = old.string as NSString, b = new.string as NSString
        let common = commonUTF16Count(a, b)
        var end = 0
        while end < common {
            var left = NSRange(), right = NSRange()
            let attributes = old.attributes(at: end, effectiveRange: &left)
            guard (attributes as NSDictionary).isEqual(to: new.attributes(at: end, effectiveRange: &right)) else { break }
            end = min(common, min(NSMaxRange(left), NSMaxRange(right)))
        }
        // An appended combining mark/ZWJ can extend the preceding cluster.
        // Replacing a suffix must never split a cluster in either string.
        var prior: Int
        repeat {
            prior = end
            if end > 0, end < a.length { end = min(end, a.rangeOfComposedCharacterSequence(at: end).location) }
            if end > 0, end < b.length { end = min(end, b.rangeOfComposedCharacterSequence(at: end).location) }
        } while end != prior
        return end
    }
}
