#import "WMBrowserBridge.h"
#include "include/cef_app.h"
#include "include/cef_application_mac.h"
#include "include/cef_browser.h"
#include "include/cef_devtools_message_observer.h"
#include "include/cef_version.h"
#include "include/cef_client.h"
#include "include/cef_parser.h"
#include "include/wrapper/cef_helpers.h"
#include "include/wrapper/cef_message_router.h"
#import <Security/Security.h>
#include "include/wrapper/cef_library_loader.h"
#include <fcntl.h>
#include <unistd.h>
#include <memory>
#include <map>

// SwiftUI owns the application UI; Chromium needs these two AppKit hooks.
@interface WMBrowserApplication : NSApplication <CefAppProtocol>
@property(nonatomic) BOOL handlingSendEvent;
@property(nonatomic) BOOL terminationScheduled;
@end

static NSString *String(const CefString &value) {
  return [NSString stringWithUTF8String:value.ToString().c_str()] ?: @"";
}
static CefString Cef(NSString *value) { return CefString(value.UTF8String ?: ""); }
static BOOL AllowedURL(NSString *url) {
  NSString *scheme = [NSURLComponents componentsWithString:url].scheme.lowercaseString;
  return [@[@"http", @"https", @"about", @"blob", @"data"] containsObject:scheme];
}

static NSString *PasswordOrigin(NSString *address) {
  CefURLParts parts;
  if (!CefParseURL(Cef(address), parts) || parts.username.length || parts.password.length) return nil;
  NSString *scheme = String(CefString(&parts.scheme));
  NSString *host = String(CefString(&parts.host));
  if (![scheme isEqualToString:@"https"] &&
      !([scheme isEqualToString:@"http"] && [@[@"localhost", @"127.0.0.1", @"[::1]", @"::1"] containsObject:host])) return nil;
  // CEF's origin includes a trailing slash; DOM location.origin and the Swift
  // vault use the web-origin serialization without that slash.
  NSString *origin = String(CefString(&parts.origin));
  return [origin hasSuffix:@"/"] ? [origin substringToIndex:origin.length - 1] : origin;
}

// The first load of a newly installed framework waits about a second for
// macOS to check the file, and dyld holds its lock all that time; the main
// thread takes that lock too (AppKit asks dyld about every new view). Asking
// for the same library check first, without dyld's lock, keeps the load short.
static void CheckFramework(NSString *path) {
  int file = open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
  if (file < 0) return;
  char message[256] = {0};
  fchecklv_t check = {.lv_file_start = 0, .lv_error_message_size = sizeof message, .lv_error_message = message};
  fcntl(file, F_CHECK_LV, &check); // The load reports any real failure.
  close(file);
}
// The binary CefScopedLibraryLoader::LoadInMain loads.
static NSString *FrameworkPath() {
  return [NSBundle.mainBundle.privateFrameworksPath
      stringByAppendingPathComponent:@"Chromium Embedded Framework.framework/Chromium Embedded Framework"];
}
// Core Animation commits a run loop pass's drawing at this observer order.
static const CFIndex AfterCoreAnimationCommit = 2000001;
class BrowserClient;
class AutomationObserver;
@interface WMBrowserPage () {
 @public
  CefRefPtr<CefBrowser> browser_;
  CefRefPtr<BrowserClient> client_;
  CefRefPtr<CefRegistration> automationRegistration_;
  std::map<uint32_t, CefRefPtr<CefDownloadItemCallback>> automationDownloadCallbacks_;
}
@property(nonatomic, readwrite) NSView *view;
@property(nonatomic, readwrite) NSString *url;
@property(nonatomic, readwrite) NSString *title;
@property(nonatomic, readwrite, nullable) NSString *errorMessage;
@property(nonatomic, readwrite) BOOL loading;
@property(nonatomic, readwrite) BOOL canGoBack;
@property(nonatomic, readwrite) BOOL canGoForward;
@property(nonatomic, readwrite) BOOL closed;
@property(nonatomic, readwrite) BOOL popup;
@property(nonatomic) BOOL started;
@property(nonatomic) BOOL closing;
// The address to open once Chromium runs and this page's browser exists.
@property(nonatomic, copy) NSString *pendingURL;
@property(nonatomic) NSAlert *activeDialog;
@property(nonatomic, readwrite) NSString *passwordOfferTitle;
@property(nonatomic, readwrite) NSString *passwordOfferOrigin;
@property(nonatomic) NSString *offeredUsername;
@property(nonatomic) NSString *offeredPassword;
@property(nonatomic) NSMutableDictionary<NSNumber *, NSMutableDictionary *> *downloads;
@property(nonatomic) NSString *downloadDirectory;
@property(nonatomic) NSMutableSet<NSString *> *automationScripts;
- (void)changed;
- (void)createBrowser;
- (void)failToStart:(NSString *)message;
@end
@interface WMBrowserRuntime () {
  std::unique_ptr<CefScopedLibraryLoader> loader_;
  CefRefPtr<CefApp> app_;
}
@property(nonatomic) NSMutableSet<WMBrowserPage *> *pages;
@property(nonatomic) NSTimer *pumpTimer;
@property(nonatomic) BOOL running;
@property(nonatomic) BOOL starting;
@property(nonatomic) BOOL loadingFramework;
@property(nonatomic) NSMutableArray<void (^)(BOOL)> *frameworkWaiters;
@property(nonatomic, copy) NSString *temporaryProfileRoot;
@property(nonatomic) BOOL stopping;
@property(nonatomic) BOOL shutdownRequested;
@property(nonatomic) BOOL pumping;
@property(nonatomic, copy) void (^shutdownCompletion)(BOOL);
- (void)schedulePump:(int64_t)delay;
- (void)armPump:(NSTimeInterval)seconds;
- (void)pageClosed:(WMBrowserPage *)page;
- (void)finishShutdownIfReady;
- (void)cancelShutdown;
- (void)finishStartWithProfilePath:(NSString *)path loaded:(BOOL)loaded;
@end

