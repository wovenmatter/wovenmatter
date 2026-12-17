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


def media_clip(track):
    # Fragmented MP4 for both direct playback and MediaSource, including
    # separate video and audio renditions like those used by HLS players.
    video = ["-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=24"]
    audio = ["-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000"]
    if track == "he":
        # The 24 kHz AAC-LC core alone cannot reproduce a 14 kHz tone.
        audio[-1] = "aevalsrc=0.11*sin(2*PI*440*t)+0.048*sin(2*PI*14000*t):s=48000"
    # FFmpeg's AudioToolbox encoder takes the numeric HE-AAC profile.
    codec = ["-c:a", "aac_at", "-profile:a", "4", "-b:a", "48k", "-ac", "2"] if track == "he" else ["-c:a", "aac"]
    return subprocess.check_output([
        "ffmpeg", "-v", "error", "-nostdin",
        *(video if track in ("clip", "video") else []), *(audio if track != "video" else []),
        "-t", "1", "-c:v", "h264_videotoolbox", "-profile:v", "high", "-level:v", "3.1",
        "-b:v", "1M", "-g", "12", *codec, "-movflags", "frag_keyframe+empty_moov+default_base_moof",
        "-f", "mp4", "pipe:1",
    ])


def media_files():
    tracks = {"/" + t: media_clip(t) for t in ("clip", "video", "audio", "he")}
    with tempfile.TemporaryDirectory() as tmp:
        for kind in ("mpegts", "fmp4"):
            subprocess.run(["ffmpeg", "-v", "error", "-i", "pipe:0", "-c", "copy",
                            "-f", "hls", "-hls_playlist_type", "vod", "-hls_segment_type", kind,
                            kind + ".m3u8"], input=tracks["/clip"], cwd=tmp, check=True)
        tracks.update({"/" + path.name: path.read_bytes() for path in pathlib.Path(tmp).iterdir()})
    return tracks


PLAYBACK = b'''<!doctype html><title>Media ready</title><body><script>
const types = {
  clip: 'video/mp4; codecs="avc1.64001f, mp4a.40.2"',
  video: 'video/mp4; codecs="avc1.64001f"',
  audio: 'audio/mp4; codecs="mp4a.40.2"',
  he: 'audio/mp4; codecs="mp4a.40.5"',
};
async function append(source, track) {
  const buffer = source.addSourceBuffer(types[track]);
  const data = await (await fetch('/' + track)).arrayBuffer();
  await new Promise((resolve, reject) => {
    buffer.onupdateend = resolve;
    buffer.onerror = () => reject(Error('Append failed for ' + track));
    buffer.appendBuffer(data);
  });
}
async function check() {
  for (const type of [...Object.values(types),
                      ...['42e01e', '4d401f', '640028'].map(p => 'video/mp4; codecs="avc1.' + p + '"')]) {
    if (!document.createElement('video').canPlayType(type) || !MediaSource.isTypeSupported(type))
      throw Error('Unsupported ' + type);
  }
  const high10 = 'video/mp4; codecs="avc1.6e0028"';
  if (document.createElement('video').canPlayType(high10) || MediaSource.isTypeSupported(high10))
    throw Error('Unexpected High 10 support');
  // Drive playback from the audio device clock. The zero gain after the
  // analyser silences the fixture without throttling the hidden window.
  const context = new AudioContext({sampleRate:48000});
  await context.resume();
  for (const tracks of ['clip', ['clip'], ['video','audio'], ['video','he'], 'mpegts.m3u8', 'fmp4.m3u8']) {
    document.title = 'Testing ' + tracks;
    const video = document.body.appendChild(document.createElement('video'));
    const analyser = context.createAnalyser();
    analyser.fftSize = 4096;
    analyser.smoothingTimeConstant = 0;
    const silent = context.createGain();
    silent.gain.value = 0;
    context.createMediaElementSource(video).connect(analyser).connect(silent).connect(context.destination);
    const ended = new Promise((resolve, reject) => {
      video.onended = resolve;
      video.onerror = () => reject(Error(video.error.message));
    });
    if (Array.isArray(tracks)) {
      const source = new MediaSource();
      video.src = URL.createObjectURL(source);
      await new Promise(resolve => source.onsourceopen = resolve);
      await Promise.all(tracks.map(track => append(source, track)));
      source.endOfStream();
    } else {
      video.src = '/' + tracks;
    }
    let tones = 0, highTones = 0;
    const bins = new Float32Array(analyser.frequencyBinCount);
    const binHz = context.sampleRate / analyser.fftSize;
    const timer = setInterval(() => {
      analyser.getFloatFrequencyData(bins);
      const peak = Math.max(...bins);
      const hz = bins.indexOf(peak) * binHz;
      if (peak > -45 && Math.abs(hz - 440) < 16) tones++;
      // Spectral band replication can move the tone within its band.
      if (Math.max(...bins.subarray(13500 / binHz, 14500 / binHz)) > -55) highTones++;
    }, 50);
    await Promise.all([video.play(), ended]);
    clearInterval(timer);
    const quality = video.getVideoPlaybackQuality();
    if (!(video.videoWidth === 1280 && video.videoHeight === 720 && video.currentTime > 0.8 &&
          quality.totalVideoFrames - quality.droppedVideoFrames > 1 && tones >= 3))
      throw Error('frames=' + quality.totalVideoFrames + ' tone samples=' + tones);
    if (Array.isArray(tracks) && tracks.includes('he') && highTones < 3)
      throw Error('HE-AAC high band missing');
    video.remove();
  }
  await context.close();
}
function playFixture() {
  const timer = setTimeout(() => {
    const video = document.querySelector('video');
    const state = video ? [video.currentTime, video.duration, video.readyState, video.networkState,
                           video.buffered.length && video.buffered.end(video.buffered.length - 1),
                           video.getVideoPlaybackQuality().totalVideoFrames] : [];
    document.title = 'Playback timed out ' + document.title + ' ' + state;
  }, 24000);
  check().then(() => document.title = 'Playback passed',
               error => document.title = 'Playback failed ' + document.title + ' ' + error)
         .finally(() => clearTimeout(timer));
}
document.title = 'Media loaded';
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
        if self.path in self.server.clips:
            mime = {"/audio": "audio/mp4", "/he": "audio/mp4"}.get(self.path, "video/mp4")
            if self.path.endswith(".m3u8"):
                mime = "application/vnd.apple.mpegurl"
            if self.path.endswith(".ts"):
                mime = "video/mp2t"
            return self.respond(self.server.clips[self.path], mime)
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
        server.clips = media_files() if media else {}
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            subprocess.run([str(app / "Contents/MacOS" / name), str(root), f"http://127.0.0.1:{server.server_port}/", *sys.argv[3:]], check=True, timeout=180)
        finally:
            server.shutdown(); server.server_close()

if __name__ == "__main__": main()
