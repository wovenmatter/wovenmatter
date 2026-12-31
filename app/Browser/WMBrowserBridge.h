#import <AppKit/AppKit.h>
NS_ASSUME_NONNULL_BEGIN
@class WMBrowserPage;

@protocol WMBrowserPageDelegate <NSObject>
- (void)browserPageDidChange:(WMBrowserPage *)page;
- (void)browserPageDidClose:(WMBrowserPage *)page;
// Called synchronously on the main thread. Returning nil blocks at capacity.
- (nullable WMBrowserPage *)browserPage:(WMBrowserPage *)page createPopup:(NSString *)url inBackground:(BOOL)inBackground;
- (void)browserPage:(WMBrowserPage *)page searchForText:(NSString *)text;
- (void)browserPage:(WMBrowserPage *)page showMessage:(NSString *)message;
// Native password UI/store remain outside website and agent interfaces.
- (NSArray<NSDictionary<NSString *, NSString *> *> *)browserPage:(WMBrowserPage *)page passwordsForOrigin:(NSString *)origin;
- (nullable NSString *)browserPage:(WMBrowserPage *)page saveUsername:(NSString *)username password:(NSString *)password origin:(NSString *)origin;
@end

@interface WMBrowserPage : NSObject
@property(nonatomic, weak, nullable) id<WMBrowserPageDelegate> delegate;
@property(nonatomic, readonly) NSView *view;
@property(nonatomic, readonly) NSString *url;
@property(nonatomic, readonly) NSString *title;
@property(nonatomic, readonly, nullable) NSString *errorMessage;
@property(nonatomic, readonly) BOOL loading;
@property(nonatomic, readonly) BOOL canGoBack;
@property(nonatomic, readonly) BOOL canGoForward;
@property(nonatomic, readonly) BOOL closed;
@property(nonatomic, readonly) BOOL closing;
// Why Chromium could not open this tab, once it has closed for that reason.
@property(nonatomic, readonly, nullable) NSString *failureReason;
@property(nonatomic, readonly) BOOL popup;
// A temporary preview has no tab strip. User-followed links stay in its history.
@property(nonatomic) BOOL opensLinksInPlace;
// The machine whose loopback this page's localhost, 127.x and ::1
// reach; nil for this Mac's own. Set before the page first loads.
@property(nonatomic, copy, nullable) NSString *machine;
// Chromium has created this page's browser, so it can take automation.
@property(nonatomic, readonly) BOOL ready;
- (void)loadURL:(NSString *)url;
- (void)goBack;
- (void)goForward;
- (void)reload;
- (void)stop;
- (void)find:(NSString *)text forward:(BOOL)forward next:(BOOL)next;
- (void)stopFinding;
@property(nonatomic, readonly, nullable) NSString *passwordOfferTitle;
@property(nonatomic, readonly, nullable) NSString *passwordOfferOrigin;
@property(nonatomic, readonly) NSArray<NSString *> *passwordUsernames;
- (void)acceptPasswordOffer;
- (void)dismissPasswordOffer;
- (void)fillPasswordForUsername:(NSString *)username;
- (void)close;
// For a temporary preview whose owning view is already gone.
- (void)discardPreview;
// App-owned Playwright bridge. This never exposes a debugging listener.
@property(nonatomic, copy, nullable) void (^automationMessageHandler)(NSString *message);
@property(nonatomic, readonly) NSArray<NSDictionary *> *automationDownloads;
@property(nonatomic, readonly) NSString *chromiumVersion;
- (nullable NSDictionary *)readAutomationDownload:(NSString *)identifier offset:(NSUInteger)offset;
- (BOOL)sendAutomationMessage:(NSString *)message;
- (void)detachAutomation;
@end

@interface WMBrowserRuntime : NSObject
+ (void)prepareApplication;
+ (instancetype)sharedRuntime;
// Starts Chromium and returns at once; NO only when it cannot start at all.
// Pages created while it starts open when it runs, or close with the reason.
// It starts only while a page waits for it. If CefInitialize fails, later
// starts are refused until Woven Matter restarts.
// Pass nil to browse in memory without opening the saved profile. The mode
// stays fixed for this app process; restarting restores access to saved sessions.
- (BOOL)startWithProfilePath:(nullable NSString *)profilePath error:(NSError **)error;
- (nullable WMBrowserPage *)createPage;
// The local SOCKS5 proxy that carries loopback traffic to `machine`'s own
// loopback. That machine's pages share a profile of their own, and wait for
// its proxy before they open.
- (void)setLoopbackProxyPort:(NSInteger)port forMachine:(NSString *)machine;
// Shared sign-ins. A cookie is a dictionary: name, value, domain and path
// (strings), secure and httpOnly (booleans), sameSite and priority (numbers),
// and expires (seconds since 1970; absent for a session cookie).
// The cookies each profile starts with. A profile's pages wait until it has
// them, so set this before the first page opens, and again as they change.
@property(nonatomic, copy, nullable) NSArray<NSDictionary *> *startingCookies;
// Includes profiles still importing their starting cookies.
@property(nonatomic, readonly) NSArray<NSString *> *cookieProfiles;
- (void)applyCookies:(NSArray<NSDictionary *> *)cookies removing:(NSArray<NSDictionary *> *)removed
           toProfile:(nullable NSString *)profile;
// Sets `cookies` and removes `removed` (by domain, path and name) in every
// profile that has started.
- (void)applyCookies:(NSArray<NSDictionary *> *)cookies removing:(NSArray<NSDictionary *> *)removed;
// The cookies of each profile that has started, by machine; this Mac's own
// profile is "". A profile Chromium could not read in time is left out.
- (void)readCookies:(void (^)(NSDictionary<NSString *, NSArray<NSDictionary *> *> *profiles))completion;
// Removes every cookie from every profile.
- (void)clearCookies;
// Whether pages in every tab are shown their dark or their light colors.
@property(nonatomic) BOOL darkMode;
// Resolve unload prompts before committing an update/restart. Keep CEF alive
// and block new tabs until shutdown, or cancel the preparation after a failure.
- (void)prepareForTerminationWithCompletion:(void (^)(BOOL completed))completion;
- (void)cancelPreparedTermination;
// Close and release all browsers for quit. Completion runs outside CEF, which
// stays alive until finishTermination.
- (void)shutdownWithCompletion:(void (^)(BOOL completed))completion;
// Stop Chromium, from applicationWillTerminate: nothing may run the main run
// loop afterwards. Does nothing unless every browser closed for quit.
- (void)finishTermination;
@end
NS_ASSUME_NONNULL_END