@implementation WMBrowserApplication
- (BOOL)isHandlingSendEvent { return _handlingSendEvent; }
- (void)sendEvent:(NSEvent *)event {
  CefScopedSendingEvent scopedEvent;
  [super sendEvent:event];
}
- (void)terminate:(id)sender {
  if (_terminationScheduled) return;
  // Chromium can dispatch Cmd-Q while CefDoMessageLoopWork is on the stack.
  // AppKit's deferred-quit loop would then prevent that pump from returning,
  // while browser cleanup waits for it. Leave the pump before starting quit.
  if ([WMBrowserRuntime sharedRuntime].pumping) {
    _terminationScheduled = YES;
    NSTimer *timer = [NSTimer timerWithTimeInterval:0.01 repeats:NO block:^(NSTimer *) {
      self.terminationScheduled = NO;
      [self terminate:nil];
    }];
    [NSRunLoop.mainRunLoop addTimer:timer forMode:NSRunLoopCommonModes];
    return;
  }
  [super terminate:sender];
}
@end

class BrowserApp final : public CefApp, public CefBrowserProcessHandler {
 public:
  CefRefPtr<CefBrowserProcessHandler> GetBrowserProcessHandler() override { return this; }
  void OnScheduleMessagePumpWork(int64_t delay) override {
    // This callback can originate on any CEF thread. A CF run-loop block also
    // runs during AppKit's nested termination loop; the main dispatch queue may
    // be held by the initiating Swift task there.
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
      [[WMBrowserRuntime sharedRuntime] schedulePump:delay];
    });
    CFRunLoopWakeUp(CFRunLoopGetMain());
  }
  IMPLEMENT_REFCOUNTING(BrowserApp);
};

