#import "WMBrowserBridge.h"
#include "include/cef_app.h"
#include "include/cef_application_mac.h"
#include "include/cef_browser.h"
#include "include/cef_devtools_message_observer.h"
#include "include/cef_version.h"
#include "include/cef_client.h"
#include "include/cef_cookie.h"
#include "include/cef_parser.h"
#include "include/cef_task.h"
#include "include/wrapper/cef_helpers.h"
#include "include/wrapper/cef_message_router.h"
#import <Security/Security.h>
#include "include/wrapper/cef_library_loader.h"
#include <fcntl.h>
#include <mach-o/loader.h>
#include <sys/stat.h>
#include <unistd.h>
#include <memory>
#include <map>
#include <set>
#include <string>
#include <vector>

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

// Chromium embeds its viewer in a child frame, then loads a private stream
// under it. The tab, popups and ordinary links never need extension URLs.
static NSString *const PDFViewerRoot = @"chrome-extension://mhjfbmdgcfjbbpaeojofohoefgiehjai/";
static bool AllowedNavigation(NSString *url, CefRefPtr<CefFrame> frame) {
  if (AllowedURL(url)) return true;
  if (frame->IsMain() || ![url hasPrefix:PDFViewerRoot]) return false;
  static NSString *const PDFViewer = [PDFViewerRoot stringByAppendingString:@"index.html"];
  auto parent = frame->GetParent();
  if (!parent) return false;
  NSString *parentURL = String(parent->GetURL());
  // Chromium verifies the PDF stream belongs to this embedding document.
  if ([url isEqualToString:PDFViewer]) return AllowedURL(parentURL);
  return [parentURL isEqualToString:PDFViewer] &&
      [[NSUUID alloc] initWithUUIDString:[url substringFromIndex:PDFViewerRoot.length]] != nil;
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

// Finds the code signature of a thin 64-bit Mach-O. Anything else, or any
// field that does not fit the file, gives NO: the check is then skipped.
static BOOL CodeSignature(int file, off_t size, fsignatures_t *signature) {
  mach_header_64 header;
  if (size < (off_t)sizeof header || pread(file, &header, sizeof header, 0) != sizeof header) return NO;
  if (header.magic != MH_MAGIC_64 || header.sizeofcmds > (1 << 20) ||
      header.sizeofcmds > size - (off_t)sizeof header) return NO;
  std::vector<uint8_t> commands(header.sizeofcmds);
  if (pread(file, commands.data(), commands.size(), sizeof header) != (ssize_t)commands.size()) return NO;
  size_t offset = 0;
  for (uint32_t index = 0; index < header.ncmds; ++index) {
    load_command command;
    if (commands.size() - offset < sizeof command) return NO;
    memcpy(&command, commands.data() + offset, sizeof command);
    if (command.cmdsize < sizeof command || command.cmdsize % 8 || command.cmdsize > commands.size() - offset) return NO;
    if (command.cmd == LC_CODE_SIGNATURE) {
      linkedit_data_command code;
      if (command.cmdsize < sizeof code) return NO;
      memcpy(&code, commands.data() + offset, sizeof code);
      if (!code.datasize || (off_t)code.dataoff + code.datasize > size) return NO;
      *signature = {.fs_file_start = 0, .fs_blob_start = (void *)(uintptr_t)code.dataoff, .fs_blob_size = code.datasize};
      return YES;
    }
    offset += command.cmdsize;
  }
  return NO;
}
// The first load of a newly installed framework waits over a second while
// macOS checks the file, and dyld holds its lock all that time; the main
// thread takes that lock too (AppKit asks dyld about every new view). Asking
// for the same check first, as dyld does (attach the code signature, then
// validate the library), leaves the load short. This loads nothing, and both
// results are ignored: the real load still goes through dyld's own checks.
static void CheckFramework(NSString *path) {
  int file = open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
  if (file < 0) return;
  struct stat info;
  fsignatures_t signature;
  if (fstat(file, &info) == 0 && CodeSignature(file, info.st_size, &signature)) {
    fcntl(file, F_ADDFILESIGS_RETURN, &signature);
    char message[256] = {0};
    fchecklv_t check = {.lv_file_start = 0, .lv_error_message_size = sizeof message, .lv_error_message = message};
    fcntl(file, F_CHECK_LV, &check);
  }
  close(file);
}
// The binary CefScopedLibraryLoader::LoadInMain loads.
static NSString *FrameworkPath() {
  return [NSBundle.mainBundle.privateFrameworksPath
      stringByAppendingPathComponent:@"Chromium Embedded Framework.framework/Chromium Embedded Framework"];
}
// Core Animation's commit observer runs before waiting at this order.
static const CFIndex AfterCoreAnimationCommit = 2000001;
// The check runs once per process, on one queue: the check soon after launch
// and a first start share it. A start waiting behind the launch check raises
// its priority. `then` runs on the main thread.
static void CheckFrameworkOnce(qos_class_t priority, int64_t delay, void (^then)(void)) {
  static dispatch_queue_t queue = dispatch_queue_create("wovenmatter.browser.framework-check", DISPATCH_QUEUE_SERIAL);
  static BOOL checked = NO; // Only read and written on the queue.
  NSString *framework = FrameworkPath();
  dispatch_block_t block = dispatch_block_create_with_qos_class(DISPATCH_BLOCK_ENFORCE_QOS_CLASS, priority, 0, ^{
    if (!checked) { CheckFramework(framework); checked = YES; }
    if (!then) return;
    // Not the main dispatch queue: a quitting app's nested run loop may hold it.
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, then);
    CFRunLoopWakeUp(CFRunLoopGetMain());
  });
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay), queue, block);
}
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
@property(nonatomic, readwrite, nullable) NSString *failureReason;
@property(nonatomic) BOOL started;
@property(nonatomic, readwrite) BOOL closing;
// The address to open once Chromium runs and this page's browser exists.
@property(nonatomic, copy) NSString *pendingURL;
// The person's own navigation in this page is under way; it may take focus.
@property(nonatomic) BOOL navigationTakesFocus;
// The browser exists and its first address is queued to load; until then
// addresses stay pending, as before the browser existed.
@property(nonatomic) BOOL firstLoadQueued;
@property(nonatomic) BOOL pendingTakesFocus;
// What had the keyboard when the pending address was submitted.
@property(nonatomic, weak) NSResponder *pendingFocusOwner;
@property(nonatomic, weak) WMBrowserRuntime *runtime;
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
- (void)loadPendingURL;
- (void)failToStart:(NSString *)message;
@end
@interface WMBrowserRuntime () {
  std::unique_ptr<CefScopedLibraryLoader> loader_;
  CefRefPtr<CefApp> app_;
  // Each other machine's profile, by machine; set in `loopbackReady` once
  // Chromium has initialized it and its proxy is in place.
  std::map<std::string, CefRefPtr<CefRequestContext>> loopbackContexts_;
  std::map<std::string, bool> loopbackReady_;
  // Each profile's shared sign-ins, by machine ("" for this Mac's): absent
  // until its import starts, `CookiesImporting` during it, then `CookiesReady`.
  std::map<std::string, int> cookieState_;
}
@property(nonatomic) NSMutableDictionary<NSString *, NSNumber *> *loopbackPorts;
@property(nonatomic) NSMutableSet<WMBrowserPage *> *pages;
@property(nonatomic) NSTimer *pumpTimer;
@property(nonatomic) BOOL running;
@property(nonatomic) BOOL starting;
// Inside CefInitialize, which may run a nested run loop.
@property(nonatomic) BOOL initializing;
@property(nonatomic, copy) NSString *startingProfilePath;
// Chromium cannot initialize twice in one process; this is why it failed.
@property(nonatomic, copy) NSString *finalFailure;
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
- (void)afterDrawing:(void (^)(void))step;
- (void)loadFramework;
- (void)initializeChromium;
- (void)failStart:(NSString *)message;
- (CefRefPtr<CefRequestContext>)loopbackContextForMachine:(NSString *)machine;
- (void)loopbackContextInitialized:(NSString *)machine;
- (BOOL)cookiesReadyForMachine:(nullable NSString *)machine;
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
  // CefInitialize can run a nested loop too, and a quit answered later would
  // wait for it while it waits for AppKit's termination loop.
  if ([WMBrowserRuntime sharedRuntime].pumping || [WMBrowserRuntime sharedRuntime].initializing) {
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

// What pages see as the preferred color scheme. Alloy-style browsers ignore
// the request context's Chrome color scheme, so each tab emulates it. The
// emulation lasts for the tab, across navigations and processes.
static void ApplyColorScheme(CefRefPtr<CefBrowser> browser, BOOL dark) {
  auto feature = CefDictionaryValue::Create();
  feature->SetString("name", "prefers-color-scheme");
  feature->SetString("value", dark ? "dark" : "light");
  auto features = CefListValue::Create();
  features->SetDictionary(0, feature);
  auto params = CefDictionaryValue::Create();
  params->SetList("features", features);
  browser->GetHost()->ExecuteDevToolsMethod(0, "Emulation.setEmulatedMedia", params);
}

// Sends a profile's loopback, and nothing else, through the proxy on `port`.
// Chromium never proxies loopback unless `<-loopback>` takes away its
// implicit bypass; the later rule wins, so `*` keeps every other host direct.
static bool ApplyLoopbackProxy(CefRefPtr<CefRequestContext> context, NSInteger port) {
  auto proxy = CefDictionaryValue::Create();
  proxy->SetString("mode", "fixed_servers");
  proxy->SetString("server", Cef([NSString stringWithFormat:@"socks5://127.0.0.1:%ld", (long)port]));
  proxy->SetString("bypass_list", "*;<-loopback>");
  auto value = CefValue::Create();
  value->SetDictionary(proxy);
  CefString error;
  return context->SetPreference("proxy", value, error);
}

// Tells the runtime when another machine's profile is ready for its proxy.
class LoopbackContextHandler final : public CefRequestContextHandler {
 public:
  explicit LoopbackContextHandler(NSString *machine) : machine_([machine copy]) {}
  void OnRequestContextInitialized(CefRefPtr<CefRequestContext>) override {
    NSString *machine = machine_;
    // Outside this callback, as pages are created from there.
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
      [[WMBrowserRuntime sharedRuntime] loopbackContextInitialized:machine];
    });
    CFRunLoopWakeUp(CFRunLoopGetMain());
  }
 private:
  NSString *machine_;
  IMPLEMENT_REFCOUNTING(LoopbackContextHandler);
};

