// Bridge between Chromium (CEF) and Swift.
//
// **Keep this header Objective-C only.** Swift imports it directly, so all
// CEF C++ interfaces stay in CEFBridge.mm.
//
// Threading model. CEF uses an external message pump (see CTXChromium). The bridge
// delivers all delegate callbacks on the main thread, so Swift can handle them directly.
#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class CTXChromiumView;

/// The server requests authentication (Basic, Digest or NTLM). Reply exactly once to avoid stalling the request.
NS_SWIFT_UI_ACTOR
@interface CTXChromiumAuthCallback : NSObject
- (void)resumeWithUser:(NSString *)user password:(NSString *)password;
- (void)cancel;
@end

/// A single download. After acceptance, `chromiumView:downloadUpdated:` reports progress.
NS_SWIFT_UI_ACTOR
@interface CTXChromiumDownload : NSObject
@property(nonatomic, readonly) uint32_t identifier;
@property(nonatomic, readonly, copy) NSString *url;
@property(nonatomic, readonly, copy) NSString *suggestedName;
@property(nonatomic, readonly, copy) NSString *mimeType;
@property(nonatomic, readonly) int64_t totalBytes;
@property(nonatomic, readonly) int64_t receivedBytes;
@property(nonatomic, readonly) BOOL isComplete;
@property(nonatomic, readonly) BOOL isCanceled;
@property(nonatomic, readonly) BOOL isInterrupted;
@property(nonatomic, readonly, copy, nullable) NSString *fullPath;
/// Call only from `chromiumView:shouldDownload:` to tell Chromium where to save the file.
- (void)acceptToPath:(NSString *)path;
- (void)cancel;
@end

NS_SWIFT_UI_ACTOR
@protocol CTXChromiumViewDelegate <NSObject>
@optional
- (void)chromiumViewDidCreateBrowser:(CTXChromiumView *)view;
- (void)chromiumView:(CTXChromiumView *)view didChangeTitle:(NSString *)title;
- (void)chromiumView:(CTXChromiumView *)view didChangeAddress:(NSString *)url;
- (void)chromiumView:(CTXChromiumView *)view
    loadingStateChanged:(BOOL)isLoading
              canGoBack:(BOOL)canGoBack
           canGoForward:(BOOL)canGoForward;
- (void)chromiumView:(CTXChromiumView *)view didStartLoadingMainFrame:(NSString *)url;
- (void)chromiumView:(CTXChromiumView *)view didFinishLoadingMainFrame:(NSString *)url status:(NSInteger)httpStatus;
- (void)chromiumView:(CTXChromiumView *)view
       didFailLoading:(NSString *)url
                 code:(NSInteger)errorCode
                 text:(NSString *)errorText;
- (void)chromiumView:(CTXChromiumView *)view didChangeFaviconURLs:(NSArray<NSString *> *)urls;
/// The bridge always blocks new windows requested via `target=_blank` or `window.open`.
/// It forwards the URL to Swift to decide where to open it.
- (void)chromiumView:(CTXChromiumView *)view requestsNewWindow:(NSString *)url;
/// The renderer exited (crash, kill or OOM). `status` holds the raw cef_termination_status_t value.
- (void)chromiumView:(CTXChromiumView *)view renderProcessTerminated:(NSInteger)status;
/// The server requests a password. Return NO for Chromium's default behavior, which fails the request.
- (BOOL)chromiumView:(CTXChromiumView *)view
    authChallengeForHost:(NSString *)host
                    port:(NSInteger)port
               originURL:(NSString *)originURL
                   realm:(NSString *)realm
                  scheme:(NSString *)scheme
                 isProxy:(BOOL)isProxy
                callback:(CTXChromiumAuthCallback *)callback;
