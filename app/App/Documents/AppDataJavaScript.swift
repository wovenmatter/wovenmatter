import Foundation

/// `window.wovenData`: what an App reads and saves its linked data with. Each
/// request goes to the native host, which can send it only to the script this
/// App is linked to; the page itself still reaches no file or network.
public enum AppDataJavaScript {
    public static let bootstrap = #"""
    (() => {
      'use strict';
      const config = window.__wovenArtifactConfiguration;
      if (!config || window.wovenData) return;
      const watches = new Set();
      const encode = request => {
        const text = JSON.stringify(request === undefined ? null : request);
        if (text === undefined) throw new Error('A request must be JSON.');
        return text;
      };
      const send = async (action, request, known = null) =>
        await window.webkit.messageHandlers.wovenAppData.postMessage({token: config.token, action, request, known});
      // The host's own copy is kept as text, so what an App does to one answer never reaches the next.
      const deliver = (watch, status) => {
        const shown = JSON.stringify([watch.digest, status.live, status.error]);
        if (shown === watch.shown) return;
        watch.shown = shown;
        try { watch.callback(watch.answer === null ? null : JSON.parse(watch.answer), status); }
        catch (error) { setTimeout(() => { throw error; }); }
      };
      const run = async watch => {
        clearTimeout(watch.timer);
        if (watch.stopped) return;
        // An answer already on its way may be from before what was just saved.
        if (watch.running) { watch.again = true; return; }
        watch.running = true;
        watch.again = false;
        const began = performance.now();
        let wait = 3000, status;
        try {
          const reply = await send('watch', watch.request, watch.digest);
          if (reply.error && !reply.digest) {
            status = {live: false, at: watch.at, error: reply.error};
          } else {
            if (typeof reply.answer === 'string') watch.answer = reply.answer;
            watch.digest = reply.digest;
            watch.at = new Date(reply.at);
            status = {live: !reply.kept, at: watch.at, error: reply.error || null};
            // A slow request is asked again less often, so it never takes much of the machine.
            if (reply.kept === 'opening') wait = 0;
            else if (!reply.kept) wait = Math.min(Math.max(2000, 10 * (performance.now() - began)), 60000);
          }
        } catch (error) { status = {live: false, at: watch.at, error: String(error && error.message || error)}; }
        watch.running = false;
        if (watch.stopped) return;
        if (watch.again) { run(watch); return; }
        deliver(watch, status);
        // Nothing is asked for while the App is out of sight.
        if (!document.hidden && !watch.stopped) watch.timer = setTimeout(run, wait, watch);
      };
      const refresh = () => { for (const watch of watches) run(watch); };
      document.addEventListener('visibilitychange', () => { if (!document.hidden) refresh(); });
      Object.defineProperty(window, 'wovenData', {value: Object.freeze({
        watch: (request, callback) => {
          if (typeof callback !== 'function') throw new Error('Give wovenData.watch a function to call with the data.');
          const watch = {request: encode(request), callback, answer: null, digest: null, at: null, shown: null,
                         running: false, again: false, stopped: false, timer: 0};
          watches.add(watch);
          run(watch);
          return () => {
            if (watch.stopped) return;
            watch.stopped = true;
            clearTimeout(watch.timer);
            watches.delete(watch);
            if (!Array.from(watches).some(other => other.request === watch.request)) send('stop', watch.request).catch(() => {});
          };
        },
        ask: async request => {
          const reply = await send('ask', encode(request));
          refresh();
          if (reply.error) throw new Error(reply.error);
          return JSON.parse(reply.answer);
        }
      }), writable: false, configurable: false});
    })();
    """#
}
