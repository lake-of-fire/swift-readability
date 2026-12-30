import Foundation
import JavaScriptCore
import SwiftSoup
import Testing
@testable import SwiftReadability

struct Wave15ReadabilityRegressionTests {
    private let baseURL = URL(string: "https://example.com/dir/page.html")!

    // SR-1 (Swift): Preserve original parentOfTopCandidate dir across reparenting & retries.
    @Test func intermediateContainerDirIsPreservedAcrossReparentingAndRetries() throws {
        let longBody = String(
            repeating: "مرحبا بالعالم هذا مقال عربي طويل بما فيه الكفاية لتجاوز الحد الأدنى. ",
            count: 10
        )
        let longHTML = """
        <body dir="ltr">
          <main dir="rtl">
            <article><p>\(longBody)</p></article>
            <aside>sidebar navigation links</aside>
          </main>
        </body>
        """
        let shortHTML = """
        <body dir="ltr">
          <main dir="rtl">
            <article><p>مرحبا بالعالم. هذا مقال قصير جدا باللغة العربية.</p></article>
            <aside>sidebar</aside>
          </main>
        </body>
        """
        let longResult = try Readability(html: longHTML, url: baseURL).parse()
        let shortResult = try Readability(html: shortHTML, url: baseURL).parse()
        #expect(longResult?.dir == "rtl")
        #expect(shortResult?.dir == "rtl")
    }

    // SR-1 (JS) & SR-2 (JS): Readability.js retry fallback dir, JSDOMParser compatibility without .contains/.closest, and bodyless _preparePhotoStory.
    @Test func readabilityJSHandlesRetryDirAndJSDOMParserDOM() throws {
        let scriptURL = try #require(Readability.readabilityScriptURL)
        let script = try String(contentsOf: scriptURL, encoding: .utf8)
        let context = try #require(JSContext())
        var jsException: String?
        context.exceptionHandler = { _, exc in jsException = exc?.toString() }
        context.evaluateScript(script)
        #expect(jsException == nil, "Readability.js failed to load: \(jsException ?? "")")

        let testJS = """
        (function() {
          function makeNode(tagName, attrs, children) {
            var node = {
              nodeType: 1,
              tagName: tagName.toUpperCase(),
              attrs: attrs || {},
              children: [],
              childNodes: [],
              parentNode: null,
              getAttribute: function(name) { return Object.prototype.hasOwnProperty.call(this.attrs, name) ? this.attrs[name] : null; },
              setAttribute: function(name, value) { this.attrs[name] = String(value); },
              hasAttribute: function(name) { return Object.prototype.hasOwnProperty.call(this.attrs, name); },
              removeAttribute: function(name) { delete this.attrs[name]; },
              appendChild: function(child) {
                child.parentNode = this;
                this.childNodes.push(child);
                if (child.nodeType === 1) this.children.push(child);
                return child;
              },
              replaceChild: function(next, prev) {
                var i = this.childNodes.indexOf(prev);
                if (i >= 0) this.childNodes[i] = next;
                var j = this.children.indexOf(prev);
                if (j >= 0 && next.nodeType === 1) this.children[j] = next;
                next.parentNode = this;
                prev.parentNode = null;
                return prev;
              },
              getElementsByTagName: function(tag) {
                var target = String(tag).toUpperCase();
                var out = [];
                function walk(n) {
                  for (var k = 0; k < n.children.length; k++) {
                    var c = n.children[k];
                    if (target === "*" || c.tagName === target) out.push(c);
                    walk(c);
                  }
                }
                walk(this);
                return out;
              }
            };
            if (children) {
              for (var i = 0; i < children.length; i++) node.appendChild(children[i]);
            }
            return node;
          }

          // SR-1: _resolveTextDirection falls back to doc.body/doc.documentElement even when parentOfTopCandidate is detached.
          var html = makeNode("html", { dir: "rtl" });
          var body = makeNode("body", {});
          html.appendChild(body);
          var detachedParent = makeNode("div", {});
          var detachedCandidate = makeNode("article", {});
          detachedParent.appendChild(detachedCandidate);
          var reader = Object.create(Readability.prototype);
          reader._doc = { body: body, documentElement: html };
          var resolvedDir = reader._resolveTextDirection(detachedCandidate, detachedParent);

          // SR-2a: _normalizeImageCarousels without .contains() handles sibling and nested carousels.
          var root = makeNode("div", {});
          var siblingA = makeNode("div", { class: "carousel" });
          var siblingB = makeNode("div", { class: "swiper" });
          var nestedInner = makeNode("div", { class: "gallery" });
          siblingA.appendChild(nestedInner);
          root.appendChild(siblingA);
          root.appendChild(siblingB);
          var replaced = [];
          reader._isLikelyImageCarousel = function(n) {
            var cls = n.getAttribute("class") || "";
            return cls === "carousel" || cls === "swiper" || cls === "gallery";
          };
          reader._buildReadabilityCarousel = function(n) {
            var rep = makeNode("div", { "data-readability-carousel": "true", "data-from": n.getAttribute("class") });
            replaced.push(n.getAttribute("class"));
            return rep;
          };
          reader._normalizeImageCarousels(root);

          // SR-2b: _bestCarouselImageSource without .closest() walks parentNode to <picture>.
          var picture = makeNode("picture", {});
          var source = makeNode("source", { srcset: "https://example.com/photo.webp 1x" });
          var img = makeNode("img", { alt: "Photo" });
          picture.appendChild(source);
          picture.appendChild(img);
          var bestSrc = reader._bestCarouselImageSource(img);

          // SR-2c: _preparePhotoStory returns cleanly when doc.body is null.
          var bodylessDoc = {
            body: null,
            head: { querySelector: function() { return { content: "https://omocoro.jp/comic/123" }; } },
            querySelectorAll: function() { return []; },
            querySelector: function() { return null; }
          };
          reader._preparePhotoStory(bodylessDoc);

          return {
            resolvedDir: resolvedDir,
            replaced: replaced,
            bestSrc: bestSrc
          };
        })()
        """
        let result = context.evaluateScript(testJS)
        #expect(jsException == nil, "JS test threw: \(jsException ?? "")")
        #expect(result?.objectForKeyedSubscript("resolvedDir")?.toString() == "rtl")
        let replaced = result?.objectForKeyedSubscript("replaced")?.toArray() as? [String]
        #expect(replaced == ["carousel", "swiper"])
        #expect(result?.objectForKeyedSubscript("bestSrc")?.toString() == "https://example.com/photo.webp")
    }