/// Choose synchronously in this callback by calling `acceptToPath:` or `cancel`.
- (void)chromiumView:(CTXChromiumView *)view shouldDownload:(CTXChromiumDownload *)download;
- (void)chromiumView:(CTXChromiumView *)view downloadUpdated:(CTXChromiumDownload *)download;
/// An injected script sent a message through the function installed by `addBinding:inWorld:`.
///
/// `origin` is the execution context's origin as recorded by the browser process (e.g. `https://example.com`).
/// A page cannot be trusted to identify its own origin.
/// `contextID` identifies the isolated world's execution context. To reply in the same frame,
/// pass it to `evaluateJavaScript:inContext:completion:`.
- (void)chromiumView:(CTXChromiumView *)view
             binding:(NSString *)name
             payload:(NSString *)payload
              origin:(NSString *)origin
         isMainFrame:(BOOL)isMainFrame
           contextID:(NSInteger)contextID;
/// DevTools closed because the user closed the window or the page disappeared.
- (void)chromiumViewDevToolsDidClose:(CTXChromiumView *)view;
/// The page entered or left full screen (`requestFullscreen`).
- (void)chromiumView:(CTXChromiumView *)view fullscreenModeChanged:(BOOL)fullscreen;
/// Called before main-frame navigation to `url`, once per redirect hop. Return NO to cancel
/// so the caller can reopen the site in its preferred engine. Subframes always proceed without a callback.
- (BOOL)chromiumView:(CTXChromiumView *)view shouldStartNavigationTo:(NSString *)url isRedirect:(BOOL)isRedirect;
@end

/// Manages framework loading, CefInitialize, the message pump and CefShutdown on exit for the entire process.
NS_SWIFT_UI_ACTOR
@interface CTXChromium : NSObject
/// Diagnostic counters; no page/user data. Must be read on the main thread.
+ (NSDictionary<NSString *, NSNumber *> *)messagePumpMetrics;
/// Isolated TEXO_PROBE only: exercise burst coalescing and delayed cancellation.
+ (BOOL)probeMessagePumpCoalescing;
/// Isolated TEXO_PROBE only: deferral holds nested gestures and resumes once.
+ (BOOL)probeTranscriptScrollDeferral;
/// Native transcript gestures take priority over CEF's main-thread work.
+ (void)setTranscriptScrollActive:(BOOL)active;

/// Install CefAppProtocol before SwiftUI creates views and registers NSApp KVO.
/// This does not load Chromium or start helper processes.
+ (void)prepareApplication;

/// Start the engine once per process, before creating the first CTXChromiumView.
/// The engine can load lazily. Call prepareApplication in App.init before creating SwiftUI views.
///
/// - frameworksDirectory: `Texo.app/Contents/Frameworks`, which contains
///   `Chromium Embedded Framework.framework` and `Texo Helper*.app`.
/// - helperExecutable: `.../Texo Helper.app/Contents/MacOS/Texo Helper`.
///   CEF derives the other four variants (GPU, Renderer, Plugin and Alerts) by name.
/// - mainBundle: Path to the outer .app. Required outside a bundle (probes, `swift run`).
///   Helpers use their Info.plist bundle ID to find the parent via Mach bootstrap. The parent
///   registers with its bundle ID. An unbundled parent uses Chromium's default name, so renderer
///   and network processes exit with `No rendezvous client`. Pass nil for CEF to locate the main bundle.
/// - rootCache: Root of all browsing data. Each profile's cache must reside under this directory.
/// - locale: A locale such as `zh-CN`. Pass nil for en-US.
+ (BOOL)bootstrapWithFrameworksDirectory:(NSString *)frameworksDirectory
                        helperExecutable:(NSString *)helperExecutable
                              mainBundle:(nullable NSString *)mainBundle
                               rootCache:(NSString *)rootCache
                                  locale:(nullable NSString *)locale
                                   error:(NSError *_Nullable *_Nullable)error;

/// Whether bootstrap has succeeded.
+ (BOOL)isReady;

/// A version string such as `151.0.7922.174`.
+ (NSString *)chromiumVersion;

