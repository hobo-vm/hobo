import CoreGraphics
import Foundation
import Testing
@testable import HoboUICore

/// A synthetic element: `hobo-ui`'s logic is tested on these, never on the host's live UI.
struct Fake: AccessibleElement {
    var a: ElementAttributes
    var kids: [Fake] = []

    init(_ role: String, _ title: String? = nil, id: String? = nil, value: String? = nil, frame: CGRect? = nil, _ kids: [Fake] = []) {
        a = ElementAttributes(role: role, title: title, identifier: id, value: value, frame: frame)
        self.kids = kids
    }

    init(_ role: String, _ kids: [Fake]) { self.init(role, nil, kids) }

    func attributes() -> ElementAttributes { a }
    func children() -> [Fake] { kids }
}

func rect(_ x: Double, _ y: Double, _ w: Double, _ h: Double) -> CGRect { CGRect(x: x, y: y, width: w, height: h) }

@Suite struct LocatorTests {
    let app = Fake("AXApplication", "Demo", [
        Fake("AXMenuBar"),
        Fake("AXWindow", "Main", [
            Fake("AXButton", "OK"),
            Fake("AXButton"),
            Fake("AXButton"),
            Fake("AXButton", "OK"),
        ]),
    ])

    @Test func indexesCountOnlySiblingsWithTheSameRoleAndName() {
        let steps = Locator.steps(for: app.kids[1].kids.map(\.a))
        #expect(steps.map(\.index) == [0, 0, 1, 1])
        #expect(steps.map(\.name) == ["OK", nil, nil, "OK"])
    }

    @Test func resolvesAPathItWalked() {
        let locator = Locator([.init(role: "window", name: "Main", index: 0), .init(role: "button", name: nil, index: 1)])
        #expect(locator.resolve(from: app)?.a == app.kids[1].kids[2].a)
    }

    @Test func aNamedElementSurvivesASiblingInsertedBeforeIt() {
        let locator = Locator([.init(role: "window", name: "Main", index: 0), .init(role: "button", name: "OK", index: 1)])
        var changed = app
        changed.kids[1].kids.insert(Fake("AXButton", "Cancel"), at: 0)
        #expect(locator.resolve(from: changed)?.a.title == "OK")
        #expect(locator.resolve(from: changed) != nil)
    }

    @Test func isStaleOnceTheElementIsRenamed() {
        let locator = Locator([.init(role: "window", name: "Main", index: 0), .init(role: "button", name: "OK", index: 1)])
        var renamed = app
        renamed.kids[1].kids[3] = Fake("AXButton", "Done")
        #expect(locator.resolve(from: renamed) == nil)
    }

    @Test func followsARenamedAncestorOnlyWhenItIsTheOnlyOneOfItsRole() {
        let locator = Locator([.init(role: "window", name: "Main", index: 0), .init(role: "button", name: "OK", index: 1)])
        var retitled = app
        retitled.kids[1].a.title = "Hello - Text Editor"
        #expect(locator.resolve(from: retitled)?.a == app.kids[1].kids[3].a)
        var twoWindows = retitled
        twoWindows.kids.append(Fake("AXWindow", "Second", retitled.kids[1].kids))
        #expect(locator.resolve(from: twoWindows) == nil, "which window is ambiguous")
        let window = Locator([.init(role: "window", name: "Main", index: 0)])
        #expect(window.resolve(from: retitled) == nil, "a renamed element itself is stale")
    }

    @Test func namesByIdentifierBeforeTitleAndNeverByValue() {
        #expect(ElementAttributes(role: "AXButton", title: "Save", identifier: "save").name == "save")
        #expect(ElementAttributes(role: "AXStaticText", value: "14 photos").name == nil)
    }
}

@Suite struct RefMapTests {
    @Test func keepsANumberPerLocatorAndNeverReusesOne() {
        var map = RefMap()
        let a = Locator([.init(role: "button", name: "A", index: 0)])
        let b = Locator([.init(role: "button", name: "B", index: 0)])
        #expect(map.ref(for: a) == 1)
        #expect(map.ref(for: b) == 2)
        #expect(map.ref(for: a) == 1)
        #expect(map.locator(for: 2) == b)
    }

    @Test func keepsARefThroughARenamedAncestorOnlyWhenItWasTheOnlyOneOfItsRole() {
        func path(_ window: String, sole: Bool) -> Locator {
            Locator([.init(role: "window", name: window, index: 0, soleOfRole: sole), .init(role: "textbox", name: "view", index: 0)])
        }
        var map = RefMap()
        #expect(map.ref(for: path("Untitled", sole: true)) == 1)
        #expect(map.ref(for: path("Hello - Text Editor", sole: true)) == 1)
        #expect(map.locator(for: 1) == path("Hello - Text Editor", sole: true))
        // Alongside another window, a window's name is what tells them apart.
        #expect(map.ref(for: path("Second", sole: false)) == 2)
    }

    /// Each hobo ui command loads the map afresh, so the rename is followed from the file too.
    @Test func keepsARefThroughARenameAfterALoad() throws {
        func path(_ window: String) -> Locator {
            Locator([.init(role: "window", name: window, index: 0, soleOfRole: true), .init(role: "textbox", name: "view", index: 0)])
        }
        var map = RefMap()
        #expect(map.ref(for: path("Untitled")) == 1)
        var loaded = try JSONDecoder().decode(RefMap.self, from: JSONEncoder().encode(map))
        #expect(loaded.ref(for: path("Hello - Text Editor")) == 1)
    }

    @Test func survivesTheFile() throws {
        var map = RefMap()
        _ = map.ref(for: Locator([.init(role: "window", name: "W", index: 0)]))
        let directory = FileManager.default.temporaryDirectory.appending(path: "hobo-ui-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = RefStore(directory: directory)
        try store.save(map, for: "com.example.App")
        var loaded = store.load("com.example.App")
        #expect(loaded == map)
        #expect(loaded.ref(for: Locator([.init(role: "button", name: nil, index: 0)])) == 2)
        #expect(store.load("com.example.Other") == RefMap())
    }

    // Runs against one app at once mustn't each number their own copy, giving a ref two meanings.
    @Test func concurrentUpdatesNeverShareANumber() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "hobo-ui-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = RefStore(directory: directory)
        DispatchQueue.concurrentPerform(iterations: 16) { index in
            _ = try? store.update("com.example.App") { $0.ref(for: Locator([.init(role: "button", name: "\(index)", index: 0)])) }
        }
        let refs = store.load("com.example.App").entries.map(\.ref)
        #expect(refs.sorted() == Array(1...16))
    }

    @Test func parsesRefs() {
        #expect(RefMap.parse("e12") == 12)
        #expect(RefMap.parse("e0") == nil)
        #expect(RefMap.parse("12") == nil)
        #expect(RefMap.parse("ex") == nil)
    }
}

@Suite struct SnapshotTests {
    func snapshot(_ app: Fake, _ options: SnapshotOptions = SnapshotOptions(), refs: inout RefMap) -> AppSnapshot {
        let elements = SnapshotBuilder(options: options, scale: PixelScale(1)).build(root: app, locator: Locator(), isApp: true, refs: &refs)
        return AppSnapshot(app: AppIdentity(name: "Demo", id: "com.example.Demo", pid: 7), scale: 1, elements: elements)
    }