    // SR-3: Stale textLengthCache from prepareNodes must not keep a 100%-link box above real prose.
    @Test func staleTextLengthCacheDoesNotPromoteLinkOnlyPromoOverRealArticle() throws {
        let html = """
        <html><body>
          <div id="promo" class="article">
            <p>
              <a href="https://example.com/subscribe">Subscribe now to unlock every single story today</a>
              <span style="display:none">Hidden padding text exceeding one hundred characters so initial link density stays above one quarter before hidden removal runs.</span>
            </p>
          </div>
          <div id="real">
            <p>This is the genuine article body with real prose, multiple words, and zero links inside it.</p>
          </div>
        </body></html>
        """
        let result = try Readability(
            html: html,
            url: baseURL,
            options: ReadabilityOptions(charThreshold: 0)
        ).parse()
        let text = result?.textContent ?? ""
        #expect(text.contains("genuine article body"))
    }

    // SR-3: NFD grapheme clusters inside a 100%-link container count consistently with getInnerText.
    @Test func linkDensityMatchesGraphemeCountsForNFDText() throws {
        let nfdLink = String(repeating: "か\u{3099}", count: 35)
        let html = """
        <html><body>
          <div id="links" class="article">
            <p><a href="https://example.com/list">\(nfdLink)</a></p>
          </div>
          <div id="real">
            <p>Real article content with ordinary sentences for reader extraction.</p>
          </div>
        </body></html>
        """
        let result = try Readability(
            html: html,
            url: baseURL,
            options: ReadabilityOptions(charThreshold: 0)
        ).parse()
        #expect(result?.textContent.contains("Real article content") == true)
    }

    // SR-4: Scheme-bearing unparseable URLs are preserved, FILE:/// is case-insensitive, and about:blank leaves relative URLs untouched.
    @Test func postprocessorPreservesUnparseableSchemesOpaqueBaseAndUppercaseFileDrive() throws {
        let html = """
        <html><body><article>
          <p>Substantive article body with several links for URI resolution tests.</p>
          <p><a id="bad" href="https://other.example:bad/path">Bad</a></p>
          <p><a id="pct" href="https://other.example/sale?discount=50%">Percent</a></p>
          <p><a id="time" href="12:30.html">Time</a></p>
          <p><a id="win" href="FILE:///C|/Users/test.html">Win</a></p>
        </article></body></html>
        """
        let parsed = try Readability(
            html: html,
            url: baseURL,
            options: ReadabilityOptions(charThreshold: 0)
        ).parse()
        let content = try #require(parsed?.content)
        let doc = try SwiftSoup.parseBodyFragment(content)
        let badHref = try doc.select("#bad").first()?.attr("href")
        let pctHref = try doc.select("#pct").first()?.attr("href")
        let timeHref = try doc.select("#time").first()?.attr("href")
        let winHref = try doc.select("#win").first()?.attr("href")
        #expect(badHref == "https://other.example:bad/path")
        #expect(badHref?.contains("https://example.com/dir/https://") == false)
        #expect(pctHref == "https://other.example/sale?discount=50%25")
        #expect(timeHref == "https://example.com/dir/12:30.html")
        #expect(winHref == "file:///C:/Users/test.html")

        let noBaseDoc = try SwiftSoup.parse("""
        <html><body><article>
          <p>Standalone fragment without a base URI.</p>
          <p><a id="rel" href="page.html">Rel</a> <a id="root" href="/root.html">Root</a> <a id="js" href="javascript:alert(1)">JS</a></p>
        </article></body></html>
        """)
        let noBaseResult = try Readability(
            document: noBaseDoc,
            options: ReadabilityOptions(charThreshold: 0)
        ).parse()
        let noBaseContent = try #require(noBaseResult?.content)
        let parsedNoBase = try SwiftSoup.parseBodyFragment(noBaseContent)
        #expect(try parsedNoBase.select("#rel").first()?.attr("href") == "page.html")
        #expect(try parsedNoBase.select("#root").first()?.attr("href") == "/root.html")
        #expect(try parsedNoBase.select("#js").first() == nil)
        #expect(try parsedNoBase.select("a[href^=javascript]").isEmpty())
        #expect(try parsedNoBase.text().contains("JS"))
    }
}
