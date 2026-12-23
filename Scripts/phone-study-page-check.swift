// Self-check for PhoneStudyPage dialogue topic/tier filtering and pull-to-refresh wiring.
import Foundation

@MainActor
func run() {
    let html = PhoneStudyPage.html
    assert(html.contains("@media (orientation:landscape) and (hover:none) and (pointer:coarse) {"), "portrait guard must cover phones and iPads regardless of screen width")
    assert(html.contains("body > :not(#portrait-guard) { visibility:hidden !important; }"), "landscape content must not remain interactive")
    assert(html.contains("id=\"portrait-guard\" role=\"status\""), "portrait guard must expose an accessible prompt")
    assert(html.contains("Rotate your phone to portrait to continue."))
    assert(html.contains("await swr('/api/passages', renderDialogues);\n  scrollTo(0, 0);"), "returning to passages must scroll to the top after rendering")
    assert(html.contains(#"id="ptr""#), "missing pull-to-refresh indicator")
    assert(html.contains("Release to refresh"), "missing pull-to-refresh release prompt")
    assert(html.contains("cache.clear()"), "pull-to-refresh must clear client cache")
    assert(html.contains("dialogueGroup") && html.contains("dialogueTier"), "missing topic or tier storage keys")
    assert(html.contains(#"id="group""#) && html.contains(#"id="tier""#), "missing topic or tier filter pill bars")
    assert(html.contains("All Topics") && html.contains("All Tiers"), "missing All Topics / All Tiers labels")
    assert(!html.contains("\u{2014}") && !html.contains("\u{2013}"), "must not contain em/en dashes")
    assert(html.contains("@media (max-width:600px)"), "compact sizing must only affect phones")
    assert(html.contains("--nav-clearance:72px"), "phone action bar must leave breathing room above navigation")
    assert(html.contains("row-gap:4px; column-gap:6px; padding-block:4px"), "phone grades must keep a compact nonzero spacing rhythm")
    assert(html.contains("var(--nav-clearance, 84px)"), "content padding must follow responsive navigation clearance")
    assert(html.contains("inset:6px 0; border-radius:9px"), "auto-grade overrides need a short rounded background without shrinking width")
    assert(html.contains(".suggest { box-shadow:none; }"), "compact suggested grade must not have a thick outer ring")
    let start = html.range(of: "let grading = false, gradeUncertain = false;")!.lowerBound
    let end = html.range(of: "$('grades').onclick", range: start..<html.endIndex)!.lowerBound
    let script = String(html[start..<end])
    let harness = #"""
    const assert = require('node:assert/strict');
    let state, pending, paints = 0;
    const renderCard = () => { paints++; };
    const scrollTo = () => {};
    const post = () => new Promise((resolve, reject) => { pending = {resolve, reject}; });
    const toast = () => {};
    const location = {reload() {}};
    const saved = {}, store = {get: k => saved[k] ?? null, set: (k, v) => { saved[k] = v; }};
    """# + script + #"""
    (async () => {
      state = {cards:[{id:'a'}, {id:'b', question:{kind:'cloze'}}], index:0, done:0, graded:{}, practice:false};
      const save = gradeCard(2);
      assert.equal(state.index, 1, 'next card must render before save resolves');
      assert.equal(paints, 1);
      pending.resolve(); await save;
      assert.equal(state.done, 1);
      const fail = gradeCard(0);
      pending.reject(new Error('connection lost')); await fail;
      assert.equal(state.index, 1, 'failed save must restore the card');
      assert.deepEqual(state.graded, {a:2});
      assert.equal(gradeUncertain, true, 'ambiguous save must block duplicate grading');
      await gradeCard(2);
      assert.equal(state.index, 1);
      gradeUncertain = false;
      state = {cards:[{id:'last'}], index:0, done:0, graded:{}, practice:true};
      await gradeCard(0);
      assert.equal(state.cards.length, 2);
      assert.equal(state.index, 1, 'Again must keep the final card for relearning');
      assert.deepEqual(leastRecentlySeen([{id:'last'}, {id:'x', seen:5}, {id:'new'}]).map(c => c.id), ['new', 'x', 'last'],
        'Review All must continue with cards unseen for longest');
      assert.equal(seenAt().b, undefined, 'a failed save must not count as seen');
      console.log('grade transition: ok');
    })().catch(error => { console.error(error); process.exit(1); });
    """#
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["node", "-e", harness]
    try! process.run()
    process.waitUntilExit()
    assert(process.terminationStatus == 0, "grade transition regression check failed")
    let audioStart = html.range(of: "let passageAudio = new Map();")!.lowerBound
    let audioEnd = html.range(of: "let playSeq = 0;", range: audioStart..<html.endIndex)!.lowerBound
    let audioHarness = #"""
    const assert = require('node:assert/strict');
    let requests = 0, inflight = 0, peak = 0, fail = false;
    const URL = {createObjectURL: () => 'blob:audio'};
    const api = async () => {
      requests++; inflight++; peak = Math.max(peak, inflight);
      await new Promise(resolve => setTimeout(resolve, 2)); inflight--;
      return {ok:!fail, blob:async () => ({size:10})};
    };
    """# + String(html[audioStart..<audioEnd]) + #"""
    (async () => {
      const turns = [{source:'one'}, {source:'two'}, {source:'one'}, {source:'three'}];
      let status;
      await prefetchPassageAudio(turns, () => true, (...args) => status = args);
      assert.deepEqual(status, [3, 3, 0]);
      assert.equal(requests, 3, 'duplicate text must share audio');
      assert.equal(peak, 2, 'downloads must be bounded');
      await prefetchPassageAudio(turns, () => true, () => {});
      assert.equal(requests, 3, 'ready audio must be reused');
      passageAudio = new Map(); fail = true;
      await prefetchPassageAudio([{source:'retry'}], () => true, (...args) => status = args);
      assert.deepEqual(status, [0, 1, 1]);
      fail = false;
      await prefetchPassageAudio([{source:'retry'}], () => true, (...args) => status = args);
      assert.deepEqual(status, [1, 1, 0]);
      const before = requests;
      await prefetchPassageAudio(turns, () => false, () => {});
      assert.equal(requests, before, 'closed dialogue must not start downloads');
      const pending = fetchPassageAudio('closed'); passageAudio = new Map();
      await assert.rejects(pending, /Dialogue closed/);
      console.log('dialogue audio prefetch: ok');
    })().catch(error => {console.error(error); process.exit(1);});
    """#
    let audioProcess = Process()
    audioProcess.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    audioProcess.arguments = ["node", "-e", audioHarness]
    try! audioProcess.run()
    audioProcess.waitUntilExit()
    assert(audioProcess.terminationStatus == 0, "dialogue audio regression check failed")
    assert(html.contains("role=\"status\"") && html.contains("prefers-reduced-motion"))
    assert(html.contains("Retry Audio") && html.contains("Opening dialogue"))
    assert(html.contains("margin:0 -16px -64px"), "compact toolbar must not change content height")
    assert(!html.contains("mini hidden"), "compact toolbar must stay in layout")
    let toolbarStart = html.range(of: "  db.onscroll = () => {")!.lowerBound
    let toolbarEnd = html.range(of: "\n  };", range: toolbarStart..<html.endIndex)!.upperBound
    let toolbarHarness = #"""
    const assert = require('node:assert/strict');
    let top = 31, shown = false;
    const mini = {classList:{contains:() => shown, toggle:(_, value) => {shown = value;}}, setAttribute() {}};
    const out = {getBoundingClientRect:() => ({top})};
    const $ = id => id === 'mini' ? mini : out;
    const tr = {result:{}};
    const db = {getBoundingClientRect:() => ({top:0})};
    """# + String(html[toolbarStart..<toolbarEnd]) + #"""
    db.onscroll(); assert(shown); assert.equal(mini.inert, false);
    for (top of [33, 39, 31, 47]) {db.onscroll(); assert(shown, 'threshold jitter must not hide toolbar');}
    top = 49; db.onscroll(); assert(!shown); assert(mini.inert);
    top = 40; db.onscroll(); assert(!shown);
    top = 30; db.onscroll(); assert(shown);
    tr.result = null; db.onscroll(); assert(!shown);
    console.log('compact toolbar stability: ok');
    """#
    let toolbarProcess = Process()
    toolbarProcess.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    toolbarProcess.arguments = ["node", "-e", toolbarHarness]
    try! toolbarProcess.run()
    toolbarProcess.waitUntilExit()
    assert(toolbarProcess.terminationStatus == 0, "compact toolbar regression check failed")
    assert(!html.contains("animation:pop"), "controls must not replay entrance animations on refresh")
    let dockStart = html.range(of: "function setDock(html) {")!.lowerBound
    let dockEnd = html.range(of: "\n// Keeps the end", range: dockStart..<html.endIndex)!.lowerBound
    let dockHarness = #"""
    const assert = require('node:assert/strict');
    let writes = 0, padding = 0;
    const dock = {set innerHTML(value) {writes++;}, classList:{toggle() {}}};
    const $ = () => dock;
    const pad = () => {padding++;};
    """# + String(html[dockStart..<dockEnd]) + #"""
    setDock('Review All'); setDock('Review All');
    assert.equal(writes, 1, 'unchanged controls must retain their DOM nodes');
    setDock('Start Review'); assert.equal(writes, 2);
    setDock(''); setDock(''); assert.equal(writes, 3);
    assert.equal(padding, 5, 'layout padding must still refresh');
    console.log('stable dock rendering: ok');
    """#
    let dockProcess = Process()
    dockProcess.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    dockProcess.arguments = ["node", "-e", dockHarness]
    try! dockProcess.run()
    dockProcess.waitUntilExit()
    assert(dockProcess.terminationStatus == 0, "stable dock regression check failed")
    print("phone-study-page-check: ok")
}

@main
enum PhoneStudyPageCheck {
    static func main() {
        MainActor.assumeIsolated { run() }
    }
}
