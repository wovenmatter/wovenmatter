// Real CEF + Playwright, hidden window, fake Keychain and loopback fixtures.
#include "include/cef_version.h"
#include "../../app/Browser/WMBrowserBridge.mm"
#include <cstdio>
#include <cstdlib>
#define Check(x) do { if (!(x)) { fprintf(stderr,"Automation fixture failed at line %d: %s\n",__LINE__,#x); exit(1); } } while(0)
static void WaitUntil(int line, BOOL (^done)()) {
  NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:30];
  while (!done() && deadline.timeIntervalSinceNow > 0) {
    @autoreleasepool {
      while (NSEvent *event = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:NSDate.date inMode:NSDefaultRunLoopMode dequeue:YES]) [NSApp sendEvent:event];
      [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
  }
  if (!done()) { fprintf(stderr,"Automation fixture timed out at line %d\n",line); exit(1); }
}
#define Until(...) WaitUntil(__LINE__, __VA_ARGS__)
static NSDictionary *Action(WMBrowserPage *page, NSString *node, NSString *script, NSDictionary *input, BOOL expectsFailure = NO) {
  fprintf(stderr,"Testing browser action: %s\n",[input[@"action"] UTF8String]);
  NSTask *task = [NSTask new]; task.executableURL = [NSURL fileURLWithPath:node]; task.arguments = @[script];
  NSPipe *in = [NSPipe pipe], *out = [NSPipe pipe]; task.standardInput = in; task.standardOutput = out;
  void (^send)(NSDictionary *) = ^(NSDictionary *packet) {
    NSMutableData *data = [[NSJSONSerialization dataWithJSONObject:packet options:0 error:nil] mutableCopy];
    [data appendData:[@"\n" dataUsingEncoding:NSUTF8StringEncoding]];
    [in.fileHandleForWriting writeData:data];
  };
  page.automationMessageHandler = ^(NSString *message) { send(@{@"native":[NSJSONSerialization JSONObjectWithData:[message dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil]}); };
  __block NSDictionary *result;
  __block NSString *failure;
  NSMutableData *pending = [NSMutableData new];
  out.fileHandleForReading.readabilityHandler = ^(NSFileHandle *handle) {
    NSData *data = handle.availableData;
    if (!data.length) { handle.readabilityHandler = nil; return; }
    dispatch_async(dispatch_get_main_queue(), ^{
      [pending appendData:data];
      while (true) {
        NSRange newline = [pending rangeOfData:[NSData dataWithBytes:"\n" length:1] options:0 range:NSMakeRange(0,pending.length)];
        if (newline.location == NSNotFound) break;
        NSDictionary *packet = [NSJSONSerialization JSONObjectWithData:[pending subdataWithRange:NSMakeRange(0,newline.location)] options:0 error:nil];
        [pending replaceBytesInRange:NSMakeRange(0,newline.location+1) withBytes:nullptr length:0];
        Check(packet);
        if (packet[@"cdp"]) Check([page sendAutomationMessage:[[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:packet[@"cdp"] options:0 error:nil] encoding:NSUTF8StringEncoding]]);
        if (packet[@"result"]) result = packet[@"result"];
        if (packet[@"error"]) failure = packet[@"error"];
      }
    });
  };
  Check([task launchAndReturnError:nil]);
  send(@{@"target":@{@"id":@"fixture",@"title":page.title,@"url":page.url},@"version":[NSString stringWithFormat:@"%d.%d.%d.%d", CHROME_VERSION_MAJOR, CHROME_VERSION_MINOR, CHROME_VERSION_BUILD, CHROME_VERSION_PATCH],@"input":input});
  Until(^BOOL { return result || failure; });
  if (failure && !expectsFailure) fprintf(stderr,"Playwright: %s\n",failure.UTF8String);
  Check(expectsFailure ? [failure containsString:@"at most 2 MiB"] : !failure);
  [page detachAutomation]; [in.fileHandleForWriting closeFile];
  if (task.running) [task terminate];
  Until(^BOOL { return !task.running; });
  out.fileHandleForReading.readabilityHandler = nil;
  return result;
}
// Capture the real menu and choose commands without presenting UI or
// touching the person's clipboard.
class MenuProbe final : public BrowserClient, public CefDialogHandler {
 public:
  using BrowserClient::BrowserClient;
  std::set<int> commands;
  int choose = -1;
  bool askedToSave = false;
  CefRefPtr<CefDialogHandler> GetDialogHandler() override { return this; }
  bool OnFileDialog(CefRefPtr<CefBrowser>, FileDialogMode mode, const CefString &, const CefString &,
      const std::vector<CefString> &, const std::vector<CefString> &, const std::vector<CefString> &,
      CefRefPtr<CefFileDialogCallback> callback) override {
    Check(mode == FILE_DIALOG_SAVE);
    askedToSave = true;
    callback->Cancel();
    return true;
  }
  bool RunContextMenu(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>,
      CefRefPtr<CefContextMenuParams>, CefRefPtr<CefMenuModel> menu,
      CefRefPtr<CefRunContextMenuCallback> callback) override {
    for (size_t i = 0; i < menu->GetCount(); ++i) {
      int command = menu->GetCommandIdAt(i);
      if (command >= 0) Check(commands.insert(command).second);
    }
    if (choose < 0) callback->Cancel();
    else {
      Check(commands.contains(choose));
      callback->Continue(choose, CEF_EVENTFLAG_NONE);
    }
    return true;
  }
  void Click(WMBrowserPage *page, int x, int y, int command = -1) {
    commands.clear();
    choose = command;
    for (const char *type : {"mousePressed", "mouseReleased"}) {
      auto event = CefDictionaryValue::Create();
      event->SetString("type", type);
      event->SetString("button", "right");
      event->SetInt("clickCount", 1);
      event->SetInt("x", x);
      event->SetInt("y", y);
      Check(page->browser_->GetHost()->ExecuteDevToolsMethod(0, "Input.dispatchMouseEvent", event));
    }
    Until(^BOOL { return !commands.empty(); });
  }
};

static void TestMenus(WMBrowserPage *page, MenuProbe *probe, NSString *url) {
  [page loadURL:[url stringByAppendingString:@"menu"]];
  Until(^BOOL { return [page.title isEqualToString:@"Menu fixture"] && !page.loading; });
  // A normal page cannot embed the viewer or a made-up extension stream.
  std::vector<CefString> frames;
  page->browser_->GetFrameIdentifiers(frames);
  for (auto &id : frames) {
    auto frame = page->browser_->GetFrameByIdentifier(id);
    Check(!frame || ![String(frame->GetURL()) hasPrefix:PDFViewerRoot]);
  }
  page->browser_->GetHost()->SetFocus(true);
  // Let the compositor publish hit-test data before the first click.
  page->browser_->GetMainFrame()->ExecuteJavaScript(
      "requestAnimationFrame(()=>requestAnimationFrame(()=>document.title='ready'));", "", 0);
  Until(^BOOL { return [page.title isEqualToString:@"ready"]; });
  probe->Click(page, 400, 200);
  auto &items = probe->commands;
  Check(items.contains(MENU_ID_RELOAD) && items.contains(CopyPageAddress) && items.contains(MENU_ID_PRINT));
  probe->Click(page, 20, 20);
  Check(items.contains(OpenLink) && items.contains(CopyLink) && items.contains(SaveLink));
  Check(items.contains(OpenMedia) && items.contains(CopyImage) && items.contains(SaveMedia));
  NSPasteboard *board = [NSPasteboard pasteboardWithUniqueName];
  CopyWebImage(page, Cef([url stringByAppendingString:@"image"]), board);
  Until(^BOOL { return [board dataForType:NSPasteboardTypePNG].length > 0; });
  [board clearContents];
  page->browser_->GetMainFrame()->ExecuteJavaScript(
      "fetch('/image').then(r=>r.blob()).then(blob=>{"
      "const img=document.querySelector('img'); img.onload=()=>document.title=img.src;"
      "img.src=URL.createObjectURL(blob)})", "", 0);
  Until(^BOOL { return [page.title hasPrefix:@"blob:"]; });
  probe->Click(page, 20, 20);
  Check(items.contains(CopyImage) && items.contains(SaveMedia) && !items.contains(OpenMedia));
  CopyWebImage(page, Cef(page.title), board);
  Until(^BOOL { return [board dataForType:NSPasteboardTypePNG].length > 0; });
  [board releaseGlobally];
  probe->Click(page, 20, 120);
  Check(items.contains(CopyLink) && !items.contains(OpenLink) && !items.contains(SaveLink));
  probe->Click(page, 20, 220);
  Check(items.contains(MENU_ID_PASTE) && !items.contains(SearchSelection));
  page->browser_->GetMainFrame()->ExecuteJavaScript(
      "getSelection().selectAllChildren(document.querySelector('span')); document.title = 'selected'", "", 0);
  Until(^BOOL { return [page.title isEqualToString:@"selected"]; });
  probe->Click(page, 20, 312);
  Check(items.contains(MENU_ID_COPY) && items.contains(SearchSelection));

  // A menu save goes to the person's dialog even during automation.
  // A tool navigation to an attachment still goes to the private folder.
  __block NSDictionary *receipt;
  page.automationMessageHandler = ^(NSString *message) {
    NSDictionary *packet = [NSJSONSerialization JSONObjectWithData:[message dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    if ([packet[@"method"] isEqualToString:@"Woven.downloadComplete"]) receipt = packet[@"params"];
  };
  probe->Click(page, 20, 20, SaveLink);
  Until(^BOOL { return probe->askedToSave || receipt != nil; });
  Check(probe->askedToSave && !receipt);
  probe->askedToSave = false;
  probe->Click(page, 20, 20, SaveMedia);
  Until(^BOOL { return probe->askedToSave || receipt != nil; });
  Check(probe->askedToSave && !receipt);
  [page loadURL:[url stringByAppendingString:@"attachment"]];
  Until(^BOOL { return receipt != nil; });
  Check([receipt[@"status"] isEqual:@"complete"] && [receipt[@"name"] isEqual:@"fixture.pdf"]);
  [page detachAutomation];
  puts("Browser context menus and PDF downloads passed.");
}

// Check the fixture's green page actually painted. A blocked viewer also
// finishes navigation with the correct URL and no main frame error.
static void TestPDF(WMBrowserPage *page, NSString *url) {
  [page loadURL:url];
  __block BOOL painted = NO, pending = NO;
  page.automationMessageHandler = ^(NSString *message) {
    NSDictionary *packet = [NSJSONSerialization JSONObjectWithData:[message dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    if (![packet[@"id"] isEqual:@1]) return;
    pending = NO;
    NSString *data = packet[@"result"][@"data"];
    if (!data) return;
    NSBitmapImageRep *image = [NSBitmapImageRep imageRepWithData:[[NSData alloc] initWithBase64EncodedString:data options:0]];
    NSColor *pixel = [[image colorAtX:image.pixelsWide / 2 y:image.pixelsHigh / 2] colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    painted = pixel.greenComponent > 0.5 && pixel.redComponent < 0.1 && pixel.blueComponent < 0.4;
  };
  Until(^BOOL {
    if (!painted && !pending && !page.loading && [String(page->browser_->GetMainFrame()->GetURL()) isEqualToString:url]) {
      pending = [page sendAutomationMessage:@"{\"id\":1,\"method\":\"Page.captureScreenshot\"}"];
    }
    return painted;
  });
  [page detachAutomation];
  Check([page.url isEqualToString:url] && !page.errorMessage);
  puts("Browser PDF rendering passed.");
}

static void TestAutomation(WMBrowserPage *page, NSString *node, NSString *script, NSString *url);
int main(int argc, char **argv) {
  WMBrowserRuntime *runtime;
  __attribute__((objc_precise_lifetime)) NSWindow *window;
  @autoreleasepool {
    Check(argc == 3 || argc == 5 || (argc == 4 && strcmp(argv[3], "--media") == 0));
    NSString *root = @(argv[1]), *url = @(argv[2]);
    Check([root hasPrefix:@"/private/tmp/"]); Check([url hasPrefix:@"http://127.0.0.1:"]);
    Check(SecKeychainSetUserInteractionAllowed(false) == errSecSuccess);
    [WMBrowserRuntime prepareApplication]; [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
    runtime = WMBrowserRuntime.sharedRuntime;
    Check([runtime startWithProfilePath:nil error:nil]);
    NSDictionary *session = @{@"name":@"__Host-session", @"value":@"synthetic", @"domain":@"example.test",
                              @"path":@"/", @"secure":@YES, @"httpOnly":@YES, @"sameSite":@2, @"priority":@1};
    runtime.startingCookies = @[session];
    WMBrowserPage *page = [runtime createPage];
    auto *probe = new MenuProbe(page);
    page->client_ = probe;
    window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,800,600) styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    window.contentView = page.view;
    // A window ordered off screen gives Chromium a live surface for hit
    // testing, without presenting a window or taking the person's input.
    window.ignoresMouseEvents = YES;
    [window setFrameOrigin:NSMakePoint(-20000, -20000)];
    [window orderFront:nil];
    [page loadURL:url];
    Until(^BOOL { return page->browser_ && !page.loading && [page.title isEqualToString:@"Automation fixture"]; });
    // Create a second in-memory profile without navigating it.
    [runtime setLoopbackProxyPort:[NSURL URLWithString:url].port.integerValue forMachine:@"other"];
    Until(^BOOL { return [runtime loopbackContextForMachine:@"other"] != nullptr; });
    Until(^BOOL { return [runtime cookiesReadyForMachine:@"other"]; });
    Check(([runtime.cookieProfiles isEqual:@[@"", @"other"]]));
    __block NSDictionary *snapshot;
    [runtime readCookies:^(NSDictionary *profiles) { snapshot = profiles; }];
    Until(^BOOL { return snapshot != nil; });
    Check([snapshot[@""] containsObject:session] && [snapshot[@"other"] containsObject:session]);
    NSMutableDictionary *fresh = [session mutableCopy];
    fresh[@"value"] = @"rotated";
    [runtime applyCookies:@[fresh] removing:@[] toProfile:@"other"];
    [runtime applyCookies:@[] removing:@[session] toProfile:@""];
    // Removal uses an asynchronous visitor.
    Until(^BOOL {
      if (!snapshot) return NO;
      if (snapshot[@""] && ![snapshot[@""] containsObject:session] && [snapshot[@"other"] containsObject:fresh]) return YES;
      snapshot = nil;
      [runtime readCookies:^(NSDictionary *profiles) { snapshot = profiles; }];
      return NO;
    });
    page->browser_->GetMainFrame()->ExecuteJavaScript(
      "document.title = typeof window.wovenPasswordsQuery", page->browser_->GetMainFrame()->GetURL(), 0);
    Until(^BOOL { return [page.title isEqualToString:@"undefined"]; });
    puts("Browser cookie import, targeted removal and disabled password capture passed.");
    if (argc == 4) {
      [page loadURL:[url stringByAppendingString:@"playback"]];
      Until(^BOOL { return [page.title isEqualToString:@"Media loaded"]; });
      // Start the silent Web Audio probe with a gesture in this fixture only.
      auto params = CefDictionaryValue::Create();
      params->SetString("expression", "playFixture()");
      params->SetBool("userGesture", true);
      Check(page->browser_->GetHost()->ExecuteDevToolsMethod(0, "Runtime.evaluate", params));
      Until(^BOOL { return [page.title hasPrefix:@"Playback "]; });
      fprintf(stderr, "%s\n", page.title.UTF8String);
      Check([page.title isEqualToString:@"Playback passed"]);
    }
    if (argc == 5) TestAutomation(page, @(argv[3]), @(argv[4]), url);
    Check(!AllowedNavigation([PDFViewerRoot stringByAppendingString:@"index.html"], page->browser_->GetMainFrame()));
    TestPDF(page, [url stringByAppendingString:@"document"]);
    TestMenus(page, probe, url);
    TestPDF(page, [url stringByAppendingString:@"embedded"]);
  } // Drain native view autoreleases before waiting for CEF shutdown.
  @autoreleasepool {
    __block BOOL stopped = NO;
    @autoreleasepool { [runtime shutdownWithCompletion:^(BOOL complete) { Check(complete); stopped=YES; }]; }
    Until(^BOOL { return stopped; });
    [runtime finishTermination];
    if (argc == 5) puts("Browser automation fixture: real CEF/Playwright snapshots, forms, uploads, downloads, screenshots, navigation, reconnect and shutdown passed.");
  }
}

static void TestAutomation(WMBrowserPage *page, NSString *node, NSString *script, NSString *url) {
    NSDictionary *snapshot = Action(page,node,script,@{@"action":@"snapshot"});
    Check([snapshot[@"content"][0][@"text"] containsString:@"Name"]);
    Action(page,node,script,@{@"action":@"fill",@"selector":@"#name",@"text":@"synthetic user"});
    Action(page,node,script,@{@"action":@"click",@"selector":@"#submit"});
    NSDictionary *value = Action(page,node,script,@{@"action":@"evaluate",@"code":@"document.querySelector('#result').textContent"});
    Check([value[@"content"][0][@"text"] containsString:@"synthetic user"]);
    Action(page,node,script,@{@"action":@"fill",@"selector":@"#name",@"text":@"viewport input"});
    value = Action(page,node,script,@{@"action":@"evaluate",@"code":@"(()=>{const r=document.querySelector('#submit').getBoundingClientRect();return {x:r.x+r.width/2,y:r.y+r.height/2}})()"});
    NSDictionary *point = [NSJSONSerialization JSONObjectWithData:[value[@"content"][0][@"text"] dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    Action(page,node,script,@{@"action":@"hover",@"x":point[@"x"],@"y":point[@"y"]});
    Action(page,node,script,@{@"action":@"click",@"x":point[@"x"],@"y":point[@"y"]});
    value = Action(page,node,script,@{@"action":@"evaluate",@"code":@"document.querySelector('#result').textContent"});
    Check([value[@"content"][0][@"text"] containsString:@"viewport input"]);
    Action(page,node,script,@{@"action":@"upload",@"selector":@"#file",@"name":@"fixture.txt",@"data":@"aGVsbG8="});
    value = Action(page,node,script,@{@"action":@"evaluate",@"code":@"document.querySelector('#file').files[0].name"});
    Check([value[@"content"][0][@"text"] containsString:@"fixture.txt"]);
    NSMutableData *upload = [NSMutableData dataWithLength:2 * 1024 * 1024];
    Action(page,node,script,@{@"action":@"upload",@"selector":@"#file",@"name":@"large.bin",@"data":[upload base64EncodedStringWithOptions:0]});
    value = Action(page,node,script,@{@"action":@"evaluate",@"code":@"document.querySelector('#file').files[0].size"});
    Check([value[@"content"][0][@"text"] isEqualToString:@"2097152"]);
    [upload increaseLengthBy:1];
    Action(page,node,script,@{@"action":@"upload",@"selector":@"#file",@"name":@"oversized.bin",@"data":[upload base64EncodedStringWithOptions:0]},YES);
    value = Action(page,node,script,@{@"action":@"evaluate",@"code":@"document.querySelector('#file').files[0].name"});
    Check([value[@"content"][0][@"text"] containsString:@"large.bin"]);
    Action(page,node,script,@{@"action":@"fill",@"frame":@"#subframe",@"selector":@"#frame-name",@"text":@"cross-origin frame"});
    value = Action(page,node,script,@{@"action":@"evaluate",@"frame":@"#subframe",@"code":@"document.querySelector('#frame-name').value"});
    Check([value[@"content"][0][@"text"] containsString:@"cross-origin frame"]);
    value = Action(page,node,script,@{@"action":@"evaluate",@"code":@"prompt('Synthetic prompt')",@"accept":@YES,@"text":@"fixture answer"});
    Check([value[@"content"][0][@"text"] containsString:@"fixture answer"]);
    NSDictionary *image = Action(page,node,script,@{@"action":@"screenshot"});
    Check([image[@"content"][0][@"mimeType"] isEqualToString:@"image/jpeg"]);
    Check([[NSData alloc] initWithBase64EncodedString:image[@"content"][0][@"data"] options:0].length > 1000);
    NSDictionary *download = Action(page,node,script,@{@"action":@"download",@"selector":@"#download"});
    NSDictionary *receipt = [NSJSONSerialization JSONObjectWithData:[download[@"content"][0][@"text"] dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    Check([receipt[@"status"] isEqualToString:@"complete"]);
    Check(!receipt[@"path"]);
    NSDictionary *chunk = [page readAutomationDownload:receipt[@"id"] offset:0];
    Check([chunk[@"data"] isEqualToString:@"aGVsbG8="]);
    Action(page,node,script,@{@"action":@"navigate",@"url":[url stringByAppendingString:@"?next"]});
}