// Cookies cross the bridge as dictionaries; CEF keeps times as microseconds
// since 1601.
static const double WindowsEpochOffset = 11644473600.0;
enum { CookiesImporting = 1, CookiesReady = 2 };
static NSDictionary *CookieDictionary(const CefCookie &cookie) {
  NSMutableDictionary *result = [@{
    @"name": String(CefString(&cookie.name)), @"value": String(CefString(&cookie.value)),
    @"domain": String(CefString(&cookie.domain)), @"path": String(CefString(&cookie.path)),
    @"secure": @(cookie.secure != 0), @"httpOnly": @(cookie.httponly != 0),
    @"sameSite": @((int)cookie.same_site), @"priority": @((int)cookie.priority),
  } mutableCopy];
  if (cookie.has_expires) result[@"expires"] = @((double)cookie.expires.val / 1e6 - WindowsEpochOffset);
  return result;
}
static NSString *CookieText(NSDictionary *cookie, NSString *key) {
  id value = cookie[key];
  return [value isKindOfClass:NSString.class] ? value : nil;
}
// The address a cookie is set for: its host, over HTTPS when it is secure.
static bool CefCookieFromDictionary(NSDictionary *source, CefCookie &cookie, CefString &url) {
  NSString *name = CookieText(source, @"name"), *value = CookieText(source, @"value");
  NSString *domain = CookieText(source, @"domain"), *path = CookieText(source, @"path");
  if (!name || !value || !domain || !path) return false;
  NSString *host = [domain hasPrefix:@"."] ? [domain substringFromIndex:1] : domain;
  if (!host.length) return false;
  BOOL secure = [source[@"secure"] boolValue];
  CefString(&cookie.name) = Cef(name);
  CefString(&cookie.value) = Cef(value);
  // An empty domain makes a host-only cookie, as one without a leading dot is.
  if ([domain hasPrefix:@"."]) CefString(&cookie.domain) = Cef(domain);
  CefString(&cookie.path) = Cef(path.length ? path : @"/");
  cookie.secure = secure;
  cookie.httponly = [source[@"httpOnly"] boolValue];
  cookie.same_site = (cef_cookie_same_site_t)[source[@"sameSite"] intValue];
  cookie.priority = (cef_cookie_priority_t)[source[@"priority"] intValue];
  if (NSNumber *expires = source[@"expires"]) {
    cookie.has_expires = 1;
    cookie.expires.val = (int64_t)((expires.doubleValue + WindowsEpochOffset) * 1e6);
  }
  url = Cef([NSString stringWithFormat:@"%@://%@%@", secure ? @"https" : @"http", host, path.length ? path : @"/"]);
  return true;
}
static std::string CookieKey(NSString *domain, NSString *path, NSString *name) {
  return std::string((domain ?: @"").lowercaseString.UTF8String) + '\0' + (path ?: @"").UTF8String + '\0' + (name ?: @"").UTF8String;
}
// Runs `done` on the main thread, outside the CEF callback.
static void OnMain(dispatch_block_t done) {
  CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, done);
  CFRunLoopWakeUp(CFRunLoopGetMain());
}
class CookieSetCallback final : public CefSetCookieCallback {
 public:
  explicit CookieSetCallback(dispatch_block_t done) : done_([done copy]) {}
  void OnComplete(bool) override { if (done_) OnMain(done_); done_ = nil; }
  ~CookieSetCallback() override { if (done_) OnMain(done_); }
 private:
  dispatch_block_t done_;
  IMPLEMENT_REFCOUNTING(CookieSetCallback);
};
// Collects a profile's cookies; CEF releases it once it has visited them all,
// or at once when there are none.
class CookieReader final : public CefCookieVisitor {
 public:
  explicit CookieReader(void (^done)(NSArray *)) : done_([done copy]), cookies_([NSMutableArray new]) {}
  bool Visit(const CefCookie &cookie, int, int, bool &) override {
    [cookies_ addObject:CookieDictionary(cookie)];
    return true;
  }
  ~CookieReader() override {
    NSArray *cookies = cookies_;
    void (^done)(NSArray *) = done_;
    OnMain(^{ done(cookies); });
  }
 private:
  void (^done_)(NSArray *);
  NSMutableArray *cookies_;
  IMPLEMENT_REFCOUNTING(CookieReader);
};
// Deletes the cookies named by domain, path and name.
class CookieRemover final : public CefCookieVisitor {
 public:
  explicit CookieRemover(std::set<std::string> keys) : keys_(std::move(keys)) {}
  bool Visit(const CefCookie &cookie, int, int, bool &deleteCookie) override {
    deleteCookie = keys_.count(CookieKey(String(CefString(&cookie.domain)), String(CefString(&cookie.path)),
                                         String(CefString(&cookie.name)))) > 0;
    return true;
  }
 private:
  std::set<std::string> keys_;
  IMPLEMENT_REFCOUNTING(CookieRemover);
};