    @Test func foldsUnnamedGroupsAndLeavesOutTheMenuBar() {
        var refs = RefMap()
        let app = Fake("AXApplication", [
            Fake("AXMenuBar", [Fake("AXMenuBarItem", "File")]),
            Fake("AXWindow", "Main", frame: rect(0, 25, 800, 600), [
                Fake("AXGroup", [Fake("AXGroup", [Fake("AXButton", "Save", id: "save", frame: rect(10, 40, 80, 28))])]),
                Fake("AXStaticText", value: "14 photos"),
            ]),
        ])
        #expect(snapshot(app, refs: &refs).text == """
            app Demo (com.example.Demo) pid 7
            - window "Main" [e1] (0,25 800×600)
              - button "Save" [e2] #save (10,40 80×28)
              - text [e3] = "14 photos"
            """)
    }

    @Test func keepsRefsAcrossSnapshotsAndNumbersNewElementsOnward() {
        var refs = RefMap()
        var app = Fake("AXApplication", [Fake("AXWindow", "Main", [Fake("AXButton", "A"), Fake("AXButton", "B")])])
        _ = snapshot(app, refs: &refs)
        app.kids[0].kids.insert(Fake("AXButton", "New"), at: 0)
        let second = snapshot(app, refs: &refs)
        #expect(second.elements[0].children.map(\.ref) == ["e4", "e2", "e3"])
    }

    @Test func countsOffscreenChildrenAndThoseOverTheLimit() {
        var refs = RefMap()
        let rows = (0..<200).map { Fake("AXRow", "Row \($0)", frame: rect(0, Double($0) * 20, 100, 20)) }
        let app = Fake("AXApplication", [Fake("AXWindow", "Main", [Fake("AXScrollArea", "List", frame: rect(0, 0, 100, 1200), rows)])])
        let area = snapshot(app, refs: &refs).elements[0].children[0]
        #expect(area.children.count == 50)
        #expect(area.more == 10)
        #expect(area.offscreen == 140)
        let all = snapshot(app, SnapshotOptions(all: true), refs: &refs).elements[0].children[0]
        #expect(all.children.count == 200)
        #expect(all.more == nil && all.offscreen == nil)
    }

    // `snapshot --root e2`: the element itself heads the tree, under the ref it already had.
    @Test func aRootShowsItsOwnSubtreeUnderItsRef() throws {
        var refs = RefMap()
        let app = Fake("AXApplication", [Fake("AXWindow", "Main", [Fake("AXGroup", "Panel", [Fake("AXButton", "A")]), Fake("AXButton", "B")])])
        _ = snapshot(app, refs: &refs)
        let locator = try #require(refs.locator(for: 2))
        let panel = try #require(locator.resolve(from: app))
        let shown = SnapshotBuilder(options: SnapshotOptions(), scale: PixelScale(1)).build(root: panel, locator: locator, isApp: false, refs: &refs)
        #expect(shown.map(\.ref) == ["e2"])
        #expect(shown[0].children.map(\.ref) == ["e3"])
    }

    // A scroll area inside another shows only what both let through.
    @Test func nestedScrollAreasClipToBoth() {
        var refs = RefMap()
        let rows = (0..<10).map { Fake("AXRow", "Row \($0)", frame: rect(0, Double($0) * 20, 100, 20)) }
        let app = Fake("AXApplication", [Fake("AXWindow", "Main", [
            Fake("AXScrollArea", "Outer", frame: rect(0, 0, 100, 60), [Fake("AXScrollArea", "Inner", frame: rect(0, 0, 100, 200), rows)]),
        ])])
        let inner = snapshot(app, refs: &refs).elements[0].children[0].children[0]
        #expect(inner.children.map(\.name) == ["Row 0", "Row 1", "Row 2"])
        #expect(inner.offscreen == 7)
    }

    // A context menu hangs from the row it was opened on, but is a window of its own: neither it
    // nor the submenu beside it is clipped by the row's list.
    @Test func aMenuIsNotClippedByTheScrollAreaItWasOpenedIn() {
        var refs = RefMap()
        let submenu = Fake("AXMenu", frame: rect(260, 40, 100, 60), [Fake("AXMenuItem", "Named", frame: rect(260, 45, 100, 24))])
        let menu = Fake("AXMenu", frame: rect(150, 20, 110, 60), [Fake("AXMenuItem", "Move to Project", frame: rect(150, 45, 110, 24), [submenu])])
        let app = Fake("AXApplication", [Fake("AXWindow", "Main", [
            Fake("AXScrollArea", "List", frame: rect(0, 0, 200, 300), [
                Fake("AXRow", "Photo", frame: rect(0, 0, 200, 20), [menu]),
                Fake("AXRow", "Below", frame: rect(0, 400, 200, 20)),
            ]),
        ])])
        #expect(snapshot(app, refs: &refs).text == """
            app Demo (com.example.Demo) pid 7
            - window "Main" [e1]
              - scrollarea "List" [e2] (0,0 200×300)
                - row "Photo" [e3] (0,0 200×20)
                  - menu [e4] (150,20 110×60)
                    - menuitem "Move to Project" [e5] (150,45 110×24)
                      - menu [e6] (260,40 100×60)
                        - menuitem "Named" [e7] (260,45 100×24)
                … 1 more offscreen
            """)
    }

    @Test func depthOneShowsWindowsOnly() {
        var refs = RefMap()
        let app = Fake("AXApplication", [Fake("AXWindow", "Main", [Fake("AXButton", "A")])])
        let shown = snapshot(app, SnapshotOptions(depth: 1), refs: &refs)
        #expect(shown.elements[0].children.isEmpty)
        #expect(shown.elements[0].deeper == 1)
        #expect(shown.text.hasSuffix("  … 1 deeper"))
    }

    @Test func showsStatesAndQuotesValuesOnOneLine() {
        var node = SnapshotNode(
            ref: 5, attributes: ElementAttributes(role: "AXCheckBox", title: "Wrap", value: "1", enabled: false), scale: PixelScale(1)
        )
        #expect(AppSnapshot.line(node) == #"checkbox "Wrap" [e5] disabled checked"#)
        node = SnapshotNode(ref: 6, attributes: ElementAttributes(role: "AXTextArea", value: "a \"b\"\nc"), scale: PixelScale(1))
        #expect(AppSnapshot.line(node) == #"textbox [e6] = "a \"b\"\nc""#)
        node = SnapshotNode(ref: 7, attributes: ElementAttributes(role: "AXTextArea", value: "a\r\nb\rc"), scale: PixelScale(1))
        #expect(AppSnapshot.line(node) == #"textbox [e7] = "a\r\nb\rc""#)
        #expect(AppSnapshot.quoted(String(repeating: "x", count: 81)) == "\"" + String(repeating: "x", count: 80) + "…\"")
    }

    @Test func leavesOutWhatSaysNothing() {
        // AppKit's made-up identifiers, and zero-size elements such as a scroll bar's hidden arrows.
        #expect(ElementAttributes(role: "AXScrollArea", identifier: "_NS:8").identifier == nil)
        var refs = RefMap()
        let app = Fake("AXApplication", [Fake("AXWindow", "Main", [Fake("AXButton", "Shown"), Fake("AXButton", "Hidden", frame: .zero)])])
        let window = snapshot(app, refs: &refs).elements[0]
        #expect(window.children.map(\.name) == ["Shown"])
        #expect(window.offscreen == 1)
    }

    @Test func showsAnUnnamedElementBySubrole() {
        let close = ElementAttributes(role: "AXButton", subrole: "AXCloseButton")
        #expect(SnapshotNode(ref: 1, attributes: close, scale: PixelScale(1)).role == "closebutton")
        let named = ElementAttributes(role: "AXButton", subrole: "AXCloseButton", title: "Close")
        #expect(SnapshotNode(ref: 1, attributes: named, scale: PixelScale(1)).role == "button")
    }

    @Test func framesAreScreenshotPixels() {
        let scale = PixelScale(2)
        #expect(scale.pixels(rect(10, 20, 30, 40)) == PixelRect(x: 20, y: 40, width: 60, height: 80))
        #expect(scale.points(PixelPoint(x: 840, y: 412)) == CGPoint(x: 420, y: 206))
        var refs = RefMap()
        let app = Fake("AXApplication", [Fake("AXWindow", "Main")])
        let shown = SnapshotBuilder(options: SnapshotOptions(), scale: scale).build(root: app, locator: Locator(), isApp: true, refs: &refs)
        #expect(AppSnapshot(app: AppIdentity(name: "Demo", id: nil, pid: 7), scale: 2, elements: shown).text == """
            app Demo pid 7
            scale 2
            - window "Main" [e1]
            """)
    }

    // The iOS home screen gives such frames while it comes back (hobo-cvu).
    @Test(arguments: [
        CGRect.null, .infinite, rect(.nan, 0, 10, 10), rect(0, -.infinity, 10, 10), rect(0, 0, .infinity, 10),
        rect(0, 0, 10, .nan), rect(1e300, 0, 10, 10), rect(0, 0, 10, 1e19),
    ])
    func aFrameThatIsNoPlaceOnAScreenIsNoFrame(frame: CGRect) {
        var refs = RefMap()
        let app = Fake("AXApplication", [Fake("AXWindow", "Main", [Fake("AXButton", "Photos", frame: frame)])])
        #expect(snapshot(app, refs: &refs).text == """
            app Demo (com.example.Demo) pid 7
            - window "Main" [e1]
              - button "Photos" [e2]
            """)
    }

    @Test func aFrameFarOffTheScreenIsKept() {
        let far = rect(-10_000_000, 0, 10_000_000, 20)
        #expect(ElementAttributes(role: "AXButton", frame: far).frame == far)
    }

    @Test func findsTextAnywhere() {
        let app = Fake("AXApplication", [Fake("AXWindow", "Main", [Fake("AXGroup", [Fake("AXStaticText", value: "14 photos")])])])
        let found = allElements(under: app, locator: Locator()).filter { $0.1.contains("photos") }
        #expect(found.map(\.2.description) == ["window:Main[0]/group[0]/text[0]"])
    }
}

@Suite struct ShowingTextTests {
    let app = Fake("AXApplication", [
        Fake("AXMenuBar", [Fake("AXMenuBarItem", "Remove")]),
        Fake("AXWindow", "Main", [
            Fake("AXButton", "Remove"),
            Fake("AXButton", "Remove All"),
            Fake("AXMenu", [Fake("AXMenuItem", "Remove")]),
            Fake("AXCell", "NAS", [Fake("AXStaticText", value: "NAS")]),
            Fake("AXButton", "Save…"),
            Fake("AXCheckBox", "bold", value: "1"),
            Fake("AXStaticText", value: "1"),
        ]),
    ])

    func found(_ text: String, role: String? = nil) -> [String] {
        elements(showing: text, role: role, under: app).map(\.2.description)
    }

    @Test func saysWhatTheMenuBarShows() {
        let app = Fake("AXApplication", [
            Fake("AXMenuBar", [Fake("AXMenuBarItem", "Edit", [Fake("AXMenu", [Fake("AXMenuItem", "Undo Typing")])])]),
            Fake("AXWindow", "Main", [Fake("AXButton", "Remove")]),
        ])
        #expect(menuBarShows("Edit", under: app))
        #expect(menuBarShows("Undo Typing", under: app))
        #expect(!menuBarShows("Undo", under: app))
        #expect(menuBarShows("Undo", partial: true, under: app))
        #expect(!menuBarShows("Remove", under: app))
    }

    @Test func matchesTheWholeTextOutsideTheMenuBar() {
        #expect(found("Remove") == ["window:Main[0]/button:Remove[0]", "window:Main[0]/menu[0]/menuitem:Remove[0]"])
        #expect(found("Remov").isEmpty)
        #expect(found("Save...") == ["window:Main[0]/button:Save…[0]"])
    }

    @Test func containsMatchesPartOfTheTextOnlyOncePerElement() {
        func partly(_ text: String) -> [String] { elements(showing: text, partial: true, role: nil, under: app).map(\.2.description) }
        #expect(partly("Remove A") == ["window:Main[0]/button:Remove All[0]"])
        #expect(partly("Remov").count == 3)
        // The cell, not its text as well.
        #expect(partly("NA") == ["window:Main[0]/cell:NAS[0]"])
        #expect(elements(showing: "Remov", partial: true, role: "button", under: app).count == 2)
    }

    @Test func includeKeepsOnlyTheElementsItAccepts() {
        let inMenu = elements(showing: "Remove", role: nil, under: app) { $0.attributes().role == "menuitem" }
        #expect(inMenu.map(\.2.description) == ["window:Main[0]/menu[0]/menuitem:Remove[0]"])
    }

    // `click --role`: an element that shows no text is found by its role alone, and so is one
    // inside another of the role.
    @Test func withNoTextEveryElementOfTheRoleMatches() {
        func ofRole(_ role: String, under root: Fake) -> [String] {
            elements(showing: nil, role: role, under: root).map(\.2.description)
        }
        #expect(ofRole("button", under: app).count == 3)
        #expect(ofRole("menuitem", under: app) == ["window:Main[0]/menu[0]/menuitem:Remove[0]"])
        let nested = Fake("AXApplication", [Fake("AXWindow", "Main", [Fake("AXGroup", "Outer", [Fake("AXGroup", "Inner")])])])
        #expect(ofRole("group", under: nested).count == 2)
    }

    @Test func aCheckboxStateIsNotTextItShows() {
        #expect(found("1") == ["window:Main[0]/text[0]"])
    }

    /// `wait --text` (part of the text) looks where `click --text` (all of it) does, at the same text.
    @Test func waitingForTextAgreesWithClickingIt() {
        func waited(_ text: String) -> [String] {
            searchableElements(under: app).filter { $0.1.contains(text) }.map(\.2.description)
        }
        #expect(waited("Save...") == found("Save..."))
        #expect(waited("1") == found("1"))
        #expect(waited("Remov") == [
            "window:Main[0]/button:Remove[0]", "window:Main[0]/button:Remove All[0]", "window:Main[0]/menu[0]/menuitem:Remove[0]",
        ])
    }

    @Test func aRoleNarrowsToWhatSnapshotCallsIt() {
        #expect(found("Remove", role: "menuitem") == ["window:Main[0]/menu[0]/menuitem:Remove[0]"])
        #expect(found("Remove", role: "MenuItem").count == 1)
        #expect(found("Remove", role: "checkbox").isEmpty)
    }

    @Test func anElementInsideAnotherMatchIsLeftToTheOuterOne() {
        #expect(found("NAS") == ["window:Main[0]/cell:NAS[0]"])
        #expect(found("NAS", role: "text") == ["window:Main[0]/cell:NAS[0]/text[0]"])
    }

    @Test func matchesInOneFrameAreOneMatch() {
        let item = rect(10, 40, 120, 22)
        let menu = Fake("AXApplication", [Fake("AXWindow", "Main", [
            Fake("AXMenu", [Fake("AXMenuItem", "All Photos", frame: item)]),
            Fake("AXMenu", [Fake("AXMenuItem", "All Photos", frame: item), Fake("AXMenuItem", "All Photos", frame: rect(10, 62, 120, 22))]),
            Fake("AXButton", "All Photos", frame: item),
        ])])
        let found = elements(showing: "All Photos", role: nil, under: menu).map(\.2.description)
        #expect(found == [
            "window:Main[0]/menu[0]/menuitem:All Photos[0]",
            "window:Main[0]/menu[1]/menuitem:All Photos[1]",
            "window:Main[0]/button:All Photos[0]",
        ])
    }
}

/// `key`'s note of what had the focus, from the element a backend named.
@Suite struct FocusTests {
    /// A view that is no accessibility element: macOS names it as the focus, with the group as
    /// its parent, but the group doesn't list it.
    let terminal = Fake("AXUnknown", frame: rect(200, 25, 600, 600))
    let field = Fake("AXTextField", "Search", frame: rect(10, 40, 180, 28))
    var pane: Fake { Fake("AXGroup", "Session", frame: rect(200, 25, 600, 600), []) }
    var window: Fake { Fake("AXWindow", "Main", frame: rect(0, 25, 800, 600), [field, pane]) }
    var app: Fake { Fake("AXApplication", "Demo", [window]) }

    func said(_ lineage: [Fake], refs: inout RefMap) -> (text: String, node: SnapshotNode)? {
        focusDescription(of: lineage, under: app, same: { $0.a == $1.a }, scale: PixelScale(1), refs: &refs)
    }

    @Test func aListedElementIsItsSnapshotLineWithARefThatResolves() throws {
        var refs = RefMap()
        let focus = try #require(said([field, window, app], refs: &refs))
        #expect(focus.text == #"textbox "Search" [e1] (10,40 180×28)"#)
        #expect(focus.node.ref == "e1")
        #expect(try #require(refs.locator(for: 1)).resolve(from: app)?.a == field.a)
    }

    @Test func anElementTheAppDoesntListIsSaidToBeOne() throws {
        var refs = RefMap()
        let focus = try #require(said([terminal, pane, window, app], refs: &refs))
        #expect(focus.text == #"an element the app doesn't list for accessibility (200,25 600×600), in group "Session" [e1] (200,25 600×600)"#)
        // No ref: nothing could resolve it.
        #expect(focus.node.ref == "")
        #expect(try #require(refs.locator(for: 1)).resolve(from: app)?.a == pane.a)
    }

    /// The element around it is the nearest one the app lists, which isn't always its parent.
    @Test func anUnlistedElementInsideAnotherIsPlacedInTheNearestListedOne() throws {
        var refs = RefMap()
        let scroller = Fake("AXUnknown", frame: rect(200, 25, 600, 300))
        let focus = try #require(said([terminal, scroller, pane, window, app], refs: &refs))
        #expect(focus.text == #"an element the app doesn't list for accessibility (200,25 600×600), in group "Session" [e1] (200,25 600×600)"#)
        // Nothing the app lists is around this one, so there is nothing to place it in.
        #expect(said([terminal, scroller], refs: &refs)?.text == "an element the app doesn't list for accessibility (200,25 600×600)")
    }

    @Test func theAppItselfIsNothing() {
        var refs = RefMap()
        #expect(said([app], refs: &refs) == nil)
    }
}

@Suite struct PathTests {
    let save = Fake("AXButton", "Save", frame: rect(10, 40, 80, 28))
    var group: Fake { Fake("AXGroup", [Fake("AXButton", "Cancel"), save]) }
    var window: Fake { Fake("AXWindow", "Main", frame: rect(0, 25, 800, 600), [Fake("AXButton", "Save"), group]) }
    var app: Fake { Fake("AXApplication", "Demo", [window]) }

    func shown(_ lineage: [Fake], refs: inout RefMap) -> String {
        let nodes = path(to: lineage, same: { $0.a == $1.a && $0.kids.count == $1.kids.count }, scale: PixelScale(1), refs: &refs)
        return AppSnapshot(app: AppIdentity(name: "Demo", id: nil, pid: 7), scale: 1, elements: nodes).text
    }

    @Test func showsTheWayFromTheWindowWithRefsThatResolve() throws {
        var refs = RefMap()
        #expect(shown([save, group, window, app], refs: &refs) == """
            app Demo pid 7
            - window "Main" [e1] (0,25 800×600)
              - button "Save" [e2] (10,40 80×28)
            """)
        // e2 is the Save inside the folded group, not the window's own Save.
        let locator = try #require(refs.locator(for: 2))
        #expect(locator.description == "window:Main[0]/group[0]/button:Save[0]")
        #expect(locator.resolve(from: app)?.a == save.a)
    }

    @Test func anElementItsParentDoesntListHasNoRef() {
        var refs = RefMap()
        let stray = Fake("AXButton", "Stray")
        #expect(shown([stray, window, app], refs: &refs) == """
            app Demo pid 7
            - window "Main" [e1] (0,25 800×600)
              - button "Stray"
            """)
    }

    @Test func anUnnamedGroupAtThePointIsShown() {
        var refs = RefMap()
        #expect(shown([group, window, app], refs: &refs).hasSuffix("\n  - group [e2]"))
    }
}

@Suite struct KeyTests {
    @Test func parsesModifiersAndNamedKeys() throws {
        #expect(try KeySpec.parse("cmd+shift+k") == KeySpec(modifiers: [.command, .shift], key: "k"))
        #expect(try KeySpec.parse("cmd+shift+k").keyCode == 0x28)
        #expect(try KeySpec.parse("return") == KeySpec(modifiers: [], key: "return"))
        #expect(try KeySpec.parse("enter").keyCode == 0x24)
        #expect(try KeySpec.parse("ctrl+F2") == KeySpec(modifiers: [.control], key: "f2"))
        #expect(try KeySpec.parse("cmd++") == KeySpec(modifiers: [.command], key: "="))
        #expect(try KeySpec.parse("cmd+minus") == KeySpec(modifiers: [.command], key: "-"))
        #expect(try KeySpec.parse("cmd+plus") == KeySpec.parse("cmd++"))
        #expect(try KeySpec.parse("cmd+minus") == KeySpec.parse("cmd+-"))
        #expect(try KeySpec.parse("cmd+Comma") == KeySpec.parse("cmd+,"))
    }

    @Test func rejectsWhatItDoesNotKnow() {
        func message(_ parse: () throws -> Any) -> String? {
            do { _ = try parse() } catch { return (error as? ValidationError)?.message }
            return nil
        }
        #expect(message { try KeySpec.parse("hyper+k") } == KeyError.unknownModifier("hyper").description)
        #expect(message { try KeySpec.parse("cmd+blah") } == KeyError.unknownKey("blah").description)
        #expect(message { try KeySpec.parse("cmd+") } == KeyError.noKey("cmd+").description)
        #expect(message { try Modifier.parseList("cmd,meta") } == KeyError.unknownModifier("meta").description)
    }
}

@Suite struct CommandTests {
    @Test func parsesEachCommand() throws {
        #expect(try HoboUI.parseAsRoot(["click", "e12", "--mods", "cmd,shift"]) is HoboUI.Click)
        #expect(try HoboUI.parseAsRoot(["click", "--text", "Remove", "--role", "menuitem", "--press"]) is HoboUI.Click)
        #expect(try HoboUI.parseAsRoot(["click", "--text", "IMG_0001", "--contains"]) is HoboUI.Click)
        #expect((try HoboUI.parseAsRoot(["click", "--role", "segment", "--in", "e16"]) as? HoboUI.Click)?.role == "segment")
        #expect((try HoboUI.parseAsRoot(["click", "--text", "IMG_0001.jpg", "--in", "e30"]) as? HoboUI.Click)?.in == "e30")
        #expect((try HoboUI.parseAsRoot(["click", "--text", "Aizy", "--index", "2"]) as? HoboUI.Click)?.index == 2)
        #expect(try HoboUI.parseAsRoot(["hover", "e12", "--app", "Photos"]) is HoboUI.Hover)
        #expect((try HoboUI.parseAsRoot(["hover", "840,412"]) as? HoboUI.Hover)?.at == "840,412")
        #expect(try HoboUI.parseAsRoot(["scroll", "e5", "down", "10"]) is HoboUI.Scroll)
        #expect(try HoboUI.parseAsRoot(["scroll", "--to", "e40"]) is HoboUI.Scroll)
        #expect(try HoboUI.parseAsRoot(["menu", "File > Save"]) is HoboUI.Menu)
        #expect(try HoboUI.parseAsRoot(["at", "840,412", "--json"]) is HoboUI.At)
        #expect(try HoboUI.parseAsRoot(["wait", "--app", "TextEdit"]) is HoboUI.Wait)
        #expect((try HoboUI.parseAsRoot(["wait", "--text", "Move", "--role", "button"]) as? HoboUI.Wait)?.role == "button")
        #expect(try HoboUI.parseAsRoot(["choose", "~/Pictures", "--app", "Candela"]) is HoboUI.Choose)
        #expect(try HoboUI.parseAsRoot(["choose", #"C:\Users\hobo\a.txt"#, "--app", "notepad"]) is HoboUI.Choose)
        #expect(try HoboUI.parseAsRoot(["type", "hello", "--into", "e3"]) is HoboUI.TypeText)
        #expect((try HoboUI.parseAsRoot(["type", "", "--into", "e3", "--replace"]) as? HoboUI.TypeText)?.replace == true)
    }

    @Test(arguments: [
        ["click", "nowhere"], ["hover"], ["hover", "nowhere"], ["hover", "e1", "e2"], ["click", "1,2", "--press"], ["at", "e12"], ["at"], ["click"], ["click", "e1", "--text", "OK"], ["click", "e1", "--role", "button"], ["click", "e1", "--contains"], ["click", "e1", "--in", "e2"], ["click", "--text", "OK", "--in", "list"],
        ["click", "--text", ""], ["click", "--role", ""], ["click", "--role", "button", "--contains"], ["click", "--role", "button", "--in", "list"], ["click", "e1", "--index", "1"], ["click", "--text", "OK", "--index", "0"], ["click", "--text", "OK", "--index", "x"], ["wait", "--text", ""], ["scroll", "e5"], ["wait"], ["wait", "--ref", "e1", "--text", "x"],
        ["wait", "--app", "X", "--role", "button"], ["wait", "--ref", "e1", "--role", "button"],
        ["key", "cmd+blah"], ["choose", "Pictures/a.png"], ["snapshot", "--depth", "0"], ["snapshot", "--role", "button", "--depth", "2"], ["menu", " > "],
        ["wait", "--app", "X", "--timeout", "0"], ["wait", "--app", "X", "--timeout", "nan"], ["wait", "--app", "X", "--timeout", "inf"],
    ])
    func rejectsUsageErrors(_ arguments: [String]) {
        #expect(throws: (any Error).self) { try HoboUI.parseAsRoot(arguments) }
    }

    // `click "$ref"` with nothing found says so, rather than ending on an empty "not ", and
    // says only that: the usage of a well-formed command would bury it.
    @Test func saysARefIsEmpty() {
        for arguments in [["click", ""], ["hover", ""], ["drag", " ", "1,2"], ["scroll", "", "down"]] {
            let error = #expect(throws: (any Error).self) { try HoboUI.parseAsRoot(arguments) }
            let printed = error.map(HoboUI.usageError(for:))
            #expect(printed?.contains("the ref or point is empty") == true, "\(arguments)")
            #expect(printed?.contains("Usage:") == false, "\(printed ?? "")")
        }
    }

    // A direction given as an option is put right with the positional form.
    @Test func hintsAtAScrollDirectionGivenAsAnOption() {
        let hint = { HoboUI.scrollHint(for: $0)?.components(separatedBy: ": ").last }
        #expect(hint(["scroll", "e99", "--down", "600"]) == "scroll e99 down 600")
        #expect(hint(["scroll", "--app", "Candela", "e99", "--down=6"]) == "scroll e99 down 6")
        #expect(hint(["scroll", "840,412", "--left"]) == "scroll 840,412 left")
        #expect(hint(["scroll", "--up", "3"]) == "scroll <ref|x,y> up 3")
        #expect(HoboUI.scrollHint(for: ["scroll", "e99", "sideways"]) == nil)
        #expect(HoboUI.scrollHint(for: ["click", "--down"]) == nil)
    }

    // A ref given as --ref is put right with the positional form, only for commands that take one.
    @Test func hintsAtARefGivenAsAnOption() {
        let hint = { HoboUI.refOptionHint(for: $0)?.components(separatedBy: ": ").last }
        #expect(hint(["click", "--ref", "e47"]) == "click e47")
        #expect(hint(["--app", "Photos", "click", "--ref=e47"]) == "click e47")
        #expect(hint(["click", "--ref"]) == "click e12")
        #expect(hint(["hover", "--ref", "e47"]) == "hover e47")
        #expect(HoboUI.refOptionHint(for: ["wait", "--ref", "e47", "--gone"]) == nil)
        #expect(HoboUI.refOptionHint(for: ["type", "--ref", "e47", "hi"]) == nil)
        #expect(HoboUI.refOptionHint(for: ["snapshot", "--ref", "e47"]) == nil)
        #expect(HoboUI.refOptionHint(for: ["click", "e47"]) == nil)
    }

    // `at` answers for whichever app is at the point, and takes the --app a wrapper gives every command.
    @Test(arguments: [["at", "840,412", "--app", "Candela"], ["at", "--app=Candela", "840,412", "--json"]])
    func atTakesAnAppItDoesNotUse(_ arguments: [String]) throws {
        let at = try #require(try HoboUI.parseAsRoot(arguments) as? HoboUI.At)
        #expect(at.point == "840,412")
        #expect(at.app == "Candela")
    }

    // rotate, keyboard and button act on the whole device, and take the --app a wrapper gives every command.
    @Test func deviceCommandsTakeAnAppTheyDoNotUse() throws {
        let rotate = try #require(try HoboUI.parseAsRoot(["rotate", "landscape-left", "--app", "Candela"]) as? HoboUI.Rotate)
        #expect(rotate.orientation == .landscapeLeft && rotate.app == "Candela")
        let keyboard = try #require(try HoboUI.parseAsRoot(["keyboard", "--app=Candela", "show", "--json"]) as? HoboUI.Keyboard)
        #expect(keyboard.visibility == .show && keyboard.app == "Candela")
        let button = try #require(try HoboUI.parseAsRoot(["button", "home", "--count", "2", "--app", "Candela"]) as? HoboUI.Button)
        #expect(button.button == .home && button.count == 2 && button.app == "Candela")
    }

    @Test(arguments: [["click", "840", "412"], ["hover", "840", "412"], ["drag", "840", "412", "e2"]])
    func aPointSplitAtASpaceIsToldToUseAComma(_ arguments: [String]) {
        do {
            _ = try HoboUI.parseAsRoot(arguments)
            Issue.record("parsed \(arguments)")
        } catch {
            let message = HoboUI.fullMessage(for: error)
            #expect(message.contains("x,y with a comma: 840,<y>"), "\(message)")
        }
    }

    /// What `hobo ui` prints for a usage error: the failing command's usage, not the root's.
    @Test(arguments: [
        (["key", "cmd+blah"], "key"), (["click"], "click"), (["choose", "Pictures/a.png"], "choose"),
        (["click", "e1", "--mods", "foo"], "click"), (["drag", "e1", "e2", "--mods", "foo"], "drag"),
    ])
    func aUsageErrorComesWithItsCommandsUsage(_ arguments: [String], _ command: String) {
        do {
            _ = try HoboUI.parseAsRoot(arguments)
            Issue.record("parsed \(arguments)")
        } catch {
            let message = HoboUI.fullMessage(for: error)
            #expect(message.contains("Usage:") && message.contains(" \(command) "), "\(message)")
        }
    }

    @Test func targetsAreRefsOrPoints() throws {
        #expect(try UITarget(parsing: "e3") == .ref(3))
        #expect(try UITarget(parsing: "840,412") == .point(PixelPoint(x: 840, y: 412)))
    }

    @Test func menuTitlesMatchWithEitherEllipsis() {
        #expect(MenuPath.parse("File > Save As…") == ["File", "Save As…"])
        #expect(MenuPath.matches("Save As…", "Save As..."))
        #expect(!MenuPath.matches("Save", "Save As…"))
    }
}

@Suite struct ScrollVisibilityTests {
    let outer = rect(0, 0, 400, 300)

    @Test func aPointInsideEveryAreaIsInView() {
        #expect(ScrollVisibility.obstruction(of: CGPoint(x: 50, y: 50), areas: []) == nil)
        #expect(ScrollVisibility.obstruction(of: CGPoint(x: 50, y: 50), areas: [outer, rect(0, 0, 200, 100)]) == nil)
    }

    @Test func pointsOutsideAnAreaScrollTowardThem() {
        let below = ScrollVisibility.obstruction(of: CGPoint(x: 50, y: 350), areas: [outer])
        #expect(below == .init(area: 0, visible: outer, direction: .down))
        #expect(ScrollVisibility.obstruction(of: CGPoint(x: 50, y: -10), areas: [outer])?.direction == .up)
        #expect(ScrollVisibility.obstruction(of: CGPoint(x: 450, y: 50), areas: [outer])?.direction == .right)
        #expect(ScrollVisibility.obstruction(of: CGPoint(x: -10, y: 50), areas: [outer])?.direction == .left)
    }

    // A horizontal list in a vertical scroll view, the list's row far down: the point is inside
    // the list's own frame, but the scroll view around it has to bring it in.
    @Test func anOuterAreaComesFirst() {
        let list = rect(0, 500, 2000, 100)
        let obstruction = ScrollVisibility.obstruction(of: CGPoint(x: 50, y: 550), areas: [outer, list])
        #expect(obstruction?.area == 0)
        #expect(obstruction?.direction == .down)
    }

    // Once the list shows, a cell scrolled off its right is the list's to bring in, though it's
    // past the scroll view's edge too, with the wheel over the part of the list the view shows.
    @Test func anInnerAreaScrollsWithinWhatTheOuterShows() {
        let list = rect(0, 250, 400, 100)
        let obstruction = ScrollVisibility.obstruction(of: CGPoint(x: 600, y: 270), areas: [outer, list])
        #expect(obstruction == .init(area: 1, visible: rect(0, 250, 400, 50), direction: .right))
    }

    // A cell off the list's right while the list is below the scroll view's: the view brings the
    // list in first.
    @Test func anInnerAreaOutOfViewIsTheOutersToBringIn() {
        let list = rect(0, 400, 400, 100)
        let obstruction = ScrollVisibility.obstruction(of: CGPoint(x: 600, y: 450), areas: [outer, list])
        #expect(obstruction == .init(area: 0, visible: outer, direction: .down))
    }

    // Three deep: a list below the part of a panel the scroll view shows, the panel partly in
    // view. The panel, not the outermost view, brings the list in, with the wheel over its shown part.
    @Test func theAreaThatBringsAnOutOfViewAreaInIsTheInnermostThatCan() {
        let panel = rect(0, 200, 400, 400)
        let list = rect(0, 700, 400, 100)
        let obstruction = ScrollVisibility.obstruction(of: CGPoint(x: 600, y: 750), areas: [outer, panel, list])
        #expect(obstruction == .init(area: 1, visible: rect(0, 200, 400, 100), direction: .down))
    }

    // A collapsed area shows nothing, though its centre is inside the area around it.
    @Test func aPointInAnEmptyAreaIsntInView() {
        let collapsed = rect(0, 100, 400, 0)
        let obstruction = ScrollVisibility.obstruction(of: CGPoint(x: 50, y: 100), areas: [outer, collapsed])
        #expect(obstruction?.area == 1)
        // Nothing of it on show for a wheel to reach, which scroll --to refuses rather than scroll the outer area.
        #expect(obstruction?.visible.isEmpty == true)
    }
}

@Suite struct RoleTests {
    @Test func mapsEachPlatformsRolesToTheSameARIAName() {
        #expect(UIRole.aria(.macOS, role: "AXButton") == "button")
        #expect(UIRole.aria(.linux, role: "push button") == "button")
        #expect(UIRole.aria(.windows, role: "Button") == "button")
        #expect(UIRole.aria(.macOS, role: "AXTextField") == "textbox")
        #expect(UIRole.aria(.linux, role: "entry") == "textbox")
        #expect(UIRole.aria(.windows, role: "Edit") == "textbox")
        #expect(UIRole.aria(.macOS, role: "AXStaticText") == "text")
        #expect(UIRole.aria(.linux, role: "label") == "text")
        #expect(UIRole.aria(.windows, role: "Text") == "text")
    }

    @Test func aSubroleCanSayMoreThanItsRole() {
        #expect(UIRole.aria(.macOS, role: "AXCheckBox", subrole: "AXSwitch") == "switch")
        #expect(UIRole.aria(.macOS, role: "AXTextField", subrole: "AXSearchField") == "searchbox")
        #expect(UIRole.aria(.macOS, role: "AXButton", subrole: "AXCloseButton") == "button")
    }

    /// An Android view says its class, and whose it is doesn't matter; what it adds (that it scrolls,
    /// or is a heading) counts only where the class says nothing better.
    @Test func androidsClassesMapByTheirLastName() {
        #expect(UIRole.aria(.android, role: "android.widget.Button") == "button")
        #expect(UIRole.aria(.android, role: "com.google.android.material.button.MaterialButton") == "button")
        #expect(UIRole.aria(.android, role: "android.widget.EditText", subrole: "password") == "textbox")
        #expect(UIRole.aria(.android, role: "android.view.View", subrole: "heading") == "heading")
        #expect(UIRole.aria(.android, role: "android.widget.TextView", subrole: "heading") == "heading")
        #expect(UIRole.aria(.android, role: "android.widget.FrameLayout", subrole: "scrollable") == "scrollarea")
        #expect(UIRole.aria(.android, role: "androidx.recyclerview.widget.RecyclerView", subrole: "scrollable") == "list")
        #expect(UIRole.aria(.android, role: "androidx.constraintlayout.widget.ConstraintLayout") == "group")
        #expect(UIRole.aria(.android, role: "com.example.MapView") == "mapview")
    }

    @Test func anUnmappedRoleShowsAsItself() {
        #expect(UIRole.aria(.macOS, role: "AXDateField") == "datefield")
        #expect(UIRole.aria(.linux, role: "desktop frame") == "desktopframe")
    }

    @Test func checkedComesFromTheValueOnMacOSAndTheStateElsewhere() {
        #expect(ElementAttributes(role: "AXCheckBox", value: "1").checked == true)
        #expect(ElementAttributes(platform: .iOS, role: "AXCheckBox", value: "1").checked == true)
        #expect(ElementAttributes(platform: .linux, role: "check box").checked == false)
        #expect(ElementAttributes(platform: .windows, role: "CheckBox", checked: true).checked == true)
        #expect(ElementAttributes(platform: .windows, role: "Button", checked: true).checked == nil)
    }

    @Test func snapshotsKeepTheNativeRole() {
        let node = SnapshotNode(ref: 1, attributes: ElementAttributes(platform: .linux, role: "push button", title: "OK"), scale: PixelScale(1))
        #expect(node.role == "button")
        #expect(node.nativeRole == "push button")
    }
}

@Suite struct AppMatchingTests {
    let notepad = RunningApp(identity: AppIdentity(name: "Notepad", id: "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App", pid: 10), aliases: ["notepad"])
    let editor = RunningApp(identity: AppIdentity(name: "Text Editor", id: "org.gnome.TextEditor", pid: 11))
    let files = RunningApp(identity: AppIdentity(name: "Files", id: "org.gnome.Nautilus", pid: 12))
    let otherFiles = RunningApp(identity: AppIdentity(name: "Files", id: "com.example.Files", pid: 13))

    func find(_ spec: String?, frontmost: RunningApp? = nil) throws -> Int32 {
        try RunningApp.find(spec, in: [notepad, editor, files, otherFiles], frontmost: frontmost).identity.pid
    }

    @Test func byIDAliasNameOrPidIgnoringCase() throws {
        #expect(try find("org.gnome.texteditor") == 11)
        #expect(try find("NOTEPAD") == 10)
        #expect(try find("text editor") == 11)
        #expect(try find("pid:12") == 12)
        #expect(try find(nil, frontmost: editor) == 11)
    }

    @Test func anAmbiguousNameFailsListingEach() {
        #expect {
            try find("Files")
        } throws: { error in
            let message = String(describing: error)
            return message.contains("org.gnome.Nautilus") && message.contains("com.example.Files") && message.contains("pid:<n>")
        }
    }

    @Test func nothingMatchingFails() {
        #expect(throws: UIError.self) { try find("Paint") }
        #expect(throws: UIError.self) { try find("pid:99") }
        #expect(throws: UIError.self) { try find(nil) }
    }
}

/// A Linux guest's backend, answering from a fixed tree, that records what it was asked.
final class FakeGuest: UITransport {
    var calls: [[String: Any]] = []
    /// Ops the guest fails, with the error it gives for each.
    var errors: [String: String] = [:]
    let tree: [String: Any] = [
        "id": 1, "role": "application", "title": "Text Editor", "children": [
            ["id": 2, "role": "frame", "title": "Untitled", "frame": [0, 0, 800, 600], "children": [
                ["id": 3, "role": "panel", "children": [
                    ["id": 4, "role": "push button", "title": "Save", "frame": [10, 10, 80, 30], "children": []],
                ]],
                ["id": 5, "role": "check box", "title": "Wrap", "checked": true, "frame": [10, 50, 80, 30], "children": []],
            ]],
        ],
    ]

    func send(_ line: Data) throws -> Data {
        let request = try JSONSerialization.jsonObject(with: line) as! [String: Any]
        calls.append(request)
        if let error = errors[request["op"] as! String] { return try JSONSerialization.data(withJSONObject: ["error": error]) }
        let ok: Any = switch request["op"] as! String {
        case "hello": ["platform": "linux", "scale": 2.0, "screen": [0, 0, 800, 600]]
        case "apps": ["apps": [["name": "Text Editor", "id": "org.gnome.TextEditor", "pid": 42]], "focused": 42]
        case "tree": tree
        case "node": ["id": 4, "role": "push button", "title": "Save", "frame": [10, 10, 80, 30]]
        case "at": ["id": 4, "role": "push button", "title": "Save", "frame": [10, 10, 80, 30]]
        case "parent": NSNull()
        case "windows": [[String: Any]]()
        default: NSNull()
        }
        return try JSONSerialization.data(withJSONObject: ["ok": ok])
    }

    var ops: [String] { calls.map { $0["op"] as! String } }
}

/// A guest showing one app's `tree`, which answers for an element's parent and for what's at a
/// point (the deepest element whose frame has it) from the tree.
final class TreeGuest: UITransport {
    let tree: [String: Any]
    var calls: [[String: Any]] = []

    init(_ tree: [String: Any]) { self.tree = tree }

    func nodes(_ node: [String: Any], parent: [String: Any]?) -> [(node: [String: Any], parent: [String: Any]?)] {
        [(node, parent)] + (node["children"] as! [[String: Any]]).flatMap { nodes($0, parent: node) }
    }

    func send(_ line: Data) throws -> Data {
        let request = try JSONSerialization.jsonObject(with: line) as! [String: Any]
        calls.append(request)
        let all = nodes(tree, parent: nil)
        let entry = all.first { $0.node["id"] as? Int == request["id"] as? Int }
        let ok: Any = switch request["op"] as! String {
        case "hello": ["platform": "linux", "scale": 1.0, "screen": [0, 0, 800, 600]]
        case "apps": ["apps": [["name": "Photos", "id": "org.example.Photos", "pid": 42]], "focused": 42]
        case "tree": tree
        case "node": entry?.node ?? NSNull()
        case "parent": entry?.parent ?? NSNull()
        case "at":
            all.last { entry in
                guard let f = entry.node["frame"] as? [Double], let x = request["x"] as? Double, let y = request["y"] as? Double else { return false }
                return CGRect(x: f[0], y: f[1], width: f[2], height: f[3]).contains(CGPoint(x: x, y: y))
            }?.node ?? NSNull()
        case "windows": [[String: Any]]()
        default: NSNull()
        }
        return try JSONSerialization.data(withJSONObject: ["ok": ok])
    }
}

@Suite struct RemoteBackendTests {
    func driver(_ guest: some UITransport) throws -> UIDriver<RemoteBackend> {
        let directory = FileManager.default.temporaryDirectory.appending(path: "hobo-ui-tests-\(UUID().uuidString)")
        return UIDriver(backend: try RemoteBackend(transport: guest), store: RefStore(directory: directory))
    }

    @Test func snapshotsAGuestsTreeInARIARolesAndScreenshotPixels() throws {
        let guest = FakeGuest()
        let outcome = try driver(guest).run(try HoboUI.parseAsRoot(["snapshot", "--app", "org.gnome.TextEditor"]))
        #expect(outcome.text == """
            app Text Editor (org.gnome.TextEditor) pid 42
            scale 2
            - window "Untitled" [e1] (0,0 1600×1200)
              - button "Save" [e2] (20,20 160×60)
              - checkbox "Wrap" [e3] (20,100 160×60) checked
            """)
        #expect(guest.ops.filter { $0 == "tree" }.count == 1)
    }

    @Test func clicksTheElementsCentreWhenItsWhatsThere() throws {
        let guest = FakeGuest()
        let outcome = try driver(guest).run(try HoboUI.parseAsRoot(["click", "--text", "Save"]))
        #expect(outcome.text == #"clicked button "Save" [e1] (20,20 160×60)"#)
        let click = try #require(guest.calls.first { $0["op"] as? String == "click" })
        #expect(click["x"] as? Double == 50)
        #expect(click["y"] as? Double == 25)
        #expect(guest.ops.contains("raise"))
    }

    /// A window the guest couldn't bring forward fails the click, and nothing is clicked: the click
    /// would land on whatever stayed in front (#74).
    @Test func aWindowThatDidntComeForwardFailsTheClickBeforeClicking() throws {
        let guest = FakeGuest()
        guest.errors["raise"] = #"Windows didn't bring "Untitled" forward: explorer (pid 7) stayed in front"#
        #expect {
            try driver(guest).run(try HoboUI.parseAsRoot(["click", "--text", "Save"]))
        } throws: { String(describing: $0).contains("explorer (pid 7) stayed in front") }
        #expect(!guest.ops.contains("click"))
    }

    /// Typing the guest couldn't deliver fails saying why, rather than saying it typed (#74).
    @Test func typingTheGuestCouldntDeliverFailsSayingWhy() throws {
        let guest = FakeGuest()
        guest.errors["type"] = "Windows took 3 of 26 input events (error 5): input is blocked"
        #expect {
            try driver(guest).run(try HoboUI.parseAsRoot(["type", "hello"]))
        } throws: { String(describing: $0).contains("input is blocked") }
    }

    /// A key, click, drag, scroll or hover the guest refused fails saying why, rather than saying
    /// it was done (#76).
    @Test func inputTheGuestRefusedFailsSayingWhy() throws {
        let blocked = "Windows took 0 of 2 input events (error 5): input is blocked"
        for (guestCall, arguments) in [
            ("key", ["key", "ctrl+s"]),
            ("click", ["click", "10,10"]),
            ("drag", ["drag", "10,10", "20,20"]),
            ("scroll", ["scroll", "10,10", "down"]),
            ("move", ["hover", "10,10"]),
        ] {
            let guest = FakeGuest()
            guest.errors[guestCall] = blocked
            #expect {
                try driver(guest).run(try HoboUI.parseAsRoot(arguments))
            } throws: { String(describing: $0).contains("input is blocked") }
        }
        let guest = FakeGuest()
        guest.errors["key"] = "this guest's keyboard has no key f12"
        #expect {
            try driver(guest).run(try HoboUI.parseAsRoot(["key", "f12"]))
        } throws: { String(describing: $0).contains("has no key f12") }
    }

    /// A hover moves the pointer and presses nothing: to an element's centre, with its app brought
    /// forward, or to a point as given, in screenshot pixels.
    @Test func hoverMovesThePointerWithoutClicking() throws {
        let guest = FakeGuest()
        let driver = try driver(guest)
        _ = try driver.run(try HoboUI.parseAsRoot(["snapshot"]))
        let outcome = try driver.run(try HoboUI.parseAsRoot(["hover", "e2"]))
        #expect(outcome.text == #"moved the pointer to button "Save" [e2] (20,20 160×60)"#)
        #expect(outcome.element?.ref == "e2")
        let move = try #require(guest.calls.last { $0["op"] as? String == "move" })
        #expect(move["x"] as? Double == 50)
        #expect(move["y"] as? Double == 25)
        #expect(guest.ops.contains("raise"))

        guest.calls = []
        let atPoint = try driver.run(try HoboUI.parseAsRoot(["hover", "300,40"]))
        #expect(atPoint.text == "moved the pointer to 300,40")
        let moved = guest.calls.filter { $0["op"] as? String == "move" }
        #expect(moved.count == 1)
        #expect(moved.first?["x"] as? Double == 150)
        #expect(moved.first?["y"] as? Double == 20)
        #expect(!guest.ops.contains("raise"))
        #expect(!guest.ops.contains("click"))
    }

    /// A ref no snapshot gave fails, as it does for a click, and moves nothing.
    @Test func hoverFailsOnARefNoSnapshotGave() throws {
        let guest = FakeGuest()
        let driver = try driver(guest)
        #expect {
            try driver.run(try HoboUI.parseAsRoot(["hover", "e99"]))
        } throws: { String(describing: $0).contains("has no ref e99") }
        #expect(!guest.ops.contains("move"))
    }

    /// The click that opens a file dialog returns before it shows, so `choose` looks more than once.
    @Test func chooseWaitsForTheFileDialogBeforeSayingThereIsNone() throws {
        let guest = FakeGuest()
        var driver = try driver(guest)
        driver.panelWait = 0.2
        #expect {
            try driver.run(try HoboUI.parseAsRoot(["choose", "~/Documents/a.txt"]))
        } throws: { error in
            String(describing: error).contains("Text Editor has no file dialog showing, and none came in 0.2 seconds")
        }
        #expect(guest.ops.filter { $0 == "tree" }.count > 1)
    }

    /// A dialog that shows a moment after `choose` first looks is the one it chooses in.
    @Test func chooseChoosesInAFileDialogThatShowsWhileItWaits() throws {
        final class LateDialog: UITransport {
            var treesBeforeTheDialog = 3
            var typed = ""
            var closed = false
            var keys: [String] = []
            var entry: [String: Any] { ["id": 4, "role": "text", "focused": true, "value": typed, "frame": [10, 10, 200, 30], "children": []] }
            func send(_ line: Data) throws -> Data {
                let request = try JSONSerialization.jsonObject(with: line) as! [String: Any]
                let ok: Any = switch request["op"] as! String {
                case "hello": ["platform": "linux", "scale": 1.0, "screen": [0, 0, 800, 600]]
                case "apps": ["apps": [["name": "Text Editor", "id": "org.gnome.TextEditor", "pid": 42]], "focused": 42]
                case "tree":
                    {
                        treesBeforeTheDialog -= 1
                        let dialog: [String: Any] = ["id": 3, "role": "file chooser", "title": "Open", "frame": [0, 0, 400, 300], "children": [entry]]
                        let showing = treesBeforeTheDialog < 0 && !closed
                        return ["id": 1, "role": "application", "title": "Text Editor", "children": showing ? [dialog] : []] as [String: Any]
                    }()
                case "node": entry
                case "type": { typed += request["text"] as! String; return NSNull() }()
                case "key":
                    {
                        keys.append(request["key"] as! String)
                        if request["key"] as? String == "return" { closed = true }
                        return NSNull()
                    }()
                default: NSNull()
                }
                return try JSONSerialization.data(withJSONObject: ["ok": ok])
            }
        }
        let guest = LateDialog()
        let outcome = try driver(guest).run(try HoboUI.parseAsRoot(["choose", "~/Documents/a.txt"]))
        #expect(outcome.text == "chose ~/Documents/a.txt in the file dialog")
        #expect(guest.treesBeforeTheDialog < 0)
        #expect(guest.typed == "~/Documents/a.txt")
        #expect(guest.keys.last == "return")
    }

    /// The wait is for a dialog, not for an app: one that isn't running fails as itself, at once.
    @Test func chooseDoesntWaitForAFileDialogOfAnAppThatIsntRunning() throws {
        let guest = FakeGuest()
        #expect {
            try driver(guest).run(try HoboUI.parseAsRoot(["choose", "~/Documents/a.txt", "--app", "Gone"]))
        } throws: { error in
            String(describing: error).contains("no running app matches Gone")
        }
        #expect(!guest.ops.contains("tree"))
    }

    @Test func aGoneWaitThatTimesOutNamesWhatIsStillThere() throws {
        #expect {
            try driver(FakeGuest()).run(try HoboUI.parseAsRoot(["wait", "--text", "Save", "--gone", "--timeout", "0.1"]))
        } throws: { error in
            String(describing: error).contains(#"waiting for text "Save" to go; still there: button "Save" [e1] (20,20 160×60)"#)
        }
    }

    @Test func waitTextWithARoleLooksOnlyAtElementsOfThatRole() throws {
        let found = try driver(FakeGuest()).run(try HoboUI.parseAsRoot(["wait", "--text", "Sav", "--role", "Button", "--timeout", "0.1"]))
        #expect(found.text == #"found button "Save" [e1] (20,20 160×60)"#)
        #expect {
            try driver(FakeGuest()).run(try HoboUI.parseAsRoot(["wait", "--text", "Save", "--role", "checkbox", "--timeout", "0.1"]))
        } throws: { error in
            String(describing: error).contains(#"waiting for checkbox "Save""#)
        }
        let gone = try driver(FakeGuest()).run(try HoboUI.parseAsRoot(["wait", "--text", "Save", "--role", "checkbox", "--gone", "--timeout", "0.1"]))
        #expect(gone.text == #"checkbox "Save" is gone"#)
    }

    @Test func snapshotWithARoleListsJustThoseElements() throws {
        let driver = try driver(FakeGuest())
        let listed = try driver.run(try HoboUI.parseAsRoot(["snapshot", "--role", "Checkbox"]))
        #expect(listed.text == """
            app Text Editor (org.gnome.TextEditor) pid 42
            scale 2
            - checkbox "Wrap" [e1] (20,100 160×60) checked
            """)
        // The ref is the one the tree gives the element.
        let tree = try driver.run(try HoboUI.parseAsRoot(["snapshot"]))
        #expect(tree.text.contains(#"- checkbox "Wrap" [e1]"#))
        #expect(try driver.run(try HoboUI.parseAsRoot(["snapshot", "--role", "button", "--root", "e2"])).snapshot?.elements.map(\.name) == ["Save"])
    }

    // `textfield` for `textbox`: a guessed role is told the roles there are.
    @Test func aRoleNothingHasFailsNamingTheRolesThereAre() throws {
        let driver = try driver(FakeGuest())
        #expect {
            try driver.run(try HoboUI.parseAsRoot(["snapshot", "--role", "textfield"]))
        } throws: { error in
            String(describing: error).contains("no textfield element in Text Editor; the roles there are button, checkbox, group, window")
        }
        #expect {
            try driver.run(try HoboUI.parseAsRoot(["click", "--text", "Save", "--role", "textfield"]))
        } throws: { error in
            String(describing: error).contains("no textfield element in Text Editor; the roles there are button, checkbox, group, window")
        }
        #expect {
            try driver.run(try HoboUI.parseAsRoot(["click", "--text", "Wrap", "--role", "button"]))
        } throws: { error in
            String(describing: error).contains(#"no button element in Text Editor shows exactly "Wrap""#)
        }
        // Inside the window, with no call to the guest per element to ask where it is.
        let guest = FakeGuest()
        let scoped = try self.driver(guest)
        _ = try scoped.run(try HoboUI.parseAsRoot(["snapshot"]))
        #expect {
            try scoped.run(try HoboUI.parseAsRoot(["click", "--text", "Save", "--role", "textfield", "--in", "e1"]))
        } throws: { error in
            String(describing: error).contains("no textfield element in e1 in Text Editor; the roles there are button, checkbox, group")
        }
        #expect(!guest.ops.contains("parent"))
    }

    // A context menu's submenu lies beyond the list its row is in, and takes a click all the same;
    // a row scrolled out of the list doesn't.
    @Test func clicksAMenuItemBeyondTheScrollAreaItsMenuWasOpenedIn() throws {
        let guest = TreeGuest([
            "id": 1, "role": "application", "title": "Photos", "children": [
                ["id": 2, "role": "frame", "title": "Library", "frame": [0.0, 0.0, 800.0, 600.0], "children": [
                    ["id": 3, "role": "scroll pane", "title": "List", "frame": [0.0, 0.0, 200.0, 300.0], "children": [
                        ["id": 4, "role": "list item", "title": "Photo", "frame": [0.0, 0.0, 200.0, 20.0], "children": [
                            ["id": 5, "role": "popup menu", "frame": [150.0, 20.0, 110.0, 60.0], "children": [
                                ["id": 6, "role": "menu item", "title": "Move to Project", "frame": [150.0, 45.0, 110.0, 24.0], "children": [
                                    ["id": 7, "role": "popup menu", "frame": [260.0, 40.0, 100.0, 60.0], "children": [
                                        ["id": 8, "role": "menu item", "title": "Named", "frame": [260.0, 45.0, 100.0, 24.0], "children": []],
                                    ]],
                                ]],
                            ]],
                        ]],
                        ["id": 9, "role": "list item", "title": "Below", "frame": [0.0, 400.0, 200.0, 20.0], "children": []],
                    ]],
                ]],
            ],
        ])
        let driver = try driver(guest)
        let outcome = try driver.run(try HoboUI.parseAsRoot(["click", "--text", "Named", "--role", "menuitem"]))
        #expect(outcome.text.hasPrefix(#"clicked menuitem "Named""#))
        let click = try #require(guest.calls.first { $0["op"] as? String == "click" })
        #expect(click["x"] as? Double == 310 && click["y"] as? Double == 57)
        #expect {
            try driver.run(try HoboUI.parseAsRoot(["click", "--text", "Below"]))
        } throws: { error in
            String(describing: error).contains("is scrolled out of view")
        }
    }

    @Test func clickTextInARefLooksOnlyInsideThatElement() throws {
        /// Two windows each with a Save button, answering `parent` from the tree.
        final class TwoSaves: UITransport {
            let tree: [String: Any] = [
                "id": 1, "role": "application", "title": "Text Editor", "children": [
                    ["id": 2, "role": "frame", "title": "Draft", "frame": [0, 0, 400, 300], "children": [
                        ["id": 3, "role": "push button", "title": "Save", "frame": [10, 10, 80, 30], "children": []],
                    ]],
                    ["id": 4, "role": "frame", "title": "Final", "frame": [400, 0, 400, 300], "children": [
                        ["id": 5, "role": "push button", "title": "Save", "frame": [410, 10, 80, 30], "children": []],
                    ]],
                ],
            ]
            var pressed: [Int] = []
            func nodes(_ node: [String: Any], parent: [String: Any]?) -> [(node: [String: Any], parent: [String: Any]?)] {
                [(node, parent)] + (node["children"] as! [[String: Any]]).flatMap { nodes($0, parent: node) }
            }
            func send(_ line: Data) throws -> Data {
                let request = try JSONSerialization.jsonObject(with: line) as! [String: Any]
                let entry = nodes(tree, parent: nil).first { $0.node["id"] as? Int == request["id"] as? Int }
                let ok: Any = switch request["op"] as! String {
                case "hello": ["platform": "linux", "scale": 1.0, "screen": [0, 0, 800, 600]]
                case "apps": ["apps": [["name": "Text Editor", "id": "org.gnome.TextEditor", "pid": 42]], "focused": 42]
                case "tree": tree
                case "node": entry?.node ?? NSNull()
                case "parent": entry?.parent ?? NSNull()
                case "press": { pressed.append(request["id"] as! Int); return NSNull() }()
                default: NSNull()
                }
                return try JSONSerialization.data(withJSONObject: ["ok": ok])
            }
        }
        let guest = TwoSaves()
        let driver = try driver(guest)
        // e1 window Draft, e2 its Save, e3 window Final, e4 its Save.
        _ = try driver.run(try HoboUI.parseAsRoot(["snapshot"]))
        #expect {
            try driver.run(try HoboUI.parseAsRoot(["click", "--text", "Save", "--press"]))
        } throws: { error in
            String(describing: error).contains("click one by its ref, as in click e2, or by its place in this list, as in --index 1, or narrow with --role or --in <ref> (inside that element):\n  1. button \"Save\" [e2]")
        }
        // --index picks one of them, in the order listed.
        let second = try driver.run(try HoboUI.parseAsRoot(["click", "--text", "Save", "--index", "2", "--press"]))
        #expect(second.text.hasPrefix(#"pressed button "Save" [e4]"#))
        #expect {
            try driver.run(try HoboUI.parseAsRoot(["click", "--text", "Save", "--index", "3", "--press"]))
        } throws: { error in
            String(describing: error).contains(#"--index 3, but only 2 elements in Text Editor show "Save""#)
        }
        #expect {
            try driver.run(try HoboUI.parseAsRoot(["click", "--text", "Save", "--in", "e3", "--index", "2", "--press"]))
        } throws: { error in
            String(describing: error).contains(#"--index 2, but only 1 element in e3 in Text Editor shows "Save""#)
        }
        let outcome = try driver.run(try HoboUI.parseAsRoot(["click", "--text", "Save", "--in", "e3", "--press"]))
        #expect(outcome.text.hasPrefix(#"pressed button "Save" [e4]"#))
        #expect(guest.pressed == [5, 5])
        #expect {
            try driver.run(try HoboUI.parseAsRoot(["click", "--text", "Open", "--in", "e3", "--press"]))
        } throws: { error in
            String(describing: error).contains("no element in e3 in Text Editor shows exactly")
        }
        // By role alone: the one element of the role, or a failure listing them.
        #expect {
            try driver.run(try HoboUI.parseAsRoot(["click", "--role", "button", "--press"]))
        } throws: { error in
            String(describing: error).contains("2 button elements in Text Editor; click one by its ref, as in click e2, or by its place in this list, as in --index 1, or narrow with --text or --in <ref>")
        }
        let firstByRole = try driver.run(try HoboUI.parseAsRoot(["click", "--role", "button", "--index", "1", "--press"]))
        #expect(firstByRole.text.hasPrefix(#"pressed button "Save" [e2]"#))
        let byRole = try driver.run(try HoboUI.parseAsRoot(["click", "--role", "button", "--in", "e3", "--press"]))
        #expect(byRole.text.hasPrefix(#"pressed button "Save" [e4]"#))
        #expect {
            try driver.run(try HoboUI.parseAsRoot(["click", "--role", "segment", "--in", "e3"]))
        } throws: { error in
            String(describing: error).contains("no segment element in e3 in Text Editor; the roles there are button")
        }
    }

    /// A key goes to what has the focus, which isn't always what looks as if it would take it.
    @Test func keySaysWhatHadTheFocus() throws {
        let guest = TreeGuest([
            "id": 1, "role": "application", "title": "Photos", "children": [
                // A macOS window says it is focused too: the key's target is the element inside it.
                ["id": 2, "role": "frame", "title": "Library", "focused": true, "frame": [0, 0, 400, 300], "children": [
                    ["id": 3, "role": "text", "title": "Search", "focused": true, "frame": [10, 10, 200, 30], "children": []],
                    ["id": 4, "role": "push button", "title": "Close", "frame": [10, 50, 80, 30], "children": []],
                ]],
            ],
        ])
        let driver = try driver(guest)
        let outcome = try driver.run(try HoboUI.parseAsRoot(["key", "escape"]))
        #expect(outcome.text == #"pressed escape with the focus on textbox "Search" [e1] (10,10 200×30) focused"#)
        #expect(outcome.element?.ref == "e1")
        // The focus was read before the key was sent, which may have moved it.
        let ops = guest.calls.map { $0["op"] as! String }
        #expect(ops.firstIndex(of: "tree")! < ops.firstIndex(of: "key")!)
        // The ref is one the other commands take.
        #expect(try driver.run(try HoboUI.parseAsRoot(["snapshot"])).text.contains(#"textbox "Search" [e1]"#))
    }

    @Test func keySaysOnlyWhatItPressedWhenNothingHasTheFocus() throws {
        let guest = FakeGuest()
        #expect(try driver(guest).run(try HoboUI.parseAsRoot(["key", "ctrl+s"])).text == "pressed ctrl+s")
        #expect(guest.ops.contains("key"))
    }

    @Test func aGuestErrorBecomesTheCommandsFailure() throws {
        final class Refusing: UITransport {
            func send(_ line: Data) throws -> Data {
                let op = (try JSONSerialization.jsonObject(with: line) as! [String: Any])["op"] as! String
                if op == "hello" { return Data(#"{"ok":{"platform":"windows","access":"the desktop isn't up"}}"#.utf8) }
                return Data(#"{"error":"no"}"#.utf8)
            }
        }
        let driver = UIDriver(backend: try RemoteBackend(transport: Refusing()), store: RefStore(directory: URL(filePath: "/tmp/unused")))
        #expect(throws: UIError.self) { try driver.run(try HoboUI.parseAsRoot(["key", "return"])) }
    }

    @Test func aPidOutOfRangeIsLeftOutRatherThanTrapping() throws {
        final class Overflowing: UITransport {
            func send(_ line: Data) throws -> Data {
                let op = (try JSONSerialization.jsonObject(with: line) as! [String: Any])["op"] as! String
                if op == "hello" { return Data(#"{"ok":{"platform":"linux"}}"#.utf8) }
                return Data(#"{"ok":{"apps":[{"name":"Big","pid":4294967296},{"name":"Files","pid":7}],"focused":4294967296}}"#.utf8)
            }
        }
        let backend = try RemoteBackend(transport: Overflowing())
        #expect(try backend.apps().map(\.identity.name) == ["Files"])
        #expect(try backend.frontmostApp() == nil)
    }
}

/// An iOS simulator's tree as the translator gives it (macOS's AX roles), served as a guest
/// backend would serve it, so the driver's iOS rules are tested without a simulator.
final class PhoneGuest: UITransport {
    var calls: [[String: Any]] = []
    let tree: [String: Any] = [
        "id": 1, "role": "AXApplication", "label": "Settings", "frame": [0, 0, 402, 874], "children": [
            ["id": 2, "role": "AXButton", "label": "General", "identifier": "com.apple.settings.general", "frame": [16, 380, 370, 52], "children": []],
        ],
    ]

    func send(_ line: Data) throws -> Data {
        let request = try JSONSerialization.jsonObject(with: line) as! [String: Any]
        calls.append(request)
        let general = (tree["children"] as! [[String: Any]])[0]
        let ok: Any = switch request["op"] as! String {
        case "hello": ["platform": "iOS", "scale": 3.0, "screen": [0, 0, 402, 874]]
        case "apps": ["apps": [["name": "Settings", "id": "com.apple.Preferences", "pid": 7]], "focused": 7]
        case "tree": tree
        case "node", "at": general
        case "parent": request["id"] as? Int == 2 ? tree : NSNull()
        default: NSNull()
        }
        return try JSONSerialization.data(withJSONObject: ["ok": ok])
    }

    var ops: [String] { calls.map { $0["op"] as! String } }
}

@Suite struct TouchScreenTests {
    func driver(_ guest: some UITransport) throws -> UIDriver<RemoteBackend> {
        let directory = FileManager.default.temporaryDirectory.appending(path: "hobo-ui-tests-\(UUID().uuidString)")
        return UIDriver(backend: try RemoteBackend(transport: guest), store: RefStore(directory: directory))
    }

    func run(_ arguments: [String], _ guest: PhoneGuest = PhoneGuest()) throws -> Outcome {
        try driver(guest).run(try HoboUI.parseAsRoot(arguments))
    }

    func failure(_ arguments: [String]) -> String {
        do {
            _ = try run(arguments)
            return "succeeded"
        } catch {
            return String(describing: error)
        }
    }

    /// The translator's roles are macOS's, so a simulator's snapshot reads as a Mac's does.
    @Test func aSnapshotShowsARIARolesInScreenshotPixels() throws {
        #expect(try run(["snapshot"]).text == """
            app Settings (com.apple.Preferences) pid 7
            scale 3
            - button "General" [e1] #com.apple.settings.general (48,1140 1110×156)
            """)
    }

    @Test func aClickIsATapAndHoldIsALongPress() throws {
        let guest = PhoneGuest()
        #expect(try run(["click", "--text", "General"], guest).text == #"tapped button "General" [e1] #com.apple.settings.general (48,1140 1110×156)"#)
        let tap = try #require(guest.calls.first { $0["op"] as? String == "click" })
        #expect(tap["x"] as? Double == 201 && tap["y"] as? Double == 406)
        #expect(try run(["click", "300,600", "--hold", "1.5"]).text == "long-pressed 300,600 for 1.5 s")
    }

    /// What a touch screen has no counterpart for fails saying so, before anything is touched.
    @Test func whatATouchScreenHasNoCounterpartForFails() {
        #expect(failure(["hover", "10,10"]) == "hover isn't available on an iOS simulator: a touch screen has no pointer")
        #expect(failure(["click", "10,10", "--right"]).hasPrefix("click --right isn't available on an iOS simulator"))
        #expect(failure(["click", "10,10", "--double"]).hasPrefix("click --double isn't available on an iOS simulator"))
        #expect(failure(["click", "10,10", "--mods", "cmd"]).hasPrefix("click --mods isn't available on an iOS simulator"))
        #expect(failure(["drag", "10,10", "20,20", "--mods", "shift"]).hasPrefix("drag --mods isn't available on an iOS simulator"))
        #expect(failure(["key", "fn+f1"]).hasPrefix("fn isn't available on an iOS simulator"))
        #expect(failure(["menu", "File"]).hasPrefix("menu isn't available on an iOS simulator"))
        #expect(failure(["choose", "/tmp/a"]).hasPrefix("choose isn't available on an iOS simulator"))
    }

    /// An app behind the one in front has nothing to read, so naming one says how to bring it forward.
    @Test func anAppNotInFrontIsNamedWithHowToBringItForward() {
        #expect(failure(["snapshot", "--app", "Notes"]).contains("Notes isn't the app in front, and only that one can be driven on an iOS simulator; hobo app launch brings it forward"))
    }

    /// An iOS app shows no windows, so waiting for one is waiting for it to be in front.
    @Test func waitingForAnAppIsWaitingForItInFront() throws {
        #expect(try run(["wait", "--app", "com.apple.Preferences", "--timeout", "0.1"]).text == "Settings is in front")
    }

    /// Select All is Cmd-A, as on a Mac.
    @Test func typeReplaceSelectsAllWithCommand() throws {
        let guest = PhoneGuest()
        _ = try run(["type", "--replace", "x"], guest)
        let keys = guest.calls.filter { $0["op"] as? String == "key" }
        #expect(keys.count == 1 && keys[0]["key"] as? String == "a" && keys[0]["mods"] as? [String] == [Modifier.command.rawValue])
    }

    /// rotate, keyboard, button and --hold are a touch screen's alone.
    @Test func touchScreenCommandsRefuseOtherGuests() throws {
        let linux = FakeGuest()
        let driver = try driver(linux)
        for (arguments, message) in [
            (["rotate", "landscape-left"], "rotate is for iOS simulators and Android emulators"),
            (["keyboard", "show"], "keyboard is for iOS simulators and Android emulators"),
            (["button", "home"], "button is for iOS simulators and Android emulators"),
            (["click", "10,10", "--hold", "1"], "click --hold is for iOS simulators and Android emulators"),
        ] {
            #expect { try driver.run(try HoboUI.parseAsRoot(arguments)) } throws: { String(describing: $0) == message }
        }
        #expect(!linux.ops.contains("click"))
    }

    @Test func holdTakesAPositiveNumberOfSeconds() {
        for hold in ["0", "-1", "nan", "inf"] {
            #expect(throws: (any Error).self) { try HoboUI.parseAsRoot(["click", "1,1", "--hold", hold]) }
        }
        #expect(throws: (any Error).self) { try HoboUI.parseAsRoot(["click", "e1", "--hold", "1", "--press"]) }
        #expect(throws: (any Error).self) { try HoboUI.parseAsRoot(["rotate", "sideways"]) }
    }

    @Test func buttonTakesHomeOrLockHeldOrPressedUpToThreeTimes() throws {
        for arguments in [
            ["power"], ["home", "--hold", "0"], ["lock", "--hold", "nan"], ["home", "--count", "0"], ["home", "--count", "4"],
            ["lock", "--hold", "2", "--count", "2"],
        ] {
            #expect(throws: (any Error).self, "\(arguments)") { try HoboUI.parseAsRoot(["button"] + arguments) }
        }
        let pressed = try #require(try HoboUI.parseAsRoot(["button", "home", "--count", "2"]) as? HoboUI.Button)
        #expect(pressed.button == .home && pressed.count == 2 && pressed.hold == nil)
    }
}

/// An Android emulator's helper as the driver sees it, whose keyboard has keys for ASCII alone.
final class AndroidGuest: UITransport, UIDeviceControls {
    var calls: [[String: Any]] = []
    var turned: [HoboUI.Orientation] = []
    var keyboard: [Bool] = []
    let tree: [String: Any] = [
        "id": 1, "role": "application", "label": "Settings", "frame": [0, 0, 1080, 2424], "children": [
            ["id": 2, "role": "window", "label": "Settings", "frame": [0, 0, 1080, 2424], "children": [
                ["id": 3, "role": "android.widget.EditText", "label": "Search", "identifier": "search", "frame": [40, 200, 1000, 100], "children": []],
            ]],
        ],
    ]

    func send(_ line: Data) throws -> Data {
        let request = try JSONSerialization.jsonObject(with: line) as! [String: Any]
        calls.append(request)
        let window = (tree["children"] as! [[String: Any]])[0]
        let field = (window["children"] as! [[String: Any]])[0]
        let ok: Any = switch request["op"] as! String {
        case "hello": ["platform": "android", "scale": 1.0, "screen": [0, 0, 1080, 2424]]
        case "apps": ["apps": [["name": "Settings", "id": "com.android.settings", "pid": 7]], "focused": 7]
        case "tree": tree
        case "node", "at": field
        case "can_type": (request["text"] as! String).allSatisfy(\.isASCII)
        default: NSNull()
        }
        return try JSONSerialization.data(withJSONObject: ["ok": ok])
    }

    func rotate(to orientation: HoboUI.Orientation) { turned.append(orientation) }
    func showKeyboard(_ shown: Bool) { keyboard.append(shown) }
    func calls(_ op: String) -> [[String: Any]] { calls.filter { $0["op"] as? String == op } }
}

@Suite struct AndroidTouchTests {
    @discardableResult
    func run(_ arguments: [String], _ guest: AndroidGuest = AndroidGuest()) throws -> String {
        let directory = FileManager.default.temporaryDirectory.appending(path: "hobo-ui-tests-\(UUID().uuidString)")
        let driver = UIDriver(backend: try RemoteBackend(transport: guest, device: guest), store: RefStore(directory: directory))
        return try driver.run(try HoboUI.parseAsRoot(arguments)).text
    }

    func failure(_ arguments: [String]) -> String {
        do {
            return "succeeded: " + (try run(arguments))
        } catch {
            return String(describing: error)
        }
    }

    @Test func itIsTouchedTurnedAndPressed() throws {
        let guest = AndroidGuest()
        #expect(try run(["click", "300,600"], guest) == "tapped 300,600")
        #expect(try run(["click", "300,600", "--hold", "1.5"], guest) == "long-pressed 300,600 for 1.5 s")
        #expect(guest.calls("touch").first?["seconds"] as? Double == 1.5)
        #expect(try run(["rotate", "landscape-left"], guest) == "turned to landscape-left" && guest.turned == [.landscapeLeft])
        try run(["keyboard", "hide"], guest)
        #expect(guest.keyboard == [false])
        #expect(try run(["button", "back", "--count", "2"], guest) == "pressed back twice")
        let press = try #require(guest.calls("button").first)
        #expect(press["button"] as? String == "back" && press["count"] as? Int == 2)
    }

    /// Text goes as keys where every character has one, and whole through the clipboard if not.
    @Test func whatHasNoKeysIsPasted() throws {
        let keys = AndroidGuest()
        try run(["type", "wifi"], keys)
        #expect(keys.calls("paste").isEmpty && !keys.calls("type").isEmpty)
        // Each character is asked about once.
        #expect(keys.calls("can_type").count == 3)
        let pasted = AndroidGuest()
        #expect(try run(["type", "a 東京"], pasted).contains("by pasting it"))
        #expect(pasted.calls("paste").first?["text"] as? String == "a 東京" && pasted.calls("type").isEmpty)
    }

    /// Select All is Ctrl-A on Android, where a simulator's is Cmd-A.
    @Test func typeReplaceSelectsAllWithControl() throws {
        let guest = AndroidGuest()
        try run(["type", "--replace", "x"], guest)
        #expect(guest.calls("key").first?["mods"] as? [String] == [Modifier.control.rawValue])
    }

    @Test func errorsNameAnEmulatorAndNotASimulator() {
        #expect(failure(["hover", "10,10"]) == "hover isn't available on an Android emulator: a touch screen has no pointer")
        #expect(failure(["menu", "File"]).hasPrefix("menu isn't available on an Android emulator"))
        #expect(failure(["choose", "/tmp/a"]).hasPrefix("choose isn't available on an Android emulator"))
        #expect(failure(["snapshot", "--app", "Clock"]).contains("can be driven on an Android emulator; hobo app launch brings it forward"))
    }

    @Test func aSimulatorHasNoBackButton() throws {
        let backend = try RemoteBackend(transport: PhoneGuest())
        let driver = UIDriver(backend: backend, store: RefStore(directory: URL(filePath: "/tmp/unused")))
        for button in ["back", "recents"] {
            #expect { try driver.run(try HoboUI.parseAsRoot(["button", button])) } throws: {
                String(describing: $0) == "button \(button) is for Android emulators: an iOS device has no such button"
            }
        }
    }
}

@Suite struct HIDKeysTests {
    /// Every key `key` takes reaches a simulator.
    @Test func everyKeyNameHasAUsage() {
        let missing = KeySpec.names.filter { HIDKeys.usage(ofKey: $0) == nil }
        #expect(missing.isEmpty, "\(missing.sorted())")
        #expect(HIDKeys.usage(ofKey: "a") == 4 && HIDKeys.usage(ofKey: "0") == 39 && HIDKeys.usage(ofKey: "escape") == 41)
        #expect(HIDKeys.usage(ofKey: "f12") == 69 && HIDKeys.usage(ofKey: "up") == 82)
        #expect(HIDKeys.usage(of: .command) == 227 && HIDKeys.usage(of: .function) == nil)
    }

    /// Everything printable on a US keyboard types, with Shift where it takes it, and accents with
    /// Option's dead keys; CJK and emoji don't.
    @Test func aUSKeyboardTypesPrintableASCIIAndAccents() {
        let ascii = (32...126).map { Character(UnicodeScalar(UInt8($0))) }
        #expect(ascii.allSatisfy { HIDKeys.strokes(for: $0) != nil })
        #expect(HIDKeys.strokes(for: "A") == [HIDKeys.Stroke(4, shift: true)])
        #expect(HIDKeys.strokes(for: "?") == [HIDKeys.Stroke(56, shift: true)])
        #expect(HIDKeys.strokes(for: "\n") == [HIDKeys.Stroke(40)])
        #expect(HIDKeys.strokes(for: "é") == [HIDKeys.Stroke(8, option: true), HIDKeys.Stroke(8)])
        #expect(HIDKeys.strokes(for: "Ü") == [HIDKeys.Stroke(24, option: true), HIDKeys.Stroke(24, shift: true)])
        #expect(HIDKeys.strokes(for: "€") == [HIDKeys.Stroke(31, shift: true, option: true)])
        // A decomposed é (e and a combining acute) is the same character.
        #expect(HIDKeys.strokes(for: Character("e\u{301}")) == HIDKeys.strokes(for: "é"))
        for other: Character in ["日", "😀", "ł", "ő"] { #expect(HIDKeys.strokes(for: other) == nil) }
    }
}

@Suite struct TypingTests {
    @Test func namesWhatHadNoKeysWhenItPasted() {
        typealias Driver = UIDriver<RemoteBackend>
        #expect(Driver.pastedNote("") == "")
        #expect(Driver.pastedNote("日") == #" by pasting it, as "日" has no keys"#)
        #expect(Driver.pastedNote("日本日") == #" by pasting it, as "日", "本" have no keys"#)
        #expect(Driver.pastedNote("abcdefg") == #" by pasting it, as "a", "b", "c", "d", "e" and 2 more have no keys"#)
    }
}
