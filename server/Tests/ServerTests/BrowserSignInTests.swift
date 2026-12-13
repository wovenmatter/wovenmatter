import Testing
import WovenProtocol

@Test func browserProfilesConvergeAfterSavingCookies() {
  let old = BrowserCookie(name: "sid", value: "old", domain: "example.test", path: "/", secure: true, httpOnly: true)
  var fresh = old
  fresh.value = "new"
  let key = old.key
  func updates(_ previous: BrowserCookie?, _ held: BrowserCookie?, _ observed: [BrowserCookie]?) ->
    (setting: [BrowserCookie], removing: [BrowserCookie.Key]) {
    BrowserSignIns.updates(previous: previous.map { [key: $0] } ?? [:], held: held.map { [key: $0] } ?? [:],
                           submitted: [key], observed: observed)
  }
  // A rotation must reach idle profiles without overwriting a later rotation
  // in the originating page while its save was in flight.
  #expect(updates(old, fresh, [fresh]).setting.isEmpty)
  #expect(updates(old, fresh, [old]).setting == [fresh])
  #expect(updates(old, fresh, nil).setting == [fresh])
  #expect(updates(nil, fresh, []).setting == [fresh])
  #expect(updates(old, nil, [old]).removing == [key])
  #expect(updates(old, nil, []).removing.isEmpty)
  // Rejected edits must also converge, even if the agreement did not change.
  #expect(updates(old, old, [fresh]).setting == [old])
  #expect(updates(old, old, []).setting == [old])
  #expect(updates(nil, nil, [fresh]).removing == [key])
}