/// The engine's default User-Agent.
+ (NSString *)userAgent;

/// Close all browsers and call CefShutdown. The app normally does this automatically on exit.
+ (void)shutdown;

/// Clear browsing data for one profile.
///
/// Delete the context's cookies immediately so “Delete and Clear Data” signs the user out
/// at once. Chromium still holds the directory open, so leave a `.purge` marker to remove
/// the entire directory at the next bootstrap, before CefInitialize.
+ (void)forgetCache:(NSString *)cachePath completion:(nullable void (^)(void))completion;

@end

/// An NSView that displays a Chromium page wherever it is placed.
///
/// CEF creates the actual browser as a subview that tracks this view's bounds.
/// Embedded DevTools split the space vertically with the page (see `showDevToolsEmbedded`).
NS_SWIFT_UI_ACTOR
@interface CTXChromiumView : NSView

@property(nonatomic, weak, nullable) id<CTXChromiumViewDelegate> delegate;

/// The current page URL.
@property(nonatomic, readonly, copy) NSString *currentURL;
@property(nonatomic, readonly, copy) NSString *title;
@property(nonatomic, readonly) BOOL isLoading;
@property(nonatomic, readonly) BOOL canGoBack;
@property(nonatomic, readonly) BOOL canGoForward;
/// Whether asynchronous browser creation has completed.
@property(nonatomic, readonly) BOOL hasBrowser;
/// Chromium's native cursor for diagnostics. Leave cursor handling to CEF to avoid overriding the system cursor.
@property(nonatomic, readonly, nullable) NSCursor *nativeCursorForProbe;

/// - cachePath: Browsing data for this view (cookies, localStorage and cache).
///   Views with the same path share a request context and cookie jar.
///   Pass nil for the global context. Any explicit path must be under the rootCache set at bootstrap.
- (instancetype)initWithFrame:(NSRect)frame
                    cachePath:(nullable NSString *)cachePath
                   initialURL:(nullable NSString *)initialURL;

/// A native browser implementation may reuse this interface without creating
/// CEF or registering a CEF-owned view. Reserved for non-CEF external views.
- (instancetype)initWithFrame:(NSRect)frame externalBrowser:(BOOL)externalBrowser;

- (void)loadURL:(NSString *)url;
/// Navigate with a referrer via the DevTools `Page.navigate` method. Pass nil for ordinary navigation.
- (void)navigateToURL:(NSString *)url referrer:(nullable NSString *)referrer;
/// Load HTML encoded as a `data:` URL.
- (void)loadHTML:(NSString *)html;
- (void)goBack;
- (void)goForward;
- (void)reload;
- (void)reloadIgnoringCache;
- (void)stopLoading;

/// Give the page keyboard focus.
- (void)focus;

/// Close the browser. The empty view cannot be reused. Create another view to display a page.
- (void)closeBrowser;

/// Confirm closure of this exact CEF view, including a CreateBrowser accepted
/// before its OnAfterCreated callback. YES comes only from OnBeforeClose, a
/// failed creation submission, or no creation ever being submitted. An external
/// browser view returns NO; hasBrowser==NO alone is not a closure receipt.
/// Unknown accepted creation keeps its original callback pending.
- (void)closeCEFBrowserWithCompletion:(void (^)(BOOL confirmed))completion
    NS_SWIFT_NAME(closeCEFBrowser(completion:));

// MARK: Page eviction

/// Discard the page while preserving back and forward history. Replace it in place with
/// about:blank via `location.replace` to free the DOM, JS heap and GPU textures. The lightweight
/// blank renderer stays alive, preserving history and scroll positions for earlier pages.
///
/// If `beforeunload` signals unsaved changes, keep the page intact and call
/// `completion(NO)`. Pages with schemes other than HTTP or HTTPS use ordinary navigation,
/// which adds a history entry.
- (void)discardPageKeepingHistory:(void (^)(BOOL discarded))completion;
/// Restore `url` after eviction, replacing the blank page in place to preserve history.
- (void)restorePage:(NSString *)url;
/// Whether the page is discarded. Suppress delegate notifications for title and URL changes while discarded.
@property(nonatomic, readonly) BOOL isPageDiscarded;

