import Foundation
import SwiftSoup

/// Final cleanup after article extraction.
final class Postprocessor: ProcessorBase {
    private let classesToPreserve: Set<String> = ["page"]
    private let srcsetUrlPattern = try! NSRegularExpression(pattern: "(\\S+)(\\s+[\\d.]+[xw])?(\\s*(?:,|$))", options: [])

    func postProcessContent(originalDocument: Document,
                            articleContent: Element,
                            articleUri: String,
                            keepClasses: Bool,
                            classesToPreserve: [String] = []) {
        fixRelativeUris(originalDocument: originalDocument, element: articleContent, articleUri: articleUri)
        simplifyNestedElements(articleContent)
        guard !keepClasses else { return }
        let preserve = self.classesToPreserve.union(classesToPreserve)
        cleanClasses(node: articleContent, classesToPreserve: preserve)
    }

    // MARK: - Nested element simplification (Readability.js _simplifyNestedElements)

    private func simplifyNestedElements(_ articleContent: Element) {
        var node: Element? = articleContent

        while let current = node {
            if current.parent() != nil,
               (current.tagNameUTF8() == ReadabilityUTF8Arrays.div || current.tagNameUTF8() == ReadabilityUTF8Arrays.section),
               !(current.idSafe().hasPrefix("readability")) {
                if isElementWithoutContent(current) {
                    node = removeAndGetNext(current)
                    continue
                }

                if hasSingleTagInsideElement(current, tagName: ReadabilityUTF8Arrays.div) ||
                    hasSingleTagInsideElement(current, tagName: ReadabilityUTF8Arrays.section) {
                    let child = current.child(0)

                    // Copy attributes from parent to child.
                    if let attrs = current.getAttributes() {
                        for attr in attrs {
                            _ = try? child.attr(attr.getKeyUTF8(), attr.getValueUTF8())
                        }
                    }

                    _ = try? current.replaceWith(child)
                    node = child
                    continue
                }
            }

            node = getNextNode(from: current)
        }
    }

    private func isElementWithoutContent(_ node: Element) -> Bool {
        let textBlank = !hasNonWhitespaceText(node)
        let childCount = node.children().count
        if textBlank && childCount == 0 { return true }
        // Avoid SwiftSoup tag-query caching; this must reflect current DOM state.
        let brHr = ((try? node.select("br").count) ?? 0) + ((try? node.select("hr").count) ?? 0)
        return textBlank && (childCount == 0 || childCount == brHr)
    }