class BrowserClient final : public CefClient,
                            public CefLifeSpanHandler,
                            public CefDisplayHandler,
                            public CefLoadHandler,
                            public CefRequestHandler,
                            public CefDownloadHandler,
                            public CefJSDialogHandler,
                            public CefMessageRouterBrowserSide::Handler {
 public:
  explicit BrowserClient(WMBrowserPage *page) : page_(page) {}
  ~BrowserClient() override { if (passwords_) passwords_->RemoveHandler(this); }
  bool OnProcessMessageReceived(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
      CefProcessId source, CefRefPtr<CefProcessMessage> message) override {
    return passwords_ && source == PID_RENDERER && passwords_->OnProcessMessageReceived(browser, frame, source, message);
  }
  bool OnQuery(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame, int64_t,
      const CefString &request, bool persistent, CefRefPtr<Callback> callback) override {
    CEF_REQUIRE_UI_THREAD();
    WMBrowserPage *page = page_;
    NSString *origin = frame->IsMain() ? PasswordOrigin(String(frame->GetURL())) : nil;
    if (!page || page.closed || page.closing || !origin || persistent || request.length() > 16384) {
      callback->Failure(1, "Password access is unavailable for this frame."); return true;
    }
    auto value = CefParseJSON(request, JSON_PARSER_RFC);
    auto data = value ? value->GetDictionary() : nullptr;
    if (!data) { callback->Failure(1, "Invalid password request."); return true; }
    NSArray<NSDictionary *> *saved = [page.delegate browserPage:page passwordsForOrigin:origin];
    NSString *action = String(data->GetString("action"));
    if ([action isEqualToString:@"lookup"]) {
      auto result = CefDictionaryValue::Create();
      if (NSDictionary *credential = saved.firstObject) {
        result->SetString("origin", Cef(origin));
        result->SetString("username", Cef(credential[@"username"]));
        result->SetString("password", Cef(credential[@"password"]));
      }
      auto response = CefValue::Create(); response->SetDictionary(result);
      callback->Success(CefWriteJSON(response, JSON_WRITER_DEFAULT));
      [page changed];
      return true;
    }
    NSString *username = String(data->GetString("username"));
    NSString *password = String(data->GetString("password"));
    NSString *formOrigin = PasswordOrigin(String(data->GetString("formAction")));
    if (![action isEqualToString:@"offer"] || ![origin isEqualToString:formOrigin] ||
        username.length > 1024 || !password.length || password.length > 4096) {
      callback->Failure(1, "Invalid password form."); return true;
    }
    BOOL update = NO;
    for (NSDictionary *credential in saved) {
      if ([credential[@"username"] isEqualToString:username]) {
        if ([credential[@"password"] isEqualToString:password]) { callback->Success("{}"); return true; }
        update = YES;
      }
    }
    page.offeredUsername = username; page.offeredPassword = password;
    page.passwordOfferOrigin = origin;
    page.passwordOfferTitle = [NSString stringWithFormat:@"%@ password%@?", update ? @"Update" : @"Save",
      username.length ? [@" for " stringByAppendingString:username] : @""];
    [page changed];
    callback->Success("{}");
    return true;
  }
  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
  CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }
  CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }
  CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }
  CefRefPtr<CefDownloadHandler> GetDownloadHandler() override { return this; }
  CefRefPtr<CefJSDialogHandler> GetJSDialogHandler() override { return this; }
  void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
    CEF_REQUIRE_UI_THREAD();
    CefMessageRouterConfig config;
    config.js_query_function = "wovenPasswordsQuery";
    config.js_cancel_function = "wovenPasswordsCancel";
    passwords_ = CefMessageRouterBrowserSide::Create(config);
    passwords_->AddHandler(this, false);
    WMBrowserPage *page = page_;
    if (!page) { browser->GetHost()->CloseBrowser(true); return; }
    page->browser_ = browser;
    NSView *native = (__bridge NSView *)browser->GetHost()->GetWindowHandle();
    native.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    native.frame = page.view.bounds;
    [page changed];
    if (page.closing) { browser->GetHost()->CloseBrowser(false); return; }
    // An address entered while Chromium was creating this browser.
    if (NSString *url = page.pendingURL) { page.pendingURL = nil; browser->GetMainFrame()->LoadURL(Cef(url)); }
  }
  bool DoClose(CefRefPtr<CefBrowser> browser) override {
    CEF_REQUIRE_UI_THREAD();
    // CEF's default would close the entire Woven Matter window. Detaching the
    // browser's child view instead starts its native teardown, then CEF calls
    // OnBeforeClose. The owning page stays retained until that callback.
    NSView *native = (__bridge NSView *)browser->GetHost()->GetWindowHandle();
    [native removeFromSuperview];
    return true;
  }
  void OnBeforeClose(CefRefPtr<CefBrowser> browser) override {
    passwords_->OnBeforeClose(browser);
    CEF_REQUIRE_UI_THREAD();
    WMBrowserPage *page = page_;
    if (!page) return;
    [page detachAutomation];
    page.closed = YES;
    page->browser_ = nullptr;
    page->client_ = nullptr;
    [page.delegate browserPageDidClose:page];
    [[WMBrowserRuntime sharedRuntime] pageClosed:page];
  }
  bool OnBeforePopup(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>, int popupID,
      const CefString &url, const CefString &, WindowOpenDisposition, bool,
      const CefPopupFeatures &, CefWindowInfo &window,
      CefRefPtr<CefClient> &client, CefBrowserSettings &,
      CefRefPtr<CefDictionaryValue> &, bool *) override {
    CEF_REQUIRE_UI_THREAD();
    WMBrowserPage *page = page_;
    if (!page || page.closing || (!url.empty() && !AllowedURL(String(url)))) return true;
    WMBrowserPage *popup = [page.delegate browserPage:page createPopup:String(url)];
    if (!popup) return true;
    popup.popup = YES;
    popup.started = YES;
    std::erase_if(pendingPopups_, [](const auto &entry) {
      WMBrowserPage *pending = entry.second;
      return !pending || pending->browser_ || pending.closed;
    });
    pendingPopups_[popupID] = popup;
    window.SetAsChild((__bridge void *)popup.view, CefRect(0, 0, 800, 600));
    window.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
    client = popup->client_;
    return false; // Preserve window.opener, POSTs and about:blank popups.
  }
  void OnBeforePopupAborted(CefRefPtr<CefBrowser>, int popupID) override {
    CEF_REQUIRE_UI_THREAD();
    auto entry = pendingPopups_.find(popupID);
    if (entry == pendingPopups_.end()) return;
    WMBrowserPage *page = entry->second;
    pendingPopups_.erase(entry);
    if (page && !page->browser_) {
      page.closed = YES; page->client_ = nullptr;
      [page.delegate browserPageDidClose:page];
      [[WMBrowserRuntime sharedRuntime] pageClosed:page];
    }
  }
  bool OnBeforeUnloadDialog(CefRefPtr<CefBrowser>, const CefString &, bool reload,
                            CefRefPtr<CefJSDialogCallback> callback) override {
    CEF_REQUIRE_UI_THREAD();
    WMBrowserPage *page = page_;
    if (!page) { callback->Continue(false, CefString()); return true; }
    NSAlert *alert = [NSAlert new];
    alert.messageText = reload ? @"Reload this page?" : @"Leave this page?";
    alert.informativeText = @"Changes you made on this website may not be saved.";
    [alert addButtonWithTitle:reload ? @"Reload" : @"Leave Page"];
    [alert addButtonWithTitle:@"Stay"];
    page.activeDialog = alert;
    NSWindow *window = page.view.window ?: NSApp.keyWindow ?: NSApp.mainWindow;
    void (^answer)(NSModalResponse) = ^(NSModalResponse response) {
      page.activeDialog = nil;
      BOOL leave = response == NSAlertFirstButtonReturn;
      if (!leave) {
        page.closing = NO;
        [[WMBrowserRuntime sharedRuntime] cancelShutdown];
      }
      callback->Continue(leave, CefString());
    };
    if (window) [alert beginSheetModalForWindow:window completionHandler:answer];
    else answer([alert runModal]);
    return true;
  }
  void OnResetDialogState(CefRefPtr<CefBrowser>) override {
    CEF_REQUIRE_UI_THREAD(); WMBrowserPage *page = page_;
    if (page.activeDialog.window.sheetParent) {
      [page.activeDialog.window.sheetParent endSheet:page.activeDialog.window returnCode:NSModalResponseCancel];
    }
  }
  void OnTitleChange(CefRefPtr<CefBrowser>, const CefString &title) override {
    CEF_REQUIRE_UI_THREAD(); WMBrowserPage *page = page_;
    page.title = String(title); [page changed];
  }
  void OnAddressChange(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame,
                       const CefString &url) override {
    CEF_REQUIRE_UI_THREAD(); if (!frame->IsMain()) return;
    WMBrowserPage *page = page_; page.url = String(url); [page changed];
  }
  void OnLoadingStateChange(CefRefPtr<CefBrowser>, bool loading, bool back, bool forward) override {
    CEF_REQUIRE_UI_THREAD(); WMBrowserPage *page = page_;
    page.loading = loading; page.canGoBack = back; page.canGoForward = forward;
    if (loading) page.errorMessage = nil;
    [page changed];
  }
  void OnLoadError(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame,
                   ErrorCode code, const CefString &text, const CefString &) override {
    CEF_REQUIRE_UI_THREAD(); if (!frame->IsMain() || code == ERR_ABORTED) return;
    WMBrowserPage *page = page_; page.errorMessage = String(text); [page changed];
  }
  bool OnBeforeBrowse(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
                       CefRefPtr<CefRequest> request, bool, bool) override {
    CEF_REQUIRE_UI_THREAD();
    passwords_->OnBeforeBrowse(browser, frame);
    if (AllowedURL(String(request->GetURL()))) return false;
    WMBrowserPage *page = page_;
    [page.delegate browserPage:page showMessage:@"This link requires an external application."];
    return true;
  }
  bool OnOpenURLFromTab(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>,
      const CefString &url, WindowOpenDisposition, bool) override {
    CEF_REQUIRE_UI_THREAD(); WMBrowserPage *page = page_;
    if (AllowedURL(String(url))) {
      WMBrowserPage *tab = [page.delegate browserPage:page createPopup:String(url)];
      tab.popup = YES;
      [tab loadURL:String(url)];
    }
    return true;
  }
  void OnRenderProcessTerminated(CefRefPtr<CefBrowser> browser, TerminationStatus,
                                 int, const CefString &) override {
    CEF_REQUIRE_UI_THREAD(); WMBrowserPage *page = page_;
    passwords_->OnRenderProcessTerminated(browser);
    page.errorMessage = @"This page stopped responding. Reload to try again.";
    [page changed];
  }
  bool OnBeforeDownload(CefRefPtr<CefBrowser>, CefRefPtr<CefDownloadItem> item,
      const CefString &name, CefRefPtr<CefBeforeDownloadCallback> callback) override {
    CEF_REQUIRE_UI_THREAD(); WMBrowserPage *page = page_;
    if (page.automationMessageHandler) {
      if (!page.downloadDirectory) {
        page.downloadDirectory = [NSTemporaryDirectory() stringByAppendingPathComponent:[@"woven-download-" stringByAppendingString:NSUUID.UUID.UUIDString]];
        if (![NSFileManager.defaultManager createDirectoryAtPath:page.downloadDirectory withIntermediateDirectories:NO attributes:@{NSFilePosixPermissions:@0700} error:nil]) return true;
      }
      // Native-owned opaque IDs prevent path selection/traversal by an agent.
      if (page.downloads.count >= 16) return true;
      NSString *identifier = NSUUID.UUID.UUIDString.lowercaseString;
      NSString *path = [page.downloadDirectory stringByAppendingPathComponent:identifier];
      page.downloads[@(item->GetId())] = [@{@"id":identifier,@"name":[String(name) lastPathComponent],@"path":path,@"mimeType":String(item->GetMimeType()),@"status":@"running",@"bytes":@0} mutableCopy];
      callback->Continue(Cef(path), false); return true;
    }
    callback->Continue(CefString(), true); return true;
  }
  void OnDownloadUpdated(CefRefPtr<CefBrowser>, CefRefPtr<CefDownloadItem> item,
                          CefRefPtr<CefDownloadItemCallback> callback) override {
    CEF_REQUIRE_UI_THREAD(); WMBrowserPage *page = page_;
    NSMutableDictionary *receipt = page.downloads[@(item->GetId())];
    if (receipt) {
      page->automationDownloadCallbacks_[item->GetId()] = callback;
      receipt[@"bytes"] = @(item->GetReceivedBytes());
      // Bound native temporary storage; never run downloaded files.
      if (item->GetReceivedBytes() > 64 * 1024 * 1024) { callback->Cancel(); receipt[@"status"] = @"cancelled"; }
      else if (item->IsComplete()) receipt[@"status"] = @"complete";
      else if (item->IsCanceled() || item->IsInterrupted()) receipt[@"status"] = @"cancelled";
      if (![receipt[@"status"] isEqualToString:@"running"] && page.automationMessageHandler) {
        NSMutableDictionary *safe = [receipt mutableCopy]; [safe removeObjectForKey:@"path"];
        NSData *data = [NSJSONSerialization dataWithJSONObject:@{@"method":@"Woven.downloadComplete",@"params":safe} options:0 error:nil];
        page.automationMessageHandler([[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]);
      }
      if (![receipt[@"status"] isEqualToString:@"running"]) page->automationDownloadCallbacks_.erase(item->GetId());
      return;
    }
    if (item->IsComplete()) {
      [page.delegate browserPage:page showMessage:[@"Downloaded " stringByAppendingString:
          [String(item->GetFullPath()) lastPathComponent]]];
    }
  }
 private:
  CefRefPtr<CefMessageRouterBrowserSide> passwords_;
  std::map<int, __weak WMBrowserPage *> pendingPopups_;
  __weak WMBrowserPage *page_; // No CEF -> ObjC -> CEF ownership cycle.
  IMPLEMENT_REFCOUNTING(BrowserClient);
};

