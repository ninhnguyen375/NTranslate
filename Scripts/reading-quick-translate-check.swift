import AppKit

@main
struct ReadingQuickTranslateCheck {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let bar = ReadingSelectionBar()
        let panel = Mirror(reflecting: bar).children.first { $0.label == "panel" }!.value as! NSPanel
        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(descendants)
        }
        let views = descendants(panel.contentView!)
        let quick = views.compactMap { $0 as? NSButton }.first { $0.toolTip == "Quick Translate" }!
        let result = views.compactMap { $0 as? NSTextField }.first!
        var completions: [@MainActor (String) -> Void] = []
        bar.onQuickTranslate = { text, done in
            assert(text == bar.text)
            completions.append(done)
        }
        let rect = NSRect(x: 100, y: 100, width: 40, height: 20)
        bar.show(text: "headcount", over: rect, in: nil)
        quick.performClick(nil)
        assert(result.stringValue == "Translating...")
        completions[0]("tổng số nhân sự")
        assert(result.stringValue == "tổng số nhân sự" && !result.isHidden)
        quick.performClick(nil)
        bar.show(text: "document", over: rect, in: nil)
        completions[1]("stale result")
        assert(result.isHidden && result.stringValue.isEmpty)
        quick.performClick(nil)
        bar.hide()
        completions[2]("late result")
        assert(result.isHidden && result.stringValue.isEmpty)
        print("reading-quick-translate: passed")
    }
}
