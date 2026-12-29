import Foundation
import JavaScriptCore
import SwiftSoup
import Testing
@testable import SwiftReadability

struct Wave7ReadabilityRegressionTests {
    private let baseURL = URL(string: "https://example.com/dir/page.html")!

    // R1: Reusing a Readability instance must reset byline/dir and per-parse caches
    @Test func reusingReadabilityInstanceProducesConsistentBylineContentAndDir() throws {
        let paragraph = String(repeating: "This is a substantive article paragraph with enough text to pass threshold checks. ", count: 10)
        let html = """
        <html><body><article>
          <p class="byline">By Jane Doe</p>
          <p>\(paragraph)</p>
        </article></body></html>
        """
        let reader = Readability(html: html, url: baseURL)
        let first = try reader.parse()
        let second = try reader.parse()
        #expect(first?.byline == "By Jane Doe")
        #expect(second?.byline == "By Jane Doe")
        #expect(first?.content == second?.content)
        #expect(second?.content.contains("By Jane Doe") == false)
    }

    // R2: Short articles below charThreshold still preserve text direction
    @Test func shortRTLArticlePreservesDirectionOnFallbackPath() throws {
        let htmlRootRTL = """
        <html dir="rtl"><body><article><p>مرحبا بالعالم. هذا مقال قصير جدا باللغة العربية.</p></article></body></html>
        """
        let articleRTL = """
        <html><body><article dir="rtl"><p>مرحبا بالعالم. هذا مقال قصير جدا باللغة العربية.</p></article></body></html>
        """
        let r1 = try Readability(html: htmlRootRTL, url: baseURL).parse()
        let r2 = try Readability(html: articleRTL, url: baseURL).parse()
        #expect(r1?.dir == "rtl")
        #expect(r2?.dir == "rtl")
    }

    // R3: Negative nbTopCandidates must not crash on 0..<nbTopCandidates
    @Test func negativeNbTopCandidatesDoesNotTrap() throws {
        let html = "<html><body><article><p>\(String(repeating: "Readable prose. ", count: 10))</p></article></body></html>"
        let result = try Readability(
            html: html,
            url: baseURL,
            options: ReadabilityOptions(nbTopCandidates: -1, charThreshold: 0)
        ).parse()
        #expect(result != nil)
    }

    // R4: XML/XHTML JSON-LD scripts parsed as TextNode still yield metadata
    @Test func xmlParserDocumentExtractsJSONLDMetadata() throws {
        let xhtml = """
        <?xml version="1.0"?>
        <html xmlns="http://www.w3.org/1999/xhtml">
          <head>
            <title>Fallback Title</title>
            <script type="application/ld+json">{"@context":"https://schema.org","@type":"NewsArticle","headline":"XML JSON-LD Title","author":{"name":"Jane Doe"}}</script>
          </head>
          <body><article><p>Substantive article text for XML parser extraction.</p></article></body>
        </html>
        """
        let doc = try SwiftSoup.parse(xhtml, baseURL.absoluteString, Parser.xmlParser())
        let result = try Readability(
            document: doc,
            options: ReadabilityOptions(charThreshold: 0, useXMLSerializer: true)
        ).parse()
        #expect(result?.title == "XML JSON-LD Title")
        #expect(result?.byline == "Jane Doe")
    }

    // R5: Manual relative URL fallback preserves authority root and directory path
    @Test func relativeURLFallbackPreservesDirectoryAndStripsQueryAndFragment() throws {
        let html = """
        <html><body><article>
          <p>\(String(repeating: "Substantive article body text. ", count: 5))</p>
          <a href="12:30.html">Schedule</a>
          <a id="q" href="?next=2">Next</a>
        </article></body></html>
        """
        let cases: [(String, String, String)] = [
            ("https://example.com", "https://example.com/12:30.html", "https://example.com/?next=2"),
            ("https://example.com/dir/", "https://example.com/dir/12:30.html", "https://example.com/dir/?next=2"),
            ("https://example.com/dir/page.html?a=1#frag", "https://example.com/dir/12:30.html", "https://example.com/dir/page.html?next=2")
        ]
        for (baseString, expectedLink, expectedQuery) in cases {
            let url = try #require(URL(string: baseString))
            let result = try Readability(html: html, url: url, options: ReadabilityOptions(charThreshold: 0)).parse()
            let content = try #require(result?.content)
            #expect(content.contains("href=\"\(expectedLink)\""), "Expected \(expectedLink) in \(content) for base \(baseString)")
            #expect(content.contains("href=\"\(expectedQuery)\""), "Expected \(expectedQuery) in \(content) for base \(baseString)")
        }
    }