class AutomationObserver final : public CefDevToolsMessageObserver {
 public:
  explicit AutomationObserver(WMBrowserPage *page) : page_(page) {}
  bool OnDevToolsMessage(CefRefPtr<CefBrowser>, const void *message, size_t size) override {
    CEF_REQUIRE_UI_THREAD();
    WMBrowserPage *page = page_;
    if (size <= 8 * 1024 * 1024 && page.automationMessageHandler) {
      NSString *json = [[NSString alloc] initWithBytes:message length:size encoding:NSUTF8StringEncoding];
      NSDictionary *packet = json ? [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil] : nil;
      NSString *identifier = packet[@"result"][@"identifier"];
      if ([identifier isKindOfClass:NSString.class]) [page.automationScripts addObject:identifier];
      if (json) page.automationMessageHandler(json);
    }
    return true;
  }
 private:
  __weak WMBrowserPage *page_;
  IMPLEMENT_REFCOUNTING(AutomationObserver);
};

@implementation WMBrowserPage
- (NSString *)chromiumVersion {
  return [NSString stringWithFormat:@"%d.%d.%d.%d", CHROME_VERSION_MAJOR, CHROME_VERSION_MINOR, CHROME_VERSION_BUILD, CHROME_VERSION_PATCH];
}
- (BOOL)sendAutomationMessage:(NSString *)message {
  NSAssert(NSThread.isMainThread, @"Automation requires the main thread");
  if (!browser_ || _closing || _closed || !self.automationMessageHandler) return NO;
  if (!automationRegistration_) {
    automationRegistration_ = browser_->GetHost()->AddDevToolsMessageObserver(new AutomationObserver(self));
  }
  NSData *data = [message dataUsingEncoding:NSUTF8StringEncoding];
  if (!data || data.length > 4 * 1024 * 1024) return NO;
  return browser_->GetHost()->SendDevToolsMessage(data.bytes, data.length);
}
- (void)detachAutomation {
  self.automationMessageHandler = nil;
  if (automationRegistration_ && browser_) {
    // Observer removal alone leaves CEF's domains enabled. Reset our domains so
    // the next invocation receives fresh main-world execution contexts.
    for (NSString *identifier in _automationScripts) {
      auto params = CefDictionaryValue::Create(); params->SetString("identifier", Cef(identifier));
      browser_->GetHost()->ExecuteDevToolsMethod(0, "Page.removeScriptToEvaluateOnNewDocument", params);
    }
    [_automationScripts removeAllObjects];
    for (const char *method : {"Runtime.disable", "Page.disable", "Network.disable", "Log.disable", "Inspector.disable"})
      browser_->GetHost()->ExecuteDevToolsMethod(0, method, nullptr);
    auto params = CefDictionaryValue::Create(); params->SetBool("autoAttach", false); params->SetBool("waitForDebuggerOnStart", false); params->SetBool("flatten", true);
    browser_->GetHost()->ExecuteDevToolsMethod(0, "Target.setAutoAttach", params);
    params = CefDictionaryValue::Create(); params->SetBool("enabled", false);
    browser_->GetHost()->ExecuteDevToolsMethod(0, "Page.setInterceptFileChooserDialog", params);
    browser_->GetHost()->ExecuteDevToolsMethod(0, "Page.setLifecycleEventsEnabled", params);
  }
  automationRegistration_ = nullptr;
  std::vector<CefRefPtr<CefDownloadItemCallback>> callbacks;
  for (const auto &entry : automationDownloadCallbacks_) callbacks.push_back(entry.second);
  automationDownloadCallbacks_.clear();
  for (const auto &callback : callbacks) callback->Cancel();
}
- (NSArray<NSDictionary *> *)automationDownloads {
  NSMutableArray *result = [NSMutableArray new];
  for (NSDictionary *receipt in _downloads.allValues) {
    NSMutableDictionary *safe = [receipt mutableCopy]; [safe removeObjectForKey:@"path"]; [result addObject:safe];
  }
  return result;
}
- (NSDictionary *)readAutomationDownload:(NSString *)identifier offset:(NSUInteger)offset {
  for (NSDictionary *receipt in _downloads.allValues) {
    if (![receipt[@"id"] isEqualToString:identifier] || ![receipt[@"status"] isEqualToString:@"complete"]) continue;
    if (offset > [receipt[@"bytes"] unsignedLongLongValue]) return nil;
    NSFileHandle *file = [NSFileHandle fileHandleForReadingAtPath:receipt[@"path"]];
    if (!file) return nil;
    [file seekToFileOffset:offset]; NSData *data = [file readDataOfLength:384 * 1024]; [file closeFile];
    return @{@"id":identifier,@"name":receipt[@"name"],@"mimeType":receipt[@"mimeType"],@"offset":@(offset),@"nextOffset":@(offset+data.length),@"totalBytes":receipt[@"bytes"],@"data":[data base64EncodedStringWithOptions:0]};
  }
  return nil;
}
- (void)dealloc {
  if (_downloadDirectory) [NSFileManager.defaultManager removeItemAtPath:_downloadDirectory error:nil];
}
- (instancetype)init {
  if ((self = [super init])) {
    _view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 800, 600)];
    _url = @"about:blank"; _title = @"New tab";
    _downloads = [NSMutableDictionary new];
    _automationScripts = [NSMutableSet new];
    client_ = new BrowserClient(self);
  }
  return self;
}
- (void)changed { if (!_closed) [_delegate browserPageDidChange:self]; }
- (void)loadURL:(NSString *)url {
  NSAssert(NSThread.isMainThread, @"Browser operations require the main thread");
  if (_closed || _closing || !AllowedURL(url)) return;
  _url = url; [self changed];
  if (browser_) { browser_->GetMainFrame()->LoadURL(Cef(url)); return; }
  // Before its browser exists, a page keeps the latest address: Chromium may
  // still be starting, or creating this browser.
  _pendingURL = [url copy];
  if (!_started && [WMBrowserRuntime sharedRuntime].running) [self createBrowser];
}
- (void)createBrowser {
  if (_started || _closed || _closing || !_pendingURL) return;
  _started = YES;
  NSString *url = _pendingURL;
  _pendingURL = nil;
  CefWindowInfo window;
  window.SetAsChild((__bridge void *)_view, CefRect(0, 0, _view.bounds.size.width, _view.bounds.size.height));
  window.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
  CefBrowserSettings settings;
  if (!CefBrowserHost::CreateBrowser(window, client_, Cef(url), settings, nullptr, nullptr))
    [self failToStart:@"Chromium could not create a browser tab."];
}
- (void)failToStart:(NSString *)message {
  if (_closed) return;
  _closed = YES;
  client_ = nullptr;
  [_delegate browserPage:self showMessage:message];
  [_delegate browserPageDidClose:self];
  [[WMBrowserRuntime sharedRuntime] pageClosed:self];
}
- (BOOL)ready { return browser_ != nullptr && !_closing && !_closed; }
- (void)goBack { if (browser_ && !_closing) browser_->GoBack(); }
- (void)goForward { if (browser_ && !_closing) browser_->GoForward(); }
- (void)reload { if (browser_ && !_closing) browser_->Reload(); }
- (void)stop { if (browser_ && !_closing) browser_->StopLoad(); }
- (void)find:(NSString *)text forward:(BOOL)forward next:(BOOL)next {
  if (browser_ && !_closing) browser_->GetHost()->Find(Cef(text), forward, false, next);
}
- (void)stopFinding { if (browser_ && !_closing) browser_->GetHost()->StopFinding(true); }
- (NSArray<NSString *> *)passwordUsernames {
  // Parsing the address needs Chromium, which may still be starting.
  if (!browser_) return @[];
  NSString *origin = PasswordOrigin(_url);
  if (!origin || !_delegate) return @[];
  return [[_delegate browserPage:self passwordsForOrigin:origin] valueForKey:@"username"] ?: @[];
}
- (void)fillPasswordForUsername:(NSString *)username {
  if (!browser_ || _closing) return;
  auto frame = browser_->GetMainFrame();
  NSString *origin = PasswordOrigin(String(frame->GetURL()));
  if (!origin) return;
  for (NSDictionary *credential in [_delegate browserPage:self passwordsForOrigin:origin]) {
    if (![credential[@"username"] isEqualToString:username]) continue;
    auto message = CefProcessMessage::Create("WovenPasswordFill");
    auto args = message->GetArgumentList();
    args->SetString(0, Cef(origin)); args->SetString(1, Cef(username));
    args->SetString(2, Cef(credential[@"password"]));
    frame->SendProcessMessage(PID_RENDERER, message);
    break;
  }
}
- (void)acceptPasswordOffer {
  if (!_offeredPassword || !_passwordOfferOrigin || _closing) return;
  NSString *error = [_delegate browserPage:self saveUsername:_offeredUsername
    password:_offeredPassword origin:_passwordOfferOrigin];
  if (error) { _errorMessage = error; [self changed]; return; }
  [self dismissPasswordOffer];
}
- (void)dismissPasswordOffer {
  _offeredUsername = nil; _offeredPassword = nil;
  _passwordOfferOrigin = nil; _passwordOfferTitle = nil;
  [self changed];
}
- (void)close {
  NSAssert(NSThread.isMainThread, @"Browser operations require the main thread");
  if (_closed || _closing) return;
  // Retain the owner until OnBeforeClose, including unload confirmation.
  _closing = YES;
  [self dismissPasswordOffer];
  if (browser_) { browser_->GetHost()->CloseBrowser(false); return; }
  if (!_started) {
    _closed = YES; client_ = nullptr;
    [_delegate browserPageDidClose:self];
    [[WMBrowserRuntime sharedRuntime] pageClosed:self];
  }
}
@end

