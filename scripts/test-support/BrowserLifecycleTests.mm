// Exercise the actual adapter's ownership/termination state without loading
// Chromium. In particular, these tests cannot touch Chromium Safe Storage.
#define CefShutdown TestCefShutdown
#define CefDoMessageLoopWork TestCefDoMessageLoopWork
#import <Foundation/Foundation.h>
#include "include/cef_app.h"
#define WOVEN_BROWSER_STATE_TESTING
static int initializations = 0;
// Runs inside the replaced CefInitialize, as a nested run loop could.
static void (^duringInitialize)(void) = nil;
static bool initializeSucceeds = false;
static bool InitializeCef(NSString *, CefRefPtr<CefApp>, NSString **) {
  ++initializations;
  if (duringInitialize) duringInitialize();
  return initializeSucceeds; // No real Chromium starts in this fixture.
}
#include "../../app/Browser/WMBrowserBridge.mm"
#include <cstdio>
#include <mach-o/fat.h>
#include <cstdlib>

static int shutdowns = 0;
void TestCefShutdown() { ++shutdowns; }
void TestCefDoMessageLoopWork() {}

#define Check(condition) do { if (!(condition)) { \
  std::fprintf(stderr, "Browser lifecycle assertion failed at line %d: %s\n", __LINE__, #condition); \
  std::exit(1); \
} } while (false)
static void DrainUntil(BOOL (^finished)()) {
  NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:2];
  while (!finished() && deadline.timeIntervalSinceNow > 0) {
    [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode
                         beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
  }
  Check(finished());
}

@interface PendingPage : WMBrowserPage
@property(nonatomic) NSUInteger closeRequests;
@end
@implementation PendingPage
- (void)close { self.closing = YES; ++_closeRequests; }
@end

@interface QuitProbe : NSObject <NSApplicationDelegate>
@property(nonatomic) NSUInteger requests;
@property(nonatomic, copy) void (^onTerminate)(void);
@end
@implementation QuitProbe
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
  Check(![WMBrowserRuntime sharedRuntime].pumping);
  ++_requests;
  if (_onTerminate) _onTerminate();
  return NSTerminateCancel; // Keep the fixture process alive after inspecting quit.
}
@end

@interface PageProbe : NSObject <WMBrowserPageDelegate>
@property(nonatomic) NSMutableArray<NSString *> *messages;
@property(nonatomic) NSUInteger closes;
@end
@implementation PageProbe
- (instancetype)init { if ((self = [super init])) _messages = [NSMutableArray new]; return self; }
- (void)browserPageDidChange:(WMBrowserPage *)page {}
- (void)browserPageDidClose:(WMBrowserPage *)page { ++_closes; }
- (WMBrowserPage *)browserPage:(WMBrowserPage *)page createPopup:(NSString *)url inBackground:(BOOL)inBackground { return nil; }
- (void)browserPage:(WMBrowserPage *)page searchForText:(NSString *)text { Check(NO); }
- (void)browserPage:(WMBrowserPage *)page showMessage:(NSString *)message { [_messages addObject:message]; }
- (NSArray *)browserPage:(WMBrowserPage *)page passwordsForOrigin:(NSString *)origin { return @[]; }
- (NSString *)browserPage:(WMBrowserPage *)page saveUsername:(NSString *)username password:(NSString *)password origin:(NSString *)origin { return nil; }
@end

@interface WMBrowserRuntime (Testing)
- (void)useLoadedFramework;
@end
@implementation WMBrowserRuntime (Testing)
// Nothing is loaded; the start goes straight to CefInitialize.
- (void)useLoadedFramework { loader_ = std::make_unique<CefScopedLibraryLoader>(); }
@end

static WMBrowserRuntime *Runtime(BOOL running) {
  WMBrowserRuntime *runtime = [WMBrowserRuntime new];
  runtime.pages = [NSMutableSet new];
  runtime.running = running;
  return runtime;
}

