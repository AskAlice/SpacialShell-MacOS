import AppKit
import Foundation
import Testing
@testable import SpacialShellPlatform
import SpacialShellKit
import SpacialShellProtocol

@Suite struct PlatformLifecycleBugfixTests {
    @Test func flStudioRejectsHighPopupMenuWindowLevelsWhileKeepingPluginWindows() {
        let window = Json.newOrDieRecursive([
            "AXRole": "AXWindow", "AXSubrole": "AXUnknown",
            "AXTitle": "", "AXFocused": false, "AXMain": false,
            "Aero.axWindowId": 1,
        ]).asDictOrDie
        let app = Json.newOrDieRecursive(["Aero.axWindowId": 0]).asDictOrDie

        #expect(WindowClassifier.kind(axWindow: window, axApp: app, bundleID: "com.image-line.flstudio",
                                      activationPolicy: .regular, windowLevel: .normalWindow) == .float)
        #expect(WindowClassifier.kind(axWindow: window, axApp: app, bundleID: "com.image-line.flstudio",
                                      activationPolicy: .regular, windowLevel: .alwaysOnTopWindow) == .float)
        #expect(WindowClassifier.kind(axWindow: window, axApp: app, bundleID: "com.image-line.flstudio",
                                      activationPolicy: .regular, windowLevel: .unknown(windowLevel: 101)) == .ignore)
    }

    private final class MockAX: AxUiElementMock {
        let role: String?
        let subrole: String?
        let children: [AxUiElementMock]
        init(role: String? = nil, subrole: String? = nil, children: [AxUiElementMock] = []) {
            self.role = role; self.subrole = subrole; self.children = children
        }
        func get<Attr: ReadableAttr>(_ attr: Attr) -> Attr.T? {
            switch attr.key {
                case kAXRoleAttribute: role as? Attr.T
                case kAXSubroleAttribute: subrole as? Attr.T
                case kAXChildrenAttribute: children as? Attr.T
                default: nil
            }
        }
        func windowIdentity() -> WindowID? { nil }
    }

    @Test func backgroundNativeTabLeadersMapsSiblingsToLowestIdRepresentative() {
        let shared = CGRect(x: 100, y: 100, width: 800, height: 600)
        let tab1 = SpacialShellProtocol.WindowRef(id: 5, pid: 42)
        let tab2 = SpacialShellProtocol.WindowRef(id: 9, pid: 42)
        let tab1Mock = MockAX(role: kAXWindowRole)
        let tab2Mock = MockAX(role: kAXWindowRole, children: [
            MockAX(role: kAXTabGroupRole, children: [
                MockAX(role: "AXRadioButton", subrole: "AXTabButton"),
                MockAX(role: "AXRadioButton", subrole: "AXTabButton"),
            ]),
        ])

        let leaders = WindowClassifier.backgroundNativeTabLeaders([
            (ref: tab1, frame: shared, ax: tab1Mock),
            (ref: tab2, frame: shared, ax: tab2Mock),
        ])
        #expect(leaders == [tab2: tab1])
    }
}