// Loads a page's pending address in a later CEF task: CEF defers a load asked
// for inside OnAfterCreated to a task that could otherwise run after, and
// replace, a newer address.
class PendingLoadTask final : public CefTask {
 public:
  explicit PendingLoadTask(WMBrowserPage *page) : page_(page) {}
  void Execute() override { [page_ loadPendingURL]; }
 private:
  __weak WMBrowserPage *page_;
  IMPLEMENT_REFCOUNTING(PendingLoadTask);
};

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

// Menu actions and Chromium's open-in-new-tab requests share the opener's
// machine, tab limit and URL policy through the workspace delegate.
static void OpenInTab(WMBrowserPage *page, NSString *url, BOOL inBackground) {
  if (!page || page.closing || page.closed || !AllowedURL(url)) return;
  WMBrowserPage *tab = [page.delegate browserPage:page createPopup:url inBackground:inBackground];
  tab.popup = YES;
  [tab loadURL:url];
}

enum BrowserMenuCommand {
  OpenLink = MENU_ID_USER_FIRST, SaveLink, CopyLink,
  OpenMedia, SaveMedia, CopyMediaAddress, CopyImage, CopyPageAddress, SearchSelection
};

static bool WebAddress(NSString *url) {
  return [url hasPrefix:@"https://"] || [url hasPrefix:@"http://"];
}

// Defer navigation until Chromium has cancelled the new window. A script
// opening a popup on its own must never replace the person's preview.
static bool FollowInPreview(WMBrowserPage *page, NSString *url, bool userGesture) {
  if (!page.opensLinksInPlace || !userGesture || !WebAddress(url) || !AllowedURL(url)) return false;
  dispatch_async(dispatch_get_main_queue(), ^{ [page loadURL:url]; });
  return true;
}

static bool MediaAddress(NSString *url) {
  return WebAddress(url) || [url hasPrefix:@"data:image/"] || [url hasPrefix:@"blob:"];
}

static void CopyAddress(NSString *url) {
  if (!url.length) return;
  NSPasteboard *board = NSPasteboard.generalPasteboard;
  [board clearContents];
  [board setString:url forType:NSPasteboardTypeString];
}

// CEF exposes the image URL, not the painted bitmap. Ask the tab's renderer
// for it again, using its cache and cookies. An expired URL can fail. Leave
// a more recent copy alone if the image arrives late.
class ImageCopy final : public CefDownloadImageCallback {
 public:
  ImageCopy(WMBrowserPage *page, NSPasteboard *board)
      : page_(page), board_(board), change_(board.changeCount) {}
  void OnDownloadImageFinished(const CefString &, int, CefRefPtr<CefImage> image) override {
    WMBrowserPage *page = page_;
    if (!page || page.closing || page.closed || board_.changeCount != change_) return;
    int width, height;
    auto png = image ? image->GetAsPNG(1, true, width, height) : nullptr;
    if (png && png->GetSize()) {
      NSData *data = [NSData dataWithBytes:png->GetRawData() length:png->GetSize()];
      [board_ clearContents];
      if ([board_ setData:data forType:NSPasteboardTypePNG]) return;
    }
    [page.delegate browserPage:page showMessage:@"Could not copy this image."];
  }
 private:
  __weak WMBrowserPage *page_;
  NSPasteboard *board_;
  NSInteger change_;
  IMPLEMENT_REFCOUNTING(ImageCopy);
};

