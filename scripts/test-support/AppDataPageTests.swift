import Foundation
import JavaScriptCore

/// The page's `wovenData`, run against a stand-in host whose replies and
/// timers the checks below control.
@main struct AppDataPageTests {
  static let checks = #"""
    const sent = [], timers = [], heard = [];
    globalThis.window = globalThis;
    globalThis.performance = {now: () => 0};
    globalThis.document = {hidden: false, addEventListener: (name, listener) => { document.changed = listener; }};
    globalThis.setTimeout = (run, wait, ...given) => { timers.push({run: () => run(...given), wait}); return timers.length; };
    globalThis.clearTimeout = id => { if (id) timers[id - 1] = null; };
    window.webkit = {messageHandlers: {wovenAppData: {postMessage: body => new Promise(resolve => sent.push({body, resolve}))}}};
    window.__wovenArtifactConfiguration = {token: 'page'};
    const settle = async () => { for (let turn = 0; turn < 20; turn++) await null; };
    const answer = async reply => { sent.shift().resolve(reply); await settle(); };
    const due = () => timers.filter(Boolean);
    const fire = async () => { const next = due(); timers.fill(null); for (const timer of next) timer.run(); await settle(); };
    const expect = (what, value, wanted) => {
      if (JSON.stringify(value) !== JSON.stringify(wanted)) throw new Error(`${what}: ${JSON.stringify(value)}, not ${JSON.stringify(wanted)}`);
    };
    """#

  static let run = #"""
    (async () => {
      const stop = wovenData.watch({view: 'posts'}, (data, status) => heard.push([data, status.live, status.error]));
      await settle();
      expect('first request', sent[0].body, {token: 'page', action: 'watch', request: '{"view":"posts"}', known: null});

      // Opened with what it last showed, it asks again at once for what is there now.
      await answer({answer: '[1]', digest: 'a', at: 1, kept: 'opening'});
      expect('kept data', heard.pop(), [[1], false, null]);
      expect('asks at once', due().map(timer => timer.wait), [0]);
      await fire();
      expect('says what it has', sent[0].body.known, 'a');
      await answer({digest: 'a', at: 2});
      expect('now live', heard.pop(), [[1], true, null]);

      // The same answer is silent, and a new one is not.
      expect('asks in two seconds', due().map(timer => timer.wait), [2000]);
      await fire(); await answer({digest: 'a', at: 3});
      expect('unchanged', heard.length, 0);
      await fire(); await answer({answer: '[1,2]', digest: 'b', at: 4});
      expect('changed', heard.pop(), [[1, 2], true, null]);

      // A save made while an answer is on its way: that answer is skipped for the one after it.
      await fire();
      const saved = wovenData.ask({save: 3});
      await settle();
      expect('save', sent[1].body, {token: 'page', action: 'ask', request: '{"save":3}', known: null});
      sent.splice(1, 1)[0].resolve({answer: '{"ok":true}', digest: 'x', at: 5});
      expect('saved', await saved, {ok: true});
      await settle();
      await answer({answer: '[0]', digest: 'c', at: 5});
      expect('older answer', heard.length, 0);
      await answer({answer: '[1,2,3]', digest: 'd', at: 6});
      expect('after the save', heard.pop(), [[1, 2, 3], true, null]);

      // Out of reach: the data stays, with why, and a save fails.
      await fire(); await answer({digest: 'd', at: 6, kept: 'unreachable', error: 'Studio is offline.'});
      expect('offline', heard.pop(), [[1, 2, 3], false, 'Studio is offline.']);
      const lost = wovenData.ask({save: 4}).then(() => 'saved', error => error.message);
      await settle();
      sent.shift().resolve({error: 'Studio is offline.'});
      expect('lost save', await lost, 'Studio is offline.');
      await settle();
      await answer({error: 'no such table'});
      expect('script failure', heard.pop(), [[1, 2, 3], false, 'no such table']);

      // Nothing is asked for out of sight, and it asks at once when seen again.
      await fire();
      document.hidden = true;
      await answer({digest: 'd', at: 7});
      expect('hidden', due().length, 0);
      document.hidden = false; document.changed(); await settle();
      expect('seen again', sent.length, 1);
      await answer({digest: 'd', at: 8});

      stop();
      await settle();
      expect('stopped', [sent.shift().body.action, sent.length, due().length], ['stop', 0, 0]);
      return 'ok';
    })().then(value => { globalThis.outcome = value; }, error => { globalThis.outcome = String(error); });
    """#

  static func main() {
    let context = JSContext()!
    context.exceptionHandler = { _, error in
      print("App data page: \(error?.toString() ?? "")")
      exit(1)
    }
    for script in [checks, AppDataJavaScript.bootstrap, run] { context.evaluateScript(script) }
    let outcome = context.objectForKeyedSubscript("outcome")?.toString() ?? ""
    guard outcome == "ok" else {
      print("App data page: \(outcome)")
      exit(1)
    }
    print("App data page checks passed.")
  }
}