// MARK: Scripts

/// Run JavaScript in the main frame and ignore the result.
- (void)evaluateJavaScript:(NSString *)script;

/// Evaluate JavaScript via DevTools `Runtime.evaluate`, waiting for promises to resolve.
/// `result` is a JSON-compatible value (NSNumber, NSString, NSArray, NSDictionary or NSNull).
- (void)evaluateJavaScript:(NSString *)script
                completion:(void (^)(id _Nullable result, NSError *_Nullable error))completion;

/// Run in the execution context identified by `contextID` from the binding callback.
- (void)evaluateJavaScript:(NSString *)script
                 inContext:(NSInteger)contextID
                completion:(nullable void (^)(id _Nullable result, NSError *_Nullable error))completion;

/// Pass YES for `asUserGesture` to set `userGesture` on `Runtime.evaluate`.
/// This grants transient activation to the frame so it can call APIs that require a gesture,
/// such as `requestPictureInPicture()` and `requestFullscreen()`.
///
/// Use this to relay a gesture from our UI, such as switching tabs or clicking a menu item,
/// to a page that never received the event. **Use only after a real user action.** It bypasses
/// the browser's protection against unsolicited popups.
- (void)evaluateJavaScript:(NSString *)script
                 inContext:(NSInteger)contextID
             asUserGesture:(BOOL)asUserGesture
                completion:(nullable void (^)(id _Nullable result, NSError *_Nullable error))completion;

/// Run in a named isolated world in the main frame, creating the world if necessary.
- (void)evaluateJavaScript:(NSString *)script
                   inWorld:(NSString *)world
                completion:(nullable void (^)(id _Nullable result, NSError *_Nullable error))completion;

/// Inject this script at document start into every new document, including subframes.
/// The isolated world named `world` hides our functions and protects the channel that carries passwords
/// from page scripts. The shared DOM still lets the injected script read and modify the page.
///
/// Also inject once into the current page via `Page.createIsolatedWorld` and a single evaluation,
/// so registering immediately after view creation still covers the first page.
- (void)addUserScript:(NSString *)source inWorld:(NSString *)world;

/// Install `window.<name>(string)` in `world`. Calls from a script in that world invoke
/// `chromiumView:binding:payload:origin:isMainFrame:contextID:`.
- (void)addBinding:(NSString *)name inWorld:(NSString *)world;

/// Call a DevTools Protocol method directly. `result` is the object returned by the method.
- (void)executeDevToolsMethod:(NSString *)method
                       params:(nullable NSDictionary *)params
                   completion:(nullable void (^)(NSDictionary *_Nullable result, NSError *_Nullable error))completion;

// MARK: DevTools window

/// Dock DevTools below the page in this view with a draggable divider between them.
- (void)showDevToolsEmbedded;
/// Open DevTools in a separate window.
- (void)showDevToolsDetached;
- (void)closeDevTools;
@property(nonatomic, readonly) BOOL hasDevTools;
/// Whether DevTools is currently docked in the panel.
@property(nonatomic, readonly) BOOL devToolsEmbedded;
/// The window hosting DevTools. When docked, this is the view's window. When detached, CEF creates a separate window.
@property(nonatomic, readonly, nullable) NSWindow *devToolsWindow;
/// The area occupied by the page, smaller than bounds when DevTools is docked.
@property(nonatomic, readonly) NSRect pageFrame;
/// Minimum size required to dock DevTools.
@property(class, nonatomic, readonly) NSSize devToolsMinimumSize;

/// Zoom level. Zero represents 100%, with roughly 20% per step.
- (void)setZoomLevel:(double)level;

@end

NS_ASSUME_NONNULL_END