    // R6: Carousel srcset fallback ignores non-raster placeholder in srcset (Swift + JS)
    @Test func carouselResolutionFallsBackToDataSrcsetAfterNonRasterSrcset() throws {
        let html = """
        <html><body><article>
          <div class="swiper">
            <figure><img srcset="/images/placeholder.svg 1x" data-srcset="https://cdn.example.com/slide1.jpg 480w" alt="Slide 1"><figcaption>Caption 1</figcaption></figure>
            <figure><picture><source srcset="/images/placeholder.svg 1x" data-srcset="https://cdn.example.com/slide2.jpg 480w"><img alt="Slide 2"></picture><figcaption>Caption 2</figcaption></figure>
          </div>
          <p>\(String(repeating: "Article prose. ", count: 10))</p>
        </article></body></html>
        """
        let result = try Readability(html: html, url: baseURL, options: ReadabilityOptions(charThreshold: 0)).parse()
        let content = try #require(result?.content)
        #expect(content.contains("slide1.jpg"))
        #expect(content.contains("slide2.jpg"))

        let context = try Self.makeJSReadabilityContext()
        let jsResult = context.evaluateScript("""
        (function() {
          var src = {
            getAttribute: function(name) {
              if (name === "srcset") return "/images/placeholder.svg 1x";
              if (name === "data-srcset") return "https://cdn.example.com/slide2.jpg 480w";
              return "";
            }
          };
          var pic = {
            getElementsByTagName: function(tag) { return tag === "source" ? [src] : []; }
          };
          var img1 = {
            getAttribute: function(name) {
              if (name === "srcset") return "/images/placeholder.svg 1x";
              if (name === "data-srcset") return "https://cdn.example.com/slide1.jpg 480w";
              return "";
            },
            closest: function() { return null; }
          };
          var img2 = {
            getAttribute: function() { return ""; },
            closest: function(sel) { return sel === "picture" ? pic : null; }
          };
          var r = Object.create(Readability.prototype);
          return r._bestCarouselImageSource(img1) + "|" + r._bestCarouselImageSource(img2);
        })();
        """)?.toString()
        #expect(context.exception == nil)
        #expect(jsResult == "https://cdn.example.com/slide1.jpg|https://cdn.example.com/slide2.jpg")
    }

    // R7 (v4 only): Readability.js _isLeadingCreatorLabel works on JSDOMParser nodes without closest/querySelector
    @Test func jsLeadingCreatorLabelWorksWithoutClosestOrQuerySelector() throws {
        let context = try Self.makeJSReadabilityContext()
        let jsResult = context.evaluateScript("""
        (function() {
          var r = Object.create(Readability.prototype);
          r._metadata = { creatorNames: ["Jane Doe"] };
          r._getInnerText = function(n) { return n.textContent || ""; };
          r._getAllNodesWithTag = function(n, tags) {
            return (n._children || []).filter(function(c) { return tags.indexOf(c.tagName.toLowerCase()) >= 0; });
          };
          var plain = { tagName: "DIV", textContent: "Jane Doe", parentNode: null, _children: [] };
          var heading = { tagName: "H2", textContent: "Jane Doe", parentNode: null, _children: [] };
          var inFigure = { tagName: "DIV", textContent: "Jane Doe", parentNode: { tagName: "FIGURE", parentNode: null }, _children: [] };
          return [
            r._isLeadingCreatorLabel(plain),
            r._isLeadingCreatorLabel(heading),
            r._isLeadingCreatorLabel(inFigure)
          ].join(",");
        })();
        """)?.toString()
        #expect(context.exception == nil)
        #expect(jsResult == "true,false,false")
    }

    // R8: Readability.js _hasSignificantMediaContent does not double-count <picture> inside <figure>
    @Test func jsHasSignificantMediaContentCountsPictureInsideFigureOnce() throws {
        let context = try Self.makeJSReadabilityContext()
        let jsResult = context.evaluateScript("""
        (function() {
          var root = { tagName: "DIV", parentNode: null };
          var fig = { tagName: "FIGURE", parentNode: root };
          var pic = { tagName: "PICTURE", parentNode: fig };
          root.getElementsByTagName = function(tag) {
            if (tag === "figure") return [fig];
            if (tag === "picture") return [pic];
            return [];
          };
          var r = Object.create(Readability.prototype);
          r._getAllNodesWithTag = function() { return []; };
          r._getInnerText = function() { return "Photo credit"; };
          return r._hasSignificantMediaContent(root, 1);
        })();
        """)?.toBool()
        #expect(context.exception == nil)
        #expect(jsResult == true)
    }

    private static func makeJSReadabilityContext() throws -> JSContext {
        let url = try #require(Readability.readabilityScriptURL)
        let script = try String(contentsOf: url, encoding: .utf8)
        let context = try #require(JSContext())
        context.evaluateScript(script)
        #expect(context.exception == nil)
        return context
    }
}