    private func hasSingleTagInsideElement(_ element: Element, tagName: [UInt8]) -> Bool {
        if element.children().count != 1 { return false }
        let onlyChild = element.child(0)
        guard onlyChild.tagNameUTF8() == tagName else { return false }
        for node in element.getChildNodes() {
            if let text = node as? TextNode, !text.getWholeText().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return false
            }
        }
        return true
    }

    private func removeAndGetNext(_ node: Element) -> Element? {
        let nextNode = getNextNode(from: node, ignoreSelfAndKids: true)
        _ = try? node.remove()
        return nextNode
    }

    private func getNextNode(from node: Element, ignoreSelfAndKids: Bool = false) -> Element? {
        if !ignoreSelfAndKids, node.children().count > 0 {
            return node.children().firstSafe
        }
        if let next = try? node.nextElementSibling() { return next }
        var parent = node.parent()
        while let p = parent, (try? p.nextElementSibling()) == nil {
            parent = p.parent()
        }
        if let sib = try? parent?.nextElementSibling() { return sib }
        return nil
    }

    private func fixRelativeUris(originalDocument: Document, element: Element, articleUri: String) {
        let documentURI = articleUri
        let baseURI = computeBaseURI(originalDocument: originalDocument, documentURI: documentURI)
        guard let baseURL = URL(string: baseURI) else { return }
        let hasResolvableBase = (baseURL.host != nil) || (baseURL.scheme?.lowercased() == "file")

        func normalizedAbsoluteString(_ url: URL) -> String {
            guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                return url.absoluteString
            }
            if let host = comps.host {
                comps.host = host.lowercased()
            }
            if let scheme = comps.scheme {
                comps.scheme = scheme.lowercased()
            }
            return comps.url?.absoluteString ?? url.absoluteString
        }

        func isASCIIHexDigit(_ scalar: Unicode.Scalar) -> Bool {
            switch scalar.value {
            case 0x30...0x39, 0x41...0x46, 0x61...0x66:
                return true
            default:
                return false
            }
        }

        func percentEncodeForURL(_ uri: String) -> String {
            // Encode non-ASCII, disallowed code points, and bare '%' not starting %XX.
            let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~:/?#[]@!$&'()*+,;=")
            var result = ""
            result.reserveCapacity(uri.utf16.count)
            let scalars = Array(uri.unicodeScalars)
            var index = 0
            while index < scalars.count {
                let scalar = scalars[index]
                if scalar == "%" {
                    if index + 2 < scalars.count &&
                        isASCIIHexDigit(scalars[index + 1]) &&
                        isASCIIHexDigit(scalars[index + 2]) {
                        result.append("%")
                        result.append(Character(scalars[index + 1]))
                        result.append(Character(scalars[index + 2]))
                        index += 3
                        continue
                    }
                    result += "%25"
                    index += 1
                    continue
                }
                if allowed.contains(scalar) {
                    result.append(Character(scalar))
                } else {
                    for byte in String(scalar).utf8 {
                        result += String(format: "%%%02X", byte)
                    }
                }
                index += 1
            }
            return result
        }

        func toAbsoluteURI(_ uri: String) -> String {
            // Leave hash links alone if the base URI matches the document URI.
            if baseURI == documentURI, uri.first == "#" {
                return uri
            }
            if uri.lowercased().hasPrefix("data:") {
                return uri
            }
            if uri.lowercased().hasPrefix("file:") {
                // Match WHATWG URL normalization used by Readability.js.
                // `new URL("file:///C|/path").href` -> `file:///C:/path`
                return uri.replacingOccurrences(
                    of: #"^file:///([A-Za-z])\|/"#,
                    with: "file:///$1:/",
                    options: [.regularExpression, .caseInsensitive]
                )
            }
            if !hasResolvableBase {
                return uri
            }
            if let resolved = URL(string: uri, relativeTo: baseURL)?.absoluteURL {
                // Match WHATWG URL serialization for origin-only URLs by ensuring a "/" path.
                guard let host = resolved.host, !host.isEmpty else {
                    return normalizedAbsoluteString(resolved)
                }
                if resolved.path.isEmpty, var comps = URLComponents(url: resolved, resolvingAgainstBaseURL: false) {
                    comps.path = "/"
                    if let host = comps.host {
                        comps.host = host.lowercased()
                    }
                    if let scheme = comps.scheme {
                        comps.scheme = scheme.lowercased()
                    }
                    return comps.url?.absoluteString ?? normalizedAbsoluteString(resolved)
                }
                return normalizedAbsoluteString(resolved)
            }

            let encoded = percentEncodeForURL(uri)
            if encoded != uri, let resolved = URL(string: encoded, relativeTo: baseURL)?.absoluteURL {
                guard let host = resolved.host, !host.isEmpty else {
                    return normalizedAbsoluteString(resolved)
                }
                if resolved.path.isEmpty, var comps = URLComponents(url: resolved, resolvingAgainstBaseURL: false) {
                    comps.path = "/"
                    if let host = comps.host {
                        comps.host = host.lowercased()
                    }
                    if let scheme = comps.scheme {
                        comps.scheme = scheme.lowercased()
                    }
                    return comps.url?.absoluteString ?? normalizedAbsoluteString(resolved)
                }
                return normalizedAbsoluteString(resolved)
            }

            // Preserve scheme-bearing URLs that Foundation could not parse rather than
            // corrupting them with baseDir (relative names like "12:30.html" or
            // "%20javascript:..." do not start with an ASCII letter scheme).
            if uri.range(of: #"^[A-Za-z][A-Za-z0-9+.-]*:"#, options: .regularExpression) != nil {
                return uri
            }

            // Foundation URL parsing fails for some strings that WHATWG URL treats as relative (e.g. a
            // percent-escaped prefix followed by a scheme-like substring). Fall back to manual RFC3986-ish resolution.
            let baseDir: String = {
                if var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) {
                    comps.query = nil
                    comps.fragment = nil
                    if let scheme = comps.scheme {
                        comps.scheme = scheme.lowercased()
                    }
                    if let host = comps.host {
                        comps.host = host.lowercased()
                    }
                    let path = comps.path
                    if path.isEmpty {
                        comps.path = "/"
                    } else if !path.hasSuffix("/") {
                        if let lastSlash = path.lastIndex(of: "/") {
                            comps.path = String(path[...lastSlash])
                        } else {
                            comps.path = "/"
                        }
                    }
                    if let dir = comps.string {
                        return dir
                    }
                }
                let raw = baseURL.deletingLastPathComponent().absoluteString
                return raw.hasSuffix("/") ? raw : raw + "/"
            }()
            if encoded.hasPrefix("//"), let scheme = baseURL.scheme {
                let candidate = scheme.lowercased() + ":" + encoded
                return URL(string: candidate).map(normalizedAbsoluteString(_:)) ?? candidate
            }
            if encoded.hasPrefix("/") {
                if let scheme = baseURL.scheme, let host = baseURL.host {
                    let portPart = baseURL.port.map { ":" + String($0) } ?? ""
                    return scheme.lowercased() + "://" + host.lowercased() + portPart + encoded
                }
                return baseDir + encoded.dropFirst()
            }
            if encoded.hasPrefix("#") {
                let baseNoFragment = baseURI.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? baseURI
                return baseNoFragment + encoded
            }
            if encoded.hasPrefix("?") {
                let baseNoFragment = baseURI.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? baseURI
                let baseNoQuery = baseNoFragment.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? baseNoFragment
                return baseNoQuery + encoded
            }
            return baseDir + encoded
        }

        // <a href="">
        // Avoid SwiftSoup tag-query caching; we mutate the DOM in this phase.
        if let links = try? element.select("a") {
            for link in links {
                // URL parsing trims C0 controls and ASCII space, not Unicode whitespace.
                // Keep prefixes such as NBSP: they make a relative path, not a script scheme.
                let href = String(decoding: link.attrOrEmptyUTF8(ReadabilityUTF8Arrays.href), as: UTF8.self)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\u{0000}"..."\u{0020}"))
                if href.isEmpty { continue }

                let schemePrefix = href.utf8
                    .filter { $0 != 0x09 && $0 != 0x0A && $0 != 0x0D }
                    .drop(while: { $0 <= 0x20 })
                    .prefix(11)
                    .map { byte in (0x41...0x5A).contains(byte) ? byte + 0x20 : byte }
                if schemePrefix.elementsEqual("javascript:".utf8) {
                    replaceJavascriptLink(link)
                } else {
                    let resolved = toAbsoluteURI(href)
                    _ = try? link.attr(ReadabilityUTF8Arrays.href, resolved.utf8Array)
                }
            }
        }

        // media tags: src/poster/srcset
        if let medias = try? element.select("img, picture, figure, video, audio, source") {
            for media in medias {
                let src = String(decoding: media.attrOrEmptyUTF8(ReadabilityUTF8Arrays.src), as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !src.isEmpty {
                    let resolved = toAbsoluteURI(src)
                    _ = try? media.attr(ReadabilityUTF8Arrays.src, resolved.utf8Array)
                }

                let poster = String(decoding: media.attrOrEmptyUTF8(ReadabilityUTF8Arrays.poster), as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !poster.isEmpty {
                    let resolved = toAbsoluteURI(poster)
                    _ = try? media.attr(ReadabilityUTF8Arrays.poster, resolved.utf8Array)
                }

                let srcset = String(decoding: media.attrOrEmptyUTF8(ReadabilityUTF8Arrays.srcset), as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !srcset.isEmpty {
                    let newSrcset = replaceMatches(srcsetUrlPattern, in: srcset) { match, nsString in
                        let urlPart = nsString.substring(with: match.range(at: 1))
                        let descriptorRange = match.range(at: 2)
                        let commaPart = nsString.substring(with: match.range(at: 3))
                        let descriptor = descriptorRange.location != NSNotFound ? nsString.substring(with: descriptorRange) : ""
                        return toAbsoluteURI(urlPart) + descriptor + commaPart
                    }
                    _ = try? media.attr(ReadabilityUTF8Arrays.srcset, newSrcset.utf8Array)
                }
            }
        }
    }

    private func computeBaseURI(originalDocument: Document, documentURI: String) -> String {
        guard let documentURL = URL(string: documentURI) else { return documentURI }
        guard let baseElement = try? originalDocument.select("base[href]").first() else {
            return documentURI
        }
        let baseHref = String(decoding: baseElement.attrOrEmptyUTF8(ReadabilityUTF8Arrays.href), as: UTF8.self)
        if baseHref.isEmpty { return documentURI }

        let trimmed = baseHref.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return documentURI }
        return URL(string: trimmed, relativeTo: documentURL)?.absoluteString ?? documentURI
    }

    private func replaceJavascriptLink(_ link: Element) {
        let children = Array(link.getChildNodes())
        if children.count == 1, children[0] is TextNode {
            let wholeText = (children[0] as? TextNode)?.getWholeText() ?? ""
            let text = TextNode(wholeText, nil)
            _ = try? link.replaceWith(text)
        } else {
            let container: Element = {
                if let doc = link.ownerDocument(), let span = try? doc.createElement("span") {
                    return span
                }
                return Element(try! Tag.valueOf("span"), "")
            }()
            for child in children {
                _ = try? child.remove()
                _ = try? container.appendChild(child)
            }
            if (try? link.replaceWith(container)) == nil {
                if let parent = link.parent() {
                    let index = link.siblingIndex
                    _ = try? link.remove()
                    _ = try? parent.insertChildren(index, [container])
                }
            }
        }
    }

    private func replaceMatches(
        _ regex: NSRegularExpression,
        in string: String,
        replacement: (_ match: NSTextCheckingResult, _ nsString: NSString) -> String
    ) -> String {
        let ns = string as NSString
        let matches = regex.matches(in: string, options: [], range: NSRange(location: 0, length: ns.length))
        if matches.isEmpty { return string }
        var result = ""
        var lastLocation = 0
        for match in matches {
            result += ns.substring(with: NSRange(location: lastLocation, length: match.range.location - lastLocation))
            result += replacement(match, ns)
            lastLocation = match.range.location + match.range.length
        }
        result += ns.substring(from: lastLocation)
        return result
    }

    private func cleanClasses(node: Element, classesToPreserve: Set<String>) {
        let classAttr = String(decoding: node.attrOrEmptyUTF8(ReadabilityUTF8Arrays.class_), as: UTF8.self)
        var seen: Set<String> = []
        let keptClassNames = classAttr
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
            .filter { classesToPreserve.contains($0) && seen.insert($0).inserted }

        if keptClassNames.isEmpty {
            _ = try? node.removeAttr(ReadabilityUTF8Arrays.class_)
        } else {
            _ = try? node.attr(ReadabilityUTF8Arrays.class_, keptClassNames.joined(separator: " ").utf8Array)
        }
        for child in node.children() {
            cleanClasses(node: child, classesToPreserve: classesToPreserve)
        }
    }
}
