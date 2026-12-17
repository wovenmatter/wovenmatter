#!/usr/bin/env python3
"""Opt-in CEF/Playwright compatibility fixture; no user profile or Keychain."""
import http.server
import importlib.util
import pathlib
import subprocess
import sys
import tempfile
import threading

spec = importlib.util.spec_from_file_location("password_fixture", pathlib.Path(__file__).with_name("test-browser-passwords.py"))
fixture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixture)


def media_clip():
    # One fragmented MP4 works as both a file and a MediaSource stream.
    return subprocess.check_output([
        "ffmpeg", "-v", "error", "-nostdin",
        "-f", "lavfi", "-i", "testsrc2=size=160x90:rate=24",
        "-f", "lavfi", "-i", "sine=frequency=440", "-t", "1",
        "-c:v", "libx264", "-profile:v", "high", "-level:v", "3.1", "-g", "12",
        "-c:a", "aac", "-movflags", "frag_keyframe+empty_moov+default_base_moof",
        "-f", "mp4", "pipe:1",
    ])


PLAYBACK = b'''<!doctype html><body><script>
async function check() {
  const type = 'video/mp4; codecs="avc1.64001f, mp4a.40.2"';
  if (!document.createElement('video').canPlayType(type) || !MediaSource.isTypeSupported(type))
    throw Error('H.264/AAC unsupported');
  for (const streaming of [false, true]) {
    const video = document.body.appendChild(document.createElement('video'));
    video.muted = true;
    const ended = new Promise((resolve, reject) => {
      video.onended = resolve;
      video.onerror = () => reject(Error(video.error.message));
    });
    if (streaming) {
      const source = new MediaSource();
      video.src = URL.createObjectURL(source);
      await new Promise(resolve => source.onsourceopen = resolve);
      const buffer = source.addSourceBuffer(type);
      const data = await (await fetch('/clip')).arrayBuffer();
      buffer.addEventListener('updateend', () => source.endOfStream(), {once:true});
      buffer.appendBuffer(data);
    } else {
      video.src = '/clip';
    }
    await Promise.all([video.play(), ended]);
    const quality = video.getVideoPlaybackQuality();
    if (!(video.currentTime > 0.8 && quality.totalVideoFrames - quality.droppedVideoFrames > 1 &&
          video.webkitAudioDecodedByteCount > 0))
      throw Error((streaming ? 'Stream' : 'File') + ' did not decode both tracks');
  }
}
check().then(() => document.title = 'Playback passed',
             error => document.title = 'Playback failed ' + error);
</script>'''


def pdf_document():
    """One visible page with no external resources."""
    stream = b"0 0.6 0.3 rg 0 0 300 400 re f"
    objects = [
        b"<< /Type /Catalog /Pages 2 0 R >>",
        b"<< /Type /Pages /Count 1 /Kids [3 0 R] >>",
        b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 400] /Resources <<>> /Contents 4 0 R >>",
        b"<< /Length %d >>\nstream\n%s\nendstream" % (len(stream), stream),
    ]
    data = bytearray(b"%PDF-1.4\n")
    offsets = []
    for index, obj in enumerate(objects, 1):
        offsets.append(len(data))
        data.extend(b"%d 0 obj\n%s\nendobj\n" % (index, obj))
    start = len(data)
    data.extend(b"xref\n0 5\n0000000000 65535 f \n")
    for offset in offsets:
        data.extend(b"%010d 00000 n \n" % offset)
    data.extend(b"trailer\n<< /Size 5 /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n" % start)
    return data


class Page(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_): pass
    def respond(self, body, mime="text/html", attachment=None):
        self.send_response(200)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(body)))
        if attachment:
            self.send_header("Content-Disposition", f'attachment; filename="{attachment}"')
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/playback":
            return self.respond(PLAYBACK)
        if self.path == "/clip" and self.server.clip:
            return self.respond(self.server.clip, "video/mp4")
        if self.path == "/menu":
            return self.respond(b'''<!doctype html><title>Menu fixture</title>
              <style>body{margin:0}a,input,span{display:block;width:200px;height:100px}</style>
              <a href="/document"><img src="/image" width="100" height="100"></a>
              <a href="mailto:test@example.test">Mail</a>
              <input type="password"><span>Search this selection</span>
              <iframe hidden src="chrome-extension://mhjfbmdgcfjbbpaeojofohoefgiehjai/index.html"></iframe>
              <iframe hidden src="chrome-extension://mhjfbmdgcfjbbpaeojofohoefgiehjai/500ee5e2-7209-462c-836d-0570aed1ab24"></iframe>''')
        if self.path == "/image":
            return self.respond(b'<svg xmlns="http://www.w3.org/2000/svg" width="16" height="16"><circle r="8"/></svg>',
                                "image/svg+xml")
        if self.path == "/embedded":
            return self.respond(b'<!doctype html><iframe width="740" height="560" src="/document"></iframe>')
        if self.path == "/document":
            return self.respond(pdf_document(), "application/pdf")
        if self.path == "/attachment":
            return self.respond(pdf_document(), "application/pdf", "fixture.pdf")
        if self.path == "/frame":
            return self.respond(b'<!doctype html><label for="frame-name">Frame name</label><input id="frame-name">')
        if self.path == "/download":
            return self.respond(b"hello", "application/octet-stream", "fixture.txt")
        body = b'''<!doctype html><title>Automation fixture</title>
          <label for="name">Name</label><input id="name">
          <button id="submit" onclick="document.querySelector('#result').textContent=document.querySelector('#name').value">Submit</button>
          <output id="result"></output><input id="file" type="file"><a id="download" href="/download">Download</a>
          <iframe id="subframe"></iframe><script>document.querySelector('#subframe').src=location.href.replace('127.0.0.1','localhost').split('?')[0]+'frame'</script>'''
        self.respond(body)

def main():
    # With just the build and app, run the browser session checks without Playwright.
    media = sys.argv[3:] == ["--media"]
    if not media and len(sys.argv) not in (3, 5):
        sys.exit("usage: test-browser-automation.py CEF_CMAKE_BUILD BUILT_APP [--media | NODE SCRIPT]")
    build, source = map(pathlib.Path, sys.argv[1:3])
    name = "Woven Automation Fixture"
    with tempfile.TemporaryDirectory(prefix="wm-automation-fixture-", dir="/private/tmp") as temporary:
        root = pathlib.Path(temporary); app = root / (name + ".app")
        fixture.bundle(app, name, build / "WovenBrowserAutomationTests", "wovenmatter.automation-fixture")
        frameworks = app / "Contents/Frameworks"; frameworks.mkdir()
        framework = "Chromium Embedded Framework.framework"
        subprocess.run(["/bin/cp", "-cR", str(source / "Contents/Frameworks" / framework), str(frameworks / framework)], check=True)
        for suffix in ["", " (GPU)", " (Renderer)", " (Plugin)", " (Alerts)"]:
            helper = name + " Helper" + suffix; path = frameworks / (helper + ".app")
            fixture.bundle(path, helper, build / "WovenBrowserHelper", "wovenmatter.automation-fixture.helper" + suffix.strip(" ()").lower())
            subprocess.run(["codesign", "--force", "--sign", "-", str(path)], check=True, capture_output=True)
        subprocess.run(["codesign", "--force", "--sign", "-", str(app)], check=True, capture_output=True)
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Page)
        server.clip = media_clip() if media else None
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            subprocess.run([str(app / "Contents/MacOS" / name), str(root), f"http://127.0.0.1:{server.server_port}/", *sys.argv[3:]], check=True, timeout=180)
        finally:
            server.shutdown(); server.server_close()

if __name__ == "__main__": main()