int main() {
  @autoreleasepool {
    // Missing Keychain access must select in-memory storage, isolated from the
    // saved profile. Neither cookies nor localStorage may be persisted there.
    auto memory = BrowserStorageForProfile(nil, @"/tmp/browser-fixture");
    Check(memory.cache.length == 0 && !memory.persistSessionCookies);
    Check([memory.root isEqualToString:@"/tmp/browser-fixture"]);
    auto saved = BrowserStorageForProfile(@"/tmp/saved-browser-fixture", @"/tmp/browser-fixture");
    Check([saved.cache isEqualToString:@"/tmp/saved-browser-fixture/Default"]);
    Check(saved.persistSessionCookies);
    Check(![memory.root isEqualToString:saved.root]);

    // Never-started CEF still fences new tabs until a failed restart recovers.
    WMBrowserRuntime *cold = Runtime(NO);
    __block BOOL prepared = NO;
    [cold prepareForTerminationWithCompletion:^(BOOL allowed) { prepared = allowed; }];
    Check(prepared && cold.stopping && !cold.shutdownRequested);
    [cold cancelPreparedTermination];
    Check(!cold.stopping);

    // The framework check reads only a thin 64-bit Mach-O whose fields fit the
    // file, such as this fixture; anything else skips the check.
    auto signatureOf = ^BOOL(NSData *data) {
      NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
      [data writeToFile:path atomically:NO];
      int file = open(path.fileSystemRepresentation, O_RDONLY);
      fsignatures_t signature;
      BOOL found = CodeSignature(file, (off_t)data.length, &signature);
      close(file);
      [NSFileManager.defaultManager removeItemAtPath:path error:nil];
      return found;
    };
    struct { mach_header_64 header; linkedit_data_command code; uint8_t blob[16]; } image = {};
    image.header = {.magic = MH_MAGIC_64, .cputype = CPU_TYPE_ARM64, .filetype = MH_DYLIB, .ncmds = 1,
                    .sizeofcmds = sizeof image.code};
    image.code = {.cmd = LC_CODE_SIGNATURE, .cmdsize = sizeof image.code,
                  .dataoff = offsetof(decltype(image), blob), .datasize = sizeof image.blob};
    NSData *signed_ = [NSData dataWithBytes:&image length:sizeof image];
    Check(signatureOf(signed_));
    Check(!signatureOf([signed_ subdataWithRange:NSMakeRange(0, 20)]));
    Check(!signatureOf([signed_ subdataWithRange:NSMakeRange(0, sizeof image - 1)])); // Blob past the end.
    uint32_t fat[] = {OSSwapHostToBigInt32(FAT_MAGIC)};
    Check(!signatureOf([NSData dataWithBytes:fat length:sizeof fat]));
    NSMutableData *misaligned = [signed_ mutableCopy];
    ((mach_header_64 *)misaligned.mutableBytes)->sizeofcmds = sizeof image.code + 8;
    ((linkedit_data_command *)((uint8_t *)misaligned.mutableBytes + sizeof(mach_header_64)))->cmdsize = 3;
    Check(!signatureOf(misaligned));

    // Starts run the real asynchronous path: check, load, initialize.
    WMBrowserApplication *application = [WMBrowserApplication sharedApplication];
    [application setActivationPolicy:NSApplicationActivationPolicyProhibited];
    SecKeychainSetUserInteractionAllowed(false); // The policy only; no Keychain access.
    NSString *framework = [NSBundle.mainBundle.executablePath.stringByDeletingLastPathComponent
      stringByAppendingPathComponent:@"../Frameworks/Chromium Embedded Framework.framework"];
    Check(![NSFileManager.defaultManager fileExistsAtPath:framework]); // So the load fails.

    // A framework that cannot load closes every waiting tab with the reason.
    WMBrowserRuntime *unloadable = Runtime(NO);
    PageProbe *failed = [PageProbe new];
    NSError *error = nil;
    Check([unloadable startWithProfilePath:nil error:&error] && unloadable.starting);
    WMBrowserPage *first = [unloadable createPage], *second = [unloadable createPage];
    first.delegate = failed; second.delegate = failed;
    [first loadURL:@"https://example.com/"];
    DrainUntil(^BOOL { return !unloadable.starting; });
    Check(first.closed && second.closed && unloadable.pages.count == 0 && failed.closes == 2);
    Check([first.failureReason isEqualToString:@"The bundled Chromium framework could not be loaded."]);
    Check(failed.messages.count == 2 && initializations == 0);
    // That failure is not final, and a start with no tab left wanting it stops.
    Check([unloadable startWithProfilePath:nil error:&error]);
    DrainUntil(^BOOL { return !unloadable.starting; });
    Check(!unloadable.running && initializations == 0);

    // A tab keeps the latest address entered while Chromium starts and shows
    // it loading; Stop leaves it blank. Quit or an update closes it at once,
    // and a start with no tab left never initializes, even when cancelled.
    WMBrowserRuntime *interrupted = Runtime(NO);
    [interrupted useLoadedFramework];
    Check([interrupted startWithProfilePath:nil error:&error]);
    PageProbe *waitingDelegate = [PageProbe new];
    WMBrowserPage *waiting = [interrupted createPage];
    waiting.delegate = waitingDelegate;
    [waiting loadURL:@"about:blank"];
    Check(!waiting.loading);
    [waiting loadURL:@"https://example.com/a"];
    [waiting loadURL:@"https://example.com/b"];
    Check(!waiting.ready && waiting.loading && [waiting.pendingURL isEqualToString:@"https://example.com/b"]);
    Check(waiting.passwordUsernames.count == 0); // The pane reads this; it needs no Chromium.
    [waiting stop];
    Check(!waiting.loading && [waiting.url isEqualToString:@"about:blank"] && [waiting.pendingURL isEqualToString:@"about:blank"]);
    __block BOOL interruptAllowed = NO;
    [interrupted prepareForTerminationWithCompletion:^(BOOL allowed) { interruptAllowed = allowed; }];
    Check(interruptAllowed && waiting.closed && !waiting.failureReason && waitingDelegate.closes == 1);
    Check(interrupted.pages.count == 0 && waitingDelegate.messages.count == 0);
    [interrupted cancelPreparedTermination];
    DrainUntil(^BOOL { return !interrupted.starting; });
    Check(!interrupted.running && initializations == 0);

    WMBrowserPage *link = [WMBrowserPage new];
    NSString *article = @"https://example.com/article";
    Check(!FollowInPreview(link, article, true));
    link.opensLinksInPlace = YES;
    Check(!FollowInPreview(link, article, false));
    Check(!FollowInPreview(link, @"about:blank", true));
    Check(FollowInPreview(link, article, true));
    DrainUntil(^BOOL { return [link.pendingURL isEqualToString:article]; });
    [link discardPreview];

    // Leaving Vault before startup finishes discards just the preview.
    // A subsequent teardown after Back must not report a second close.
    WMBrowserRuntime *previews = Runtime(NO);
    [previews useLoadedFramework];
    Check([previews startWithProfilePath:nil error:&error]);
    WMBrowserPage *tab = [previews createPage];
    WMBrowserPage *preview = [previews createPage];
    PageProbe *observer = [PageProbe new];
    preview.delegate = observer;
    [preview loadURL:@"https://example.com/"];
    [preview discardPreview];
    [preview discardPreview];
    Check(preview.closed && observer.closes == 1 && !tab.closed && previews.pages.count == 1);
    [tab close];
    DrainUntil(^BOOL { return !previews.starting; });
    Check(!previews.running && initializations == 0);

    // A failed CefInitialize is final: tabs close saying to restart, and no
    // later start initializes again.
    WMBrowserRuntime *unstartable = Runtime(NO);
    [unstartable useLoadedFramework];
    Check([unstartable startWithProfilePath:nil error:&error]);
    PageProbe *refused = [PageProbe new];
    WMBrowserPage *refusedPage = [unstartable createPage];
    refusedPage.delegate = refused;
    [refusedPage loadURL:@"about:blank"];
    DrainUntil(^BOOL { return !unstartable.starting; });
    NSString *restart = @"Chromium could not start. Restart Woven Matter to use the browser.";
    Check(initializations == 1 && refusedPage.closed && [refusedPage.failureReason isEqualToString:restart]);
    Check(unstartable.pages.count == 0 && !unstartable.running);
    error = nil;
    Check(![unstartable startWithProfilePath:nil error:&error] && [error.localizedDescription isEqualToString:restart]);
    Check([unstartable createPage] == nil && initializations == 1);

    // Quit admitted inside CefInitialize answers only once it has returned,
    // then leaves the started Chromium running until termination finishes.
    WMBrowserRuntime *quitting = Runtime(NO);
    [quitting useLoadedFramework];
    Check([quitting startWithProfilePath:nil error:&error]);
    WMBrowserPage *quitPage = [quitting createPage];
    [quitPage loadURL:@"about:blank"];
    __block int quitAnswers = 0;
    __block BOOL answeredInside = NO;
    duringInitialize = ^{
      [quitting shutdownWithCompletion:^(BOOL allowed) { Check(allowed); ++quitAnswers; }];
      answeredInside = quitAnswers > 0;
    };
    initializeSucceeds = true;
    DrainUntil(^BOOL { return quitAnswers == 1; });
    duringInitialize = nil; initializeSucceeds = false;
    Check(!answeredInside && quitPage.closed && initializations == 2);
    Check(shutdowns == 0 && quitting.running && !quitting.starting && quitting.pages.count == 0);
    [quitting finishTermination];
    [quitting finishTermination];
    Check(shutdowns == 1 && !quitting.running);
    shutdowns = 0;

    WMBrowserRuntime *runtime = Runtime(YES);
    __weak WMBrowserPage *retainedPage;
    @autoreleasepool {
      PendingPage *page = [PendingPage new];
      [runtime.pages addObject:page];
      retainedPage = page;
      __block int answers = 0;
      [runtime prepareForTerminationWithCompletion:^(BOOL allowed) { Check(allowed); ++answers; }];
      Check(answers == 0 && page.closeRequests == 1 && [runtime createPage] == nil);
      // An overlapping request must not overwrite the original continuation or
      // upgrade a reversible preparation into irreversible CefShutdown.
      __block BOOL duplicateRejected = NO;
      [runtime shutdownWithCompletion:^(BOOL allowed) { duplicateRejected = !allowed; }];
      Check(duplicateRejected && !runtime.shutdownRequested);
      page = nil;
      Check(retainedPage != nil && runtime.pages.count == 1);
      [runtime pageClosed:retainedPage];
      Check(answers == 0); // Completion leaves the CEF callback first.
      DrainUntil(^BOOL { return answers == 1; });
      Check(shutdowns == 0 && runtime.running && runtime.stopping);
    }
    Check(retainedPage == nil);

    // Failed backend/update preparation restores admission without reinitializing
    // CEF (CEF does not support shutdown followed by initialize in one process).
    [runtime cancelPreparedTermination];
    Check(!runtime.stopping && runtime.running);
    PendingPage *retryPage = [PendingPage new];
    [runtime.pages addObject:retryPage];
    __block BOOL cancelled = NO;
    [runtime prepareForTerminationWithCompletion:^(BOOL allowed) { cancelled = !allowed; }];
    [runtime cancelShutdown]; // The production Stay-dialog callback uses this.
    retryPage.closing = NO;
    Check(cancelled && runtime.running && !runtime.stopping && shutdowns == 0);

    // Retry, wait for OnBeforeClose, then perform final teardown exactly once:
    // only after quit closed the browsers, and never inside the CEF pump.
    __block BOOL retried = NO;
    [runtime prepareForTerminationWithCompletion:^(BOOL allowed) { retried = allowed; }];
    Check(retryPage.closeRequests == 2);
    [runtime pageClosed:retryPage];
    DrainUntil(^BOOL { return retried; });
    [runtime finishTermination];
    Check(shutdowns == 0 && runtime.running); // Prepared, but not quitting.
    __block int finalAnswers = 0;
    runtime.pumping = YES;
    [runtime shutdownWithCompletion:^(BOOL allowed) { Check(allowed); ++finalAnswers; }];
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.02, false);
    [runtime finishTermination];
    Check(shutdowns == 0 && finalAnswers == 0);
    runtime.pumping = NO;
    DrainUntil(^BOOL { return finalAnswers == 1; });
    // AppKit's run loop after an approved quit still has a live CEF.
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.02, false);
    Check(shutdowns == 0 && runtime.running && [runtime createPage] == nil);
    [runtime finishTermination];
    Check(shutdowns == 1 && !runtime.running && runtime.pages.count == 0);
    [runtime shutdownWithCompletion:^(BOOL allowed) { Check(allowed); ++finalAnswers; }];
    Check(shutdowns == 1 && finalAnswers == 2);

    // A Cmd-Q delivered from inside CEF must return before AppKit begins its
    // asynchronous termination barrier. Repeated requests coalesce, and a
    // cancelled quit does not leave a queued request that quits again later.
    QuitProbe *probe = [QuitProbe new];
    application.delegate = probe;
    WMBrowserRuntime *shared = [WMBrowserRuntime sharedRuntime];
    shared.pumping = YES;
    [application terminate:nil];
    [application terminate:nil];
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.03, false);
    Check(probe.requests == 0 && application.terminationScheduled);
    shared.pumping = NO;
    DrainUntil(^BOOL { return probe.requests == 1; });
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.03, false);
    Check(probe.requests == 1 && !application.terminationScheduled);
    [application terminate:nil];
    Check(probe.requests == 2);

    // Cmd-Q inside CefInitialize reaches the app only after it has returned,
    // once; that quit then closes its tab and shuts Chromium down once.
    shutdowns = 0;
    probe.requests = 0;
    __block int cmdQAnswers = 0;
    probe.onTerminate = ^{
      Check(!shared.initializing && shared.running);
      [shared shutdownWithCompletion:^(BOOL allowed) { Check(allowed); ++cmdQAnswers; }];
    };
    [shared useLoadedFramework];
    Check([shared startWithProfilePath:nil error:&error]);
    WMBrowserPage *cmdQPage = [shared createPage];
    [cmdQPage loadURL:@"about:blank"];
    __block NSUInteger askedInside = 0;
    duringInitialize = ^{
      [application terminate:nil];
      [application terminate:nil];
      askedInside = probe.requests;
      [cmdQPage close]; // No real browser can be created after this fake start.
    };
    initializeSucceeds = true;
    DrainUntil(^BOOL { return cmdQAnswers == 1; });
    duringInitialize = nil; initializeSucceeds = false;
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.03, false);
    Check(askedInside == 0 && probe.requests == 1 && shutdowns == 0);
    [shared finishTermination];
    Check(shutdowns == 1 && !shared.running);
    std::puts("Browser lifecycle passed: retained owners, unload cancellation, restart recovery, duplicate requests, deferred shutdown and Cmd-Q outside the CEF pump. Tabs opened while Chromium starts, failed and abandoned starts, quit and Cmd-Q inside CefInitialize, the framework check reading only in-bounds signatures. No Chromium or Keychain access.");
  }
}
