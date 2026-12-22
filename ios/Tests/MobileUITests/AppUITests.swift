import XCTest

/// A saved App on the device, in its own page: it runs what an App may, asks
/// the person, hands them a file, and keeps what it saved.
@MainActor
final class AppUITests: XCTestCase {
    private static let html = """
    <button id="ask">Ask</button> <button id="name">Name</button> <button id="save">Save score</button>
    <a id="file" download="scores.csv">Export</a>
    <p id="able">checking</p><p id="answer">no answer</p><p id="score">score none</p>
    <script>
    const show = (id, text) => { document.getElementById(id).textContent = text; };
    const run = async check => { try { return await check(); } catch { return false; } };
    const works = {
      eval: () => eval('1 + 1') === 2,
      wasm: async () => !!await WebAssembly.compile(new Uint8Array([0, 97, 115, 109, 1, 0, 0, 0])),
      worker: () => new Promise(done => {
        const worker = new Worker(URL.createObjectURL(new Blob(["postMessage('up')"], {type: 'text/javascript'})));
        worker.onmessage = () => done(true); worker.onerror = () => done(false); setTimeout(() => done(false), 5000);
      }),
      // Refused by the page's policy, not by a host that does not answer.
      offline: () => new Promise(done => {
        addEventListener('securitypolicyviolation', event => done(event.effectiveDirective === 'connect-src'), {once: true});
        fetch('https://woven-app-test.invalid').catch(() => {}); setTimeout(() => done(false), 5000);
      }),
      noPeers: () => typeof RTCPeerConnection === 'undefined',
    };
    (async () => {
      const able = [];
      for (const [name, check] of Object.entries(works)) if (await run(check)) able.push(name);
      show('able', 'able ' + able.join(' '));
    })();
    document.getElementById('file').href = URL.createObjectURL(new Blob(['name,score'], {type: 'text/csv'}));
    document.getElementById('ask').onclick = () => show('answer', 'answer ' + confirm('Start again?'));
    document.getElementById('name').onclick = () => show('answer', 'name ' + prompt('Your name?', ''));
    document.getElementById('save').onclick = async () => { await wovenArtifact.set('score', 7); show('score', 'score 7 kept'); };
    const score = wovenArtifact.get('score', null);
    if (score !== null) show('score', 'score ' + score + ' loaded');
    </script>
    """

    func testAnAppRunsAsksSavesAFileAndKeepsItsState() {
        let app = XCUIApplication()
        app.launchEnvironment["WOVENMATTER_SHOW_APP"] = "<!-- \(UUID().uuidString) -->" + Self.html
        app.launch()
        let page = app.webViews.firstMatch
        func shows(_ text: String) -> Bool { page.staticTexts[text].waitForExistence(timeout: 15) }
        XCTAssertTrue(shows("able eval wasm worker offline noPeers"))

        // Its dialogs are the person's to answer.
        let dialog = app.alerts["This App says"]
        page.buttons["Ask"].tap()
        XCTAssertTrue(dialog.waitForExistence(timeout: 5))
        XCTAssertTrue(dialog.staticTexts["Start again?"].exists)
        dialog.buttons["OK"].tap()
        XCTAssertTrue(shows("answer true"))
        page.buttons["Name"].tap()
        XCTAssertTrue(dialog.waitForExistence(timeout: 5))
        dialog.textFields.firstMatch.typeText("Ada")
        // Typing here hides the keyboard, and the next touch brings it back and moves the dialog: not the touch on OK.
        dialog.staticTexts["Your name?"].tap()
        dialog.buttons["OK"].tap()
        XCTAssertTrue(shows("name Ada"))

        // A file it made goes to the share sheet, and the page stays.
        page.links["Export"].tap()
        let sheet = app.otherElements["ActivityListView"]
        XCTAssertTrue(sheet.waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'scores'")).firstMatch.waitForExistence(timeout: 10))
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.2)).tap()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        XCTAssertTrue(shows("name Ada"))

        // A page that asks again can be told to stop, and is then not heard.
        page.buttons["Ask"].tap()
        XCTAssertTrue(dialog.waitForExistence(timeout: 5))
        dialog.buttons["Don’t show more from this App"].tap()
        XCTAssertTrue(shows("answer false"))
        page.buttons["Name"].tap()
        XCTAssertTrue(shows("name null"))
        XCTAssertFalse(dialog.exists)

        // What it saved is there when it is opened again.
        page.buttons["Save score"].tap()
        XCTAssertTrue(shows("score 7 kept"))
        app.terminate()
        app.launch()
        XCTAssertTrue(shows("score 7 loaded"))
    }
}