static void CopyWebImage(WMBrowserPage *page, const CefString &url, NSPasteboard *board) {
  // Bound the size Chromium decodes for the clipboard. Saving still uses
  // the original file.
  page->browser_->GetHost()->DownloadImage(url, false, 4096, false, new ImageCopy(page, board));
}

class BrowserClient : public CefClient,
                      public CefContextMenuHandler,
                      public CefLifeSpanHandler,
                      public CefDisplayHandler,
                      public CefLoadHandler,
                      public CefRequestHandler,
                      public CefDownloadHandler,
                      public CefJSDialogHandler,
                      public CefFocusHandler,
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
  CefRefPtr<CefContextMenuHandler> GetContextMenuHandler() override { return this; }
  CefRefPtr<CefDownloadHandler> GetDownloadHandler() override { return this; }
  CefRefPtr<CefJSDialogHandler> GetJSDialogHandler() override { return this; }
  CefRefPtr<CefFocusHandler> GetFocusHandler() override { return this; }
  bool OnSetFocus(CefRefPtr<CefBrowser>, FocusSource source) override {
    CEF_REQUIRE_UI_THREAD();
    // Chromium focuses a page whenever its main frame starts loading an
    // address. A page loading on its own, such as one Chromium creates after
    // starting, must not take the keyboard from a field the person is typing
    // in: the address field or a chat's composer. Returning true refuses.
    if (source != FOCUS_SOURCE_NAVIGATION) return false;
    WMBrowserPage *page = page_;
    if (!page || page.closing || !page.view.window) return true;
    if (page.navigationTakesFocus) return false;
    NSResponder *responder = page.view.window.firstResponder;
    return [responder isKindOfClass:NSTextView.class] && ![(NSView *)responder isDescendantOf:page.view];
  }
  void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
    CEF_REQUIRE_UI_THREAD();
    CefMessageRouterConfig config;
    config.js_query_function = "wovenPasswordsQuery";
    config.js_cancel_function = "wovenPasswordsCancel";
    passwords_ = CefMessageRouterBrowserSide::Create(config);
    passwords_->AddHandler(this, false);
    WMBrowserPage *page = page_;
    if (!page) { browser->GetHost()->CloseBrowser(true); return; }
    // Before anything hears of the browser, so no delegate sees the page ready
    // while its first address is still to load.
    if (page.pendingURL && !page.closing) page.firstLoadQueued = YES;
    page->browser_ = browser;
    ApplyColorScheme(browser, page.runtime.darkMode);
    NSView *native = (__bridge NSView *)browser->GetHost()->GetWindowHandle();
    native.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    native.frame = page.view.bounds;
    [page changed];
    if (page.closing) { browser->GetHost()->CloseBrowser(false); return; }
    // The browser is created without an address, so the latest one entered
    // while Chromium started or created it is the only one it loads.
    // If CEF refuses the task, load it here instead (CEF then defers it, as
    // before), so the tab still opens and becomes ready.
    if (page.firstLoadQueued && !CefPostTask(TID_UI, new PendingLoadTask(page))) [page loadPendingURL];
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
    [page.runtime pageClosed:page];
  }
  bool OnBeforePopup(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>, int popupID,
      const CefString &url, const CefString &, WindowOpenDisposition, bool userGesture,
      const CefPopupFeatures &, CefWindowInfo &window,
      CefRefPtr<CefClient> &client, CefBrowserSettings &,
      CefRefPtr<CefDictionaryValue> &, bool *) override {
    CEF_REQUIRE_UI_THREAD();
    WMBrowserPage *page = page_;
    if (!page || page.closing || (!url.empty() && !AllowedURL(String(url)))) return true;
    if (FollowInPreview(page, String(url), userGesture)) return true;
    WMBrowserPage *popup = [page.delegate browserPage:page createPopup:String(url) inBackground:NO];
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
      [page.runtime pageClosed:page];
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
        [page.runtime cancelShutdown];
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
    if (AllowedNavigation(String(request->GetURL()), frame)) return false;
    WMBrowserPage *page = page_;
    [page.delegate browserPage:page showMessage:@"This link requires an external application."];
    return true;
  }
  bool OnOpenURLFromTab(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>,
      const CefString &url, WindowOpenDisposition, bool userGesture) override {
    CEF_REQUIRE_UI_THREAD();
    if (FollowInPreview(page_, String(url), userGesture)) return true;
    OpenInTab(page_, String(url), NO);
    return true;
  }
  void OnBeforeContextMenu(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame>,
      CefRefPtr<CefContextMenuParams> params, CefRefPtr<CefMenuModel> menu) override {
    CEF_REQUIRE_UI_THREAD();
    // Preserve the renderer's own commands and Chromium's editing, password
    // field and spelling behavior, including disabled items.
    if (params->IsCustomMenu() || params->IsEditable()) return;
    // A link can wrap an image. Treat the two targets independently and
    // never use the unfiltered link for navigation or a download.
    NSString *link = String(params->GetLinkUrl());
    NSString *source = String(params->GetSourceUrl());
    NSString *media = nil;
    switch (params->GetMediaType()) {
      case CM_MEDIATYPE_IMAGE: media = @"Image"; break;
      case CM_MEDIATYPE_AUDIO: media = @"Audio"; break;
      case CM_MEDIATYPE_VIDEO: media = @"Video"; break;
      default: break;
    }
    auto selection = params->GetSelectionText();
    bool hasLink = !params->GetUnfilteredLinkUrl().empty();
    bool hasMedia = media && (WebAddress(source) ||
        (params->GetMediaType() == CM_MEDIATYPE_IMAGE && MediaAddress(source)));
    if (!hasLink && !hasMedia && selection.empty()) {
      // Keep CEF's Back, Forward, Print and View Source with their native state.
      int forward = menu->GetIndexOf(MENU_ID_FORWARD);
      if (forward < 0) return;
      bool loading = browser->IsLoading();
      menu->InsertItemAt(forward + 1, loading ? MENU_ID_STOPLOAD : MENU_ID_RELOAD,
                         loading ? "Stop Loading" : "Reload");
      menu->AddSeparator();
      menu->AddItem(CopyPageAddress, "Copy Page URL");
      menu->AddItem(MENU_ID_SELECT_ALL, "Select All");
      return;
    }
    // Group the link, media and selection commands in that order.
    auto copyLabel = selection.empty() ? CefString() : menu->GetLabel(MENU_ID_COPY);
    menu->Clear();
    if (hasLink) {
      if (WebAddress(link)) {
        menu->AddItem(OpenLink, page_.opensLinksInPlace ? "Open Link" : "Open Link in New Tab");
        menu->AddItem(SaveLink, "Save Link As…");
      }
      menu->AddItem(CopyLink, "Copy Link Address");
    }
    if (hasMedia) {
      if (menu->GetCount()) menu->AddSeparator();
      if (WebAddress(source))
        menu->AddItem(OpenMedia, Cef([NSString stringWithFormat:@"Open %@%@", media, page_.opensLinksInPlace ? @"" : @" in New Tab"]));
      if (params->GetMediaType() == CM_MEDIATYPE_IMAGE || (params->GetMediaStateFlags() & CM_MEDIAFLAG_CAN_SAVE))
        menu->AddItem(SaveMedia, Cef([NSString stringWithFormat:@"Save %@ As…", media]));
      if (params->HasImageContents()) menu->AddItem(CopyImage, "Copy Image");
      menu->AddItem(CopyMediaAddress, Cef([NSString stringWithFormat:@"Copy %@ Address", media]));
    }
    if (!selection.empty()) {
      if (menu->GetCount()) menu->AddSeparator();
      menu->AddItem(MENU_ID_COPY, copyLabel);
      if (selection.length() <= 2048) menu->AddItem(SearchSelection, "Search Google for Selection");
    }
  }
  bool OnContextMenuCommand(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame>,
      CefRefPtr<CefContextMenuParams> params, int command, EventFlags) override {
    CEF_REQUIRE_UI_THREAD();
    WMBrowserPage *page = page_;
    if (!page || page.closing || page.closed) return true;
    switch (command) {
      case CopyPageAddress: CopyAddress(page.url); break;
      case CopyLink: CopyAddress(String(params->GetUnfilteredLinkUrl())); break;
      case CopyMediaAddress: CopyAddress(String(params->GetSourceUrl())); break;
      case OpenLink: case OpenMedia: {
        NSString *url = String(command == OpenLink ? params->GetLinkUrl() : params->GetSourceUrl());
        if (WebAddress(url) && !FollowInPreview(page, url, true)) OpenInTab(page, url, YES);
        break;
      }
      case SaveLink: case SaveMedia: {
        auto url = command == SaveLink ? params->GetLinkUrl() : params->GetSourceUrl();
        if (command == SaveLink ? WebAddress(String(url)) : MediaAddress(String(url))) {
          // StartDownload is asynchronous. A concurrent browser tool call
          // must not collect the person's Save As result.
          menuDownloads_.insert(url.ToString());
          browser->GetHost()->StartDownload(url);
        }
        break;
      }
      case CopyImage: {
        auto url = params->GetSourceUrl();
        if (MediaAddress(String(url))) CopyWebImage(page, url, NSPasteboard.generalPasteboard);
        break;
      }
      case SearchSelection:
        [page.delegate browserPage:page searchForText:String(params->GetSelectionText())];
        break;
      default: return false; // CEF executes native commands.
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
    // The original URL survives redirects. Consume one menu request even
    // when automation has already finished.
    auto save = menuDownloads_.find(item->GetOriginalUrl().ToString());
    if (save != menuDownloads_.end()) {
      menuDownloads_.erase(save);
      callback->Continue(CefString(), true);
      return true;
    }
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
  std::multiset<std::string> menuDownloads_;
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
  _url = url;
  if (browser_ && !_firstLoadQueued) {
    [self changed];
    _navigationTakesFocus = YES;
    browser_->GetMainFrame()->LoadURL(Cef(url));
    _navigationTakesFocus = NO;
    return;
  }
  // Before its browser exists, a page keeps the latest address: Chromium may
  // still be starting, or creating this browser. It shows as loading.
  _pendingURL = [url copy];
  _pendingTakesFocus = browser_ != nullptr; // Asked for once the browser exists.
  _pendingFocusOwner = _view.window.firstResponder;
  _loading = ![url isEqualToString:@"about:blank"];
  [self changed];
  if (!_started && _runtime.running) [self createBrowser];
}
- (void)loadPendingURL {
  _firstLoadQueued = NO;
  NSString *url = _pendingURL;
  _pendingURL = nil;
  if (!browser_ || _closing || !url) return;
  // Only if the keyboard has not moved on since the address was submitted.
  _navigationTakesFocus = _pendingTakesFocus && _view.window.firstResponder == _pendingFocusOwner;
  _pendingTakesFocus = NO;
  browser_->GetMainFrame()->LoadURL(Cef(url));
  _navigationTakesFocus = NO;
  [self changed];
}
- (void)createBrowser {
  if (_started || _closed || _closing) return;
  CefRefPtr<CefRequestContext> context;
  // Another machine's page waits for that machine's profile and proxy.
  if (_machine && !(context = [_runtime loopbackContextForMachine:_machine])) return;
  // And for its profile's shared sign-ins.
  if (![_runtime cookiesReadyForMachine:_machine]) return;
  _started = YES;
  CefWindowInfo window;
  window.SetAsChild((__bridge void *)_view, CefRect(0, 0, _view.bounds.size.width, _view.bounds.size.height));
  window.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
  CefBrowserSettings settings;
  if (!CefBrowserHost::CreateBrowser(window, client_, CefString(), settings, nullptr, context))
    [self failToStart:@"Chromium could not create a browser tab."];
}
- (void)failToStart:(NSString *)message {
  if (_closed) return;
  _closed = YES;
  _failureReason = [message copy];
  client_ = nullptr;
  [_delegate browserPage:self showMessage:message];
  [_delegate browserPageDidClose:self];
  [_runtime pageClosed:self];
}
- (BOOL)ready { return browser_ != nullptr && !_firstLoadQueued && !_closing && !_closed; }
- (void)goBack { if (browser_ && !_closing) browser_->GoBack(); }
- (void)goForward { if (browser_ && !_closing) browser_->GoForward(); }
- (void)reload { if (browser_ && !_closing) browser_->Reload(); }
- (void)stop {
  if (_closing) return;
  if (browser_ && !_firstLoadQueued) { browser_->StopLoad(); return; }
  if (!_loading) return;
  // An address still waiting for Chromium: the tab stays blank.
  _pendingURL = @"about:blank"; _url = @"about:blank"; _loading = NO; _pendingTakesFocus = NO;
  [self changed];
}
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
- (void)close { [self closeForcing:NO]; }
- (void)discardPreview { [self closeForcing:YES]; }
- (void)closeForcing:(BOOL)force {
  NSAssert(NSThread.isMainThread, @"Browser operations require the main thread");
  if (_closed || _closing) return;
  // Retain the owner until OnBeforeClose, including unload confirmation.
  _closing = YES;
  [self dismissPasswordOffer];
  // A detached preview has no view to return to if the person chooses Stay.
  if (browser_) { browser_->GetHost()->CloseBrowser(force); return; }
  if (!_started) {
    _closed = YES; client_ = nullptr;
    [_delegate browserPageDidClose:self];
    [_runtime pageClosed:self];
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

#if !defined(WOVEN_BROWSER_STATE_TESTING)
// The state-machine fixture loads no Chromium, so it replaces this step.
static bool InitializeCef(NSString *path, CefRefPtr<CefApp> app, NSString **temporaryProfileRoot) {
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
  *temporaryProfileRoot = path ? nil : temporaryRoot;
  auto storage = BrowserStorageForProfile(path, temporaryRoot);
  settings.persist_session_cookies = storage.persistSessionCookies;
  CefString(&settings.root_cache_path) = Cef(storage.root);
  CefString(&settings.cache_path) = Cef(storage.cache);
  CefString(&settings.log_file) = Cef([storage.root stringByAppendingPathComponent:@"chromium.log"]);
  if (!CefInitialize(CefMainArgs(argc, argv), settings, app, nullptr)) return false;
  CefString preferenceError;
  auto enabled = CefValue::Create(); enabled->SetBool(false);
  auto context = CefRequestContext::GetGlobalContext();
  context->SetPreference("credentials_enable_service", enabled, preferenceError);
  context->SetPreference("profile.password_manager_enabled", enabled, preferenceError);
  return true;
}
#endif

@implementation WMBrowserRuntime
+ (void)prepareApplication {
  [WMBrowserApplication sharedApplication];
  // After an install or update, macOS checks the framework file the first
  // time it is loaded, which takes over a second. Have it checked soon after
  // launch, so a first tab starts without that wait. This loads nothing and
  // starts no process.
  CheckFrameworkOnce(QOS_CLASS_UTILITY, 10 * NSEC_PER_SEC, nil);
}
+ (instancetype)sharedRuntime {
  static WMBrowserRuntime *runtime;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    runtime = [WMBrowserRuntime new];
    runtime.pages = [NSMutableSet new];
    runtime.loopbackPorts = [NSMutableDictionary new];
  });
  return runtime;
}
static BOOL CredentialPromptsBlocked() {
  Boolean interactive = true;
  return SecKeychainGetUserInteractionAllowed(&interactive) == errSecSuccess && !interactive;
}
static NSString *const CredentialPromptFailure =
    @"The browser could not start without system credential prompts. Restart Woven Matter and try again.";
- (BOOL)startWithProfilePath:(NSString *)path error:(NSError **)error {
  NSAssert(NSThread.isMainThread, @"CEF initialization requires the main thread");
  NSString *failure = nil;
  NSInteger code = 1;
  if (_stopping) failure = @"The browser is shutting down.";
  else if (_finalFailure) failure = _finalFailure;
  // Swift installs a process-wide policy before entering CEF. Refuse an
  // unguarded entry point rather than allowing an asynchronous system prompt.
  else if (!CredentialPromptsBlocked()) { failure = CredentialPromptFailure; code = 2; }
  else if (_running || _starting) return YES;
  else if (![NSApp conformsToProtocol:@protocol(CefAppProtocol)])
    failure = @"The browser requires Woven Matter's native application event loop.";
  if (failure) {
    if (error) *error = [NSError errorWithDomain:@"WovenBrowser" code:code userInfo:@{NSLocalizedDescriptionKey:failure}];
    return NO;
  }
  // Only macOS's check of the framework runs off the main thread: dyld's lock
  // would stall the main thread anyway. Loading the framework and
  // CefInitialize, about 50 ms each, run on the main thread in separate run
  // loop passes, each after Core Animation's commit of that pass.
  _starting = YES;
  _startingProfilePath = [path copy];
  void (^load)(void) = ^{ [self afterDrawing:^{ [self loadFramework]; }]; };
  if (loader_) load();
  else CheckFrameworkOnce(QOS_CLASS_USER_INITIATED, 0, load);
  return YES;
}
// Runs `step` from a one-shot before-waiting observer ordered after Core
// Animation's commit observer; asked from such a step, in a later pass. This
// is an observed ordering: it does not promise that a frame was displayed or
// that input was handled in between (nested run loops, occluded windows).
- (void)afterDrawing:(void (^)(void))step {
  // Not repeating: the run loop invalidates it after this call. Invalidating
  // it here would release this block, and what it holds, while it runs.
  CFRunLoopObserverRef observer = CFRunLoopObserverCreateWithHandler(nullptr, kCFRunLoopBeforeWaiting, false,
      AfterCoreAnimationCommit, ^(CFRunLoopObserverRef, CFRunLoopActivity) { step(); });
  CFRunLoopAddObserver(CFRunLoopGetMain(), observer, kCFRunLoopCommonModes);
  CFRelease(observer);
  CFRunLoopWakeUp(CFRunLoopGetMain());
}
// A start goes on only while a tab still waits for it; quit, an update or
// closing every tab leaves Chromium unstarted until a tab needs it again.
- (BOOL)startStillWanted {
  if (!_starting) return NO;
  if (!_stopping && _pages.count) return YES;
  _starting = NO;
  return NO;
}
- (void)loadFramework {
  if (![self startStillWanted]) return;
  if (!loader_) {
    auto loader = std::make_unique<CefScopedLibraryLoader>();
    // A later tab tries again.
    if (!loader->LoadInMain()) { [self failStart:@"The bundled Chromium framework could not be loaded."]; return; }
    loader_ = std::move(loader);
  }
  [self afterDrawing:^{ [self initializeChromium]; }];
}
- (void)initializeChromium {
  if (![self startStillWanted]) return;
  if (!CredentialPromptsBlocked()) { [self failStart:CredentialPromptFailure]; return; }
  app_ = new BrowserApp;
  NSString *temporaryRoot = nil;
  // A termination prepared while this runs waits for it: see
  // prepareForTerminationWithCompletion:.
  _initializing = YES;
  BOOL running = InitializeCef(_startingProfilePath, app_, &temporaryRoot);
  _initializing = NO;
  self.temporaryProfileRoot = temporaryRoot;
  if (!running) {
    app_ = nullptr;
    self.finalFailure = @"Chromium could not start. Restart Woven Matter to use the browser.";
    [self failStart:_finalFailure];
    void (^completion)(BOOL) = _shutdownCompletion;
    _shutdownCompletion = nil;
    if (completion) completion(YES); // Nothing started, so nothing to shut down.
    return;
  }
  _starting = NO;
  _running = YES;
  [self schedulePump:0];
  if (_stopping) { [self finishShutdownIfReady]; return; }
  for (WMBrowserPage *page in _pages.allObjects) [page createBrowser];
}
- (void)setDarkMode:(BOOL)darkMode {
  NSAssert(NSThread.isMainThread, @"Browser operations require the main thread");
  if (_darkMode == darkMode) return;
  _darkMode = darkMode;
  for (WMBrowserPage *page in _pages) if (page->browser_) ApplyColorScheme(page->browser_, darkMode);
}
- (void)failStart:(NSString *)message {
  _starting = NO;
  for (WMBrowserPage *page in _pages.allObjects) [page failToStart:message];
  // Inside a run loop observer: let the closed tabs be drawn now.
  CFRunLoopWakeUp(CFRunLoopGetMain());
}
- (WMBrowserPage *)createPage {
  NSAssert(NSThread.isMainThread, @"Browser operations require the main thread");
  if ((!_running && !_starting) || _stopping) return nil;
  WMBrowserPage *page = [WMBrowserPage new];
  page.runtime = self;
  [_pages addObject:page];
  [self schedulePump:0];
  return page;
}
- (void)setLoopbackProxyPort:(NSInteger)port forMachine:(NSString *)machine {
  NSAssert(NSThread.isMainThread, @"Browser operations require the main thread");
  if ([_loopbackPorts[machine] isEqual:@(port)]) return;
  _loopbackPorts[machine] = @(port);
  auto key = std::string(machine.UTF8String);
  auto context = loopbackContexts_.find(key);
  if (context != loopbackContexts_.end() && loopbackReady_[key]) ApplyLoopbackProxy(context->second, port);
  [self createLoopbackPages:machine];
}
// The profile of `machine`'s pages once it is ready, created the first time
// a page asks; null until then, and while its proxy is unknown.
- (CefRefPtr<CefRequestContext>)loopbackContextForMachine:(NSString *)machine {
  if (!_running || !_loopbackPorts[machine]) return nullptr;
  auto key = std::string(machine.UTF8String);
  auto context = loopbackContexts_.find(key);
  if (context == loopbackContexts_.end()) {
    // An empty cache path keeps it in memory, like the browser's own profile.
    CefRequestContextSettings settings;
    loopbackContexts_[key] = CefRequestContext::CreateContext(settings, new LoopbackContextHandler(machine));
    return nullptr;
  }
  return loopbackReady_[key] ? context->second : nullptr;
}
- (void)loopbackContextInitialized:(NSString *)machine {
  auto key = std::string(machine.UTF8String);
  auto context = loopbackContexts_.find(key);
  if (!_running || context == loopbackContexts_.end()) return;
  // Without its proxy, the profile would reach this Mac's loopback instead.
  if (!ApplyLoopbackProxy(context->second, _loopbackPorts[machine].integerValue)) {
    for (WMBrowserPage *page in _pages.allObjects)
      if ([page.machine isEqualToString:machine] && !page.started) [page failToStart:@"Chromium could not reach that machine."];
    return;
  }
  loopbackReady_[key] = true;
  [self createLoopbackPages:machine];
}
- (void)createLoopbackPages:(NSString *)machine {
  if (!_running) return;
  for (WMBrowserPage *page in _pages.allObjects)
    if ([page.machine isEqualToString:machine] && !page.started) [page createBrowser];
}
// MARK: Shared sign-ins

// A profile by machine ("" for this Mac's), once its pages may use it.
- (CefRefPtr<CefRequestContext>)cookieContext:(const std::string &)key {
  if (!_running) return nullptr;
  if (key.empty()) return CefRequestContext::GetGlobalContext();
  auto context = loopbackContexts_.find(key);
  return context != loopbackContexts_.end() && loopbackReady_[key] ? context->second : nullptr;
}
- (void)setStartingCookies:(NSArray<NSDictionary *> *)cookies {
  NSAssert(NSThread.isMainThread, @"Browser operations require the main thread");
  BOOL first = _startingCookies == nil;
  _startingCookies = [cookies copy];
  // Pages waited for them.
  if (first && _running) for (WMBrowserPage *page in _pages.allObjects) [page createBrowser];
}
// Whether the profile of `machine`'s pages has its shared sign-ins. The first
// time it is asked once the profile and the sign-ins exist, it imports them,
// and its pages open when that is done (or after five seconds regardless).
- (BOOL)cookiesReadyForMachine:(NSString *)machine {
  auto key = std::string((machine ?: @"").UTF8String);
  auto state = cookieState_.find(key);
  if (state != cookieState_.end()) return state->second == CookiesReady;
  auto context = [self cookieContext:key];
  if (!context || !_startingCookies) return NO;
  cookieState_[key] = CookiesImporting;
  NSString *profile = [machine ?: @"" copy];
  __block BOOL finished = NO;
  dispatch_block_t ready = ^{
    if (finished) return;
    finished = YES;
    auto key = std::string(profile.UTF8String);
    if (self->cookieState_[key] != CookiesImporting) return;
    self->cookieState_[key] = CookiesReady;
    for (WMBrowserPage *page in self.pages.allObjects)
      if ([(page.machine ?: @"") isEqualToString:profile] && !page.started) [page createBrowser];
  };
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), dispatch_get_main_queue(), ready);
  auto manager = context->GetCookieManager(nullptr);
  __block NSUInteger remaining = 1;
  dispatch_block_t done = ^{ if (--remaining == 0) ready(); };
  for (NSDictionary *source in _startingCookies) {
    CefCookie cookie;
    CefString url;
    if (!manager || !CefCookieFromDictionary(source, cookie, url)) continue;
    remaining++;
    if (!manager->SetCookie(url, cookie, new CookieSetCallback(done))) continue;
  }
  done();
  return NO;
}
- (NSArray<NSString *> *)cookieProfiles {
  NSMutableArray *profiles = [NSMutableArray new];
  for (const auto &state : cookieState_) [profiles addObject:@(state.first.c_str())];
  return profiles;
}
- (void)applyCookies:(NSArray<NSDictionary *> *)cookies removing:(NSArray<NSDictionary *> *)removed {
  [self applyCookies:cookies removing:removed toProfile:nil];
}
- (void)applyCookies:(NSArray<NSDictionary *> *)cookies removing:(NSArray<NSDictionary *> *)removed
           toProfile:(NSString *)profile {
  NSAssert(NSThread.isMainThread, @"Browser operations require the main thread");
  std::set<std::string> keys;
  for (NSDictionary *cookie in removed)
    keys.insert(CookieKey(CookieText(cookie, @"domain"), CookieText(cookie, @"path"), CookieText(cookie, @"name")));
  for (const auto &state : cookieState_) {
    if (profile && state.first != profile.UTF8String) continue;
    auto context = [self cookieContext:state.first];
    auto manager = context ? context->GetCookieManager(nullptr) : nullptr;
    if (!manager) continue;
    if (!keys.empty()) manager->VisitAllCookies(new CookieRemover(keys));
    for (NSDictionary *source in cookies) {
      CefCookie cookie;
      CefString url;
      if (CefCookieFromDictionary(source, cookie, url)) manager->SetCookie(url, cookie, nullptr);
    }
  }
}
- (void)readCookies:(void (^)(NSDictionary<NSString *, NSArray<NSDictionary *> *> *))completion {
  NSAssert(NSThread.isMainThread, @"Browser operations require the main thread");
  NSMutableDictionary<NSString *, NSArray<NSDictionary *> *> *profiles = [NSMutableDictionary new];
  NSMutableSet<NSString *> *waiting = [NSMutableSet new];
  __block BOOL answered = NO;
  void (^answer)(void) = ^{
    if (answered) return;
    answered = YES;
    completion(profiles);
  };
  for (const auto &state : cookieState_) {
    if (state.second != CookiesReady) continue;
    auto context = [self cookieContext:state.first];
    auto manager = context ? context->GetCookieManager(nullptr) : nullptr;
    if (!manager) continue;
    NSString *profile = [NSString stringWithUTF8String:state.first.c_str()];
    __block BOOL failed = NO;
    [waiting addObject:profile];
    CefRefPtr<CookieReader> reader = new CookieReader(^(NSArray *cookies) {
      if (answered || ![waiting containsObject:profile]) return;
      [waiting removeObject:profile];
      if (!failed) profiles[profile] = cookies;
      if (!waiting.count) answer();
    });
    // A refused visit still releases the reader, which then reports nothing.
    if (!manager->VisitAllCookies(reader)) failed = YES;
  }
  if (!waiting.count) { OnMain(answer); return; }
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), dispatch_get_main_queue(), answer);
}
- (void)clearCookies {
  NSAssert(NSThread.isMainThread, @"Browser operations require the main thread");
  for (const auto &state : cookieState_) {
    auto context = [self cookieContext:state.first];
    auto manager = context ? context->GetCookieManager(nullptr) : nullptr;
    if (manager) manager->DeleteCookies(CefString(), CefString(), nullptr);
  }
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
  // Inside CefInitialize (a nested run loop can admit quit there), the answer
  // waits until it returns: a running Chromium then shuts down as usual.
  if (!_running && !_initializing) {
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
  // Answer outside any CEF callback or CefDoMessageLoopWork.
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
    void (^completion)(BOOL) = self.shutdownCompletion;
    self.shutdownCompletion = nil;
    if (completion) completion(YES);
  });
  CFRunLoopWakeUp(CFRunLoopGetMain());
}
// AppKit still runs the run loop after a quit is approved, to finish saving
// window state. Chromium's delayed calls there read what CefShutdown frees, so
// CEF stays alive until that is over.
- (void)finishTermination {
  NSAssert(NSThread.isMainThread, @"Browser operations require the main thread");
  // Never call CefShutdown inside CefDoMessageLoopWork or with a browser open.
  if (!_running || !_shutdownRequested || _pages.count || _pumping) return;
  [_pumpTimer invalidate]; _pumpTimer = nil;
  _running = NO;
  loopbackContexts_.clear();
  loopbackReady_.clear();
  cookieState_.clear();
  CefShutdown();
  app_ = nullptr;
  loader_.reset();
  if (_temporaryProfileRoot) {
    [NSFileManager.defaultManager removeItemAtPath:_temporaryProfileRoot error:nil];
    self.temporaryProfileRoot = nil;
  }
}
@end