// An empty cache path is CEF's in-memory (off-the-record) profile. Give it a
// separate installation root too, so it never touches the saved profile's files.
struct BrowserStorage {
  NSString *root;
  NSString *cache;
  BOOL persistSessionCookies;
};
static BrowserStorage BrowserStorageForProfile(NSString *savedPath, NSString *temporaryRoot) {
  return {savedPath ?: temporaryRoot,
    savedPath ? [savedPath stringByAppendingPathComponent:@"Default"] : @"", savedPath != nil};
}

@implementation WMBrowserRuntime
+ (void)prepareApplication {
  [WMBrowserApplication sharedApplication];
  // After an install or update, macOS checks the framework file the first
  // time it is loaded, which takes about a second. Have it checked once the
  // app has launched, so a first tab starts without that wait. This loads
  // nothing and starts no process.
  NSString *framework = FrameworkPath();
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
    CheckFramework(framework);
  });
}
+ (instancetype)sharedRuntime {
  static WMBrowserRuntime *runtime;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ runtime = [WMBrowserRuntime new]; runtime.pages = [NSMutableSet new]; });
  return runtime;
}
- (BOOL)startWithProfilePath:(NSString *)path error:(NSError **)error {
  NSAssert(NSThread.isMainThread, @"CEF initialization requires the main thread");
  // Swift installs a process-wide policy before entering CEF. Refuse an
  // unguarded entry point rather than allowing an asynchronous system prompt.
  Boolean interactive = true;
  if (SecKeychainGetUserInteractionAllowed(&interactive) != errSecSuccess || interactive) {
    if (error) *error = [NSError errorWithDomain:@"WovenBrowser" code:2 userInfo:@{
      NSLocalizedDescriptionKey: @"The browser could not start without system credential prompts. Restart Woven Matter and try again."}];
    return NO;
  }
  if (_running || _starting) return YES;
  NSString *failure = nil;
  if (_stopping) failure = @"The browser is shutting down.";
  else if (![NSApp conformsToProtocol:@protocol(CefAppProtocol)])
    failure = @"The browser requires Woven Matter's native application event loop.";
  if (failure) {
    if (error) *error = [NSError errorWithDomain:@"WovenBrowser" code:1 userInfo:@{NSLocalizedDescriptionKey:failure}];
    return NO;
  }
  // Loading Chromium's framework can take over a second, so it loads off the
  // main thread; pages made meanwhile wait for it. CefInitialize must run on
  // the main thread, about 50 ms: it waits until the window has drawn what
  // this run loop pass changed, so a new tab is on screen first.
  _starting = YES;
  NSString *profile = [path copy];
  [self loadFramework:^(BOOL loaded) {
    // Not repeating: the run loop invalidates it after this call. Invalidating
    // it here would release this block, and what it holds, while it runs.
    CFRunLoopObserverRef observer = CFRunLoopObserverCreateWithHandler(nullptr, kCFRunLoopBeforeWaiting, false,
        AfterCoreAnimationCommit, ^(CFRunLoopObserverRef, CFRunLoopActivity) {
      [self finishStartWithProfilePath:profile loaded:loaded];
    });
    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, kCFRunLoopCommonModes);
    CFRelease(observer);
    CFRunLoopWakeUp(CFRunLoopGetMain());
  }];
  return YES;
}
// Loads the framework once, off the main thread; completion runs on the main thread.
- (void)loadFramework:(void (^)(BOOL loaded))completion {
  if (loader_) { completion(YES); return; }
  if (!_frameworkWaiters) _frameworkWaiters = [NSMutableArray new];
  [_frameworkWaiters addObject:[completion copy]];
  if (_loadingFramework) return;
  _loadingFramework = YES;
  NSString *framework = FrameworkPath();
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    CheckFramework(framework);
    auto loader = std::make_unique<CefScopedLibraryLoader>();
    CefScopedLibraryLoader *loaded = loader->LoadInMain() ? loader.release() : nullptr;
    // Not the main dispatch queue: a quitting app's nested run loop may hold it.
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
      self.loadingFramework = NO;
      if (loaded) self->loader_.reset(loaded);
      NSArray<void (^)(BOOL)> *waiters = self.frameworkWaiters;
      self.frameworkWaiters = nil;
      for (void (^waiter)(BOOL) in waiters) waiter(loaded != nullptr);
    });
    CFRunLoopWakeUp(CFRunLoopGetMain());
  });
}
- (void)finishStartWithProfilePath:(NSString *)path loaded:(BOOL)loaded {
  if (!_starting) return;
  _starting = NO;
  // Quit or an update closed this start's pages; the next page starts again.
  if (_stopping) return;
  NSString *failure = loaded ? nil : @"The bundled Chromium framework could not be loaded.";
  if (!failure) {
    const char *executable = NSBundle.mainBundle.executablePath.UTF8String;
#if defined(WOVEN_BROWSER_TESTING)
    // Only the standalone synthetic fixture is compiled with this definition.
    // Shipping code cannot select a mock key or a different browser profile.
    char mock[] = "--use-mock-keychain";
    char *argv[] = {const_cast<char *>(executable), mock, nullptr};
    const int argc = 2;
#else
    char *argv[] = {const_cast<char *>(executable), nullptr};
    const int argc = 1;
#endif
    CefSettings settings;
    settings.external_message_pump = true;
    settings.log_severity = LOGSEVERITY_WARNING;
    NSString *temporaryRoot = [NSTemporaryDirectory() stringByAppendingPathComponent:
      [@"wovenmatter-browser-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    self.temporaryProfileRoot = path ? nil : temporaryRoot;
    auto storage = BrowserStorageForProfile(path, temporaryRoot);
    settings.persist_session_cookies = storage.persistSessionCookies;
    CefString(&settings.root_cache_path) = Cef(storage.root);
    CefString(&settings.cache_path) = Cef(storage.cache);
    CefString(&settings.log_file) = Cef([storage.root stringByAppendingPathComponent:@"chromium.log"]);
    app_ = new BrowserApp;
    _running = CefInitialize(CefMainArgs(argc, argv), settings, app_, nullptr);
    if (!_running) failure = @"Chromium could not initialize its browser profile.";
    else {
      CefString preferenceError;
      auto enabled = CefValue::Create(); enabled->SetBool(true);
      auto context = CefRequestContext::GetGlobalContext();
      context->SetPreference("credentials_enable_service", enabled, preferenceError);
      context->SetPreference("profile.password_manager_enabled", enabled, preferenceError);
      [self schedulePump:0];
    }
  }
  for (WMBrowserPage *page in _pages.allObjects) {
    if (failure) [page failToStart:failure];
    else [page createBrowser];
  }
}
- (WMBrowserPage *)createPage {
  NSAssert(NSThread.isMainThread, @"Browser operations require the main thread");
  if ((!_running && !_starting) || _stopping) return nil;
  WMBrowserPage *page = [WMBrowserPage new]; [_pages addObject:page];
  [self schedulePump:0];
  return page;
}
- (void)schedulePump:(int64_t)delay {
  [self armPump:MIN(33, MAX(0, delay)) / 1000.0];
}
- (void)armPump:(NSTimeInterval)seconds {
  if (!_running) return;
  NSDate *date = [NSDate dateWithTimeIntervalSinceNow:seconds];
  if (_pumpTimer && [_pumpTimer.fireDate compare:date] != NSOrderedDescending) return;
  [_pumpTimer invalidate];
  __weak WMBrowserRuntime *weakSelf = self;
  _pumpTimer = [[NSTimer alloc] initWithFireDate:date interval:0 repeats:NO block:^(NSTimer *) {
    WMBrowserRuntime *runtime = weakSelf;
    runtime.pumpTimer = nil;
    if (!runtime.running) return;
    if (runtime.pumping) { [runtime schedulePump:1]; return; }
    runtime.pumping = YES;
    CefDoMessageLoopWork();
    runtime.pumping = NO;
    // CEF's reference external pump caps idle waits at 30 Hz. A time-sliced
    // pump can end with work pending and no OnScheduleMessagePumpWork to come,
    // so callbacks alone can stall CEF for good. The pump never stops while
    // CEF runs; with no pages it only checks once a second. Earliest-deadline
    // scheduling avoids duplicate timers.
    [runtime armPump:runtime.pages.count || runtime.stopping ? 0.033 : 1];
  }];
  [NSRunLoop.mainRunLoop addTimer:_pumpTimer forMode:NSRunLoopCommonModes];
}
- (void)pageClosed:(WMBrowserPage *)page {
  [_pages removeObject:page];
  [self finishShutdownIfReady];
}
- (void)shutdownWithCompletion:(void (^)(BOOL))completion {
  if (_shutdownCompletion) { completion(NO); return; }
  _shutdownRequested = YES;
  [self prepareForTerminationWithCompletion:completion];
}
- (void)prepareForTerminationWithCompletion:(void (^)(BOOL))completion {
  NSAssert(NSThread.isMainThread, @"Browser operations require the main thread");
  // A second request must not replace an in-flight continuation.
  if (_shutdownCompletion) { completion(NO); return; }
  _stopping = YES;
  if (!_running) {
    // Pages waiting for Chromium to start have no browser to unload.
    for (WMBrowserPage *page in _pages.allObjects) [page close];
    completion(YES);
    return;
  }
  _shutdownCompletion = [completion copy];
  for (WMBrowserPage *page in _pages.allObjects) {
    [page close];
  }
  [self schedulePump:0];
  [self finishShutdownIfReady];
}
- (void)cancelPreparedTermination {
  if (!_shutdownRequested) [self cancelShutdown];
}
- (void)cancelShutdown {
  if (!_stopping) return;
  _stopping = NO;
  _shutdownRequested = NO;
  void (^completion)(BOOL) = _shutdownCompletion;
  _shutdownCompletion = nil;
  if (completion) completion(NO);
}
- (void)finishShutdownIfReady {
  if (!_stopping || _pages.count || !_running) return;
  // Never call CefShutdown inside a CEF callback or CefDoMessageLoopWork.
  CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
    if (!self.stopping || !self.running || self.pages.count) return;
    if (self.pumping) {
      // Common modes: AppKit's deferred-quit loop does not run the default mode.
      NSTimer *retry = [NSTimer timerWithTimeInterval:0.01 repeats:NO block:^(NSTimer *) {
        [self finishShutdownIfReady];
      }];
      [NSRunLoop.mainRunLoop addTimer:retry forMode:NSRunLoopCommonModes];
      return;
    }
    if (self.shutdownRequested) {
      [self.pumpTimer invalidate]; self.pumpTimer = nil;
      self.running = NO;
      CefShutdown();
      self->app_ = nullptr;
      self->loader_.reset();
      if (self.temporaryProfileRoot) {
        [NSFileManager.defaultManager removeItemAtPath:self.temporaryProfileRoot error:nil];
        self.temporaryProfileRoot = nil;
      }
    }
    void (^completion)(BOOL) = self.shutdownCompletion;
    self.shutdownCompletion = nil;
    if (completion) completion(YES);
  });
  CFRunLoopWakeUp(CFRunLoopGetMain());
}
@end
