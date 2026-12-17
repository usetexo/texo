// Objective-C++ bridge to Chromium (CEF). As the header explains, all C++ stays in this file.
//
// # Structure
//
// - `CTXChromium` handles process-wide startup (dlopen, CefInitialize), the message pump and CefShutdown on exit.
// - `CTXChromiumView` is an NSView that hosts the browser view created by CEF.
//   Docking DevTools adds a second view below the first.
// - Each view has a `Client` that handles CEF callbacks for lifecycle events, loading,
//   display, requests, downloads and JS dialogs. The view forwards these to its delegate.
// - `DevToolsObserver` receives DevTools Protocol replies and events. All page interactions
//   use this channel, including JS evaluation, isolated-world script injection, messages
//   from page bindings and navigation with a referrer. No app code runs in the renderer.
//
// # Message pump
//
// On macOS, CEF lacks multi_threaded_message_loop support and `CefRunMessageLoop` would
// take over the event loop that SwiftUI already runs. We use external_message_pump.
// CEF calls `OnScheduleMessagePumpWork(delay)` to request a call to CefDoMessageLoopWork
// after delay milliseconds. A main-thread timer follows cefclient's MainMessageLoopExternalPump.
// Coalesce immediate requests into one main-queue turn. Keep a 33 ms fallback for active pages and downloads,
// including hidden pages and automation. Use 250 ms when all pages are gone or discarded. Immediate requests still wake the pump.
//
// Use NSRunLoopCommonModes so the timer keeps firing in tracking mode during window drags
// and menu interaction. A default-mode timer would freeze the page. Pause CEF work during native
// agent gestures and momentum, then resume once all nested gestures end so long tasks cannot stall scrolling.
#import "include/CEFBridge.h"

#import <objc/message.h>
#import <objc/runtime.h>

#include <map>
#include <set>
#include <string>
#include <vector>

#include "include/cef_app.h"
#include "include/cef_application_mac.h"
#include "include/cef_browser.h"
#include "include/cef_client.h"
#include "include/cef_cookie.h"
#include "include/cef_devtools_message_observer.h"
#include "include/cef_permission_handler.h"
#include "include/cef_request_context.h"
#include "include/cef_version.h"
#include "include/wrapper/cef_library_loader.h"

extern "C" {
extern int* _NSGetArgc(void);
extern char*** _NSGetArgv(void);
}

static NSString* const CTXChromiumErrorDomain = @"com.usetexo.app.chromium";

/// Resolve symlinks to get the real path. Create the directory first if needed because realpath returns NULL for missing paths.
///
/// Use realpath because stringByResolvingSymlinksInPath strips the /private prefix
/// that Chromium needs to check whether cache_path is under the root.
static NSString* RealPath(NSString* path) {
  [[NSFileManager defaultManager] createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:nil];
  char resolved[PATH_MAX];
  if (realpath([path fileSystemRepresentation], resolved)) {
    return [NSString stringWithUTF8String:resolved];
  }
  return path;
}

static NSString* ToNS(const CefString& s) {
  std::string utf8 = s.ToString();
  return [[NSString alloc] initWithBytes:utf8.data() length:utf8.size() encoding:NSUTF8StringEncoding]
             ?: @"";
}

static CefString ToCef(NSString* s) {
  return CefString(std::string([s UTF8String] ?: ""));
}

static NSError* MakeError(NSInteger code, NSString* message) {
  return [NSError errorWithDomain:CTXChromiumErrorDomain code:code userInfo:@{NSLocalizedDescriptionKey : message}];
}

static id ParseJSON(const void* bytes, size_t size) {
  if (size == 0) {
    return @{};
  }
  NSData* data = [NSData dataWithBytes:bytes length:size];
  id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  return parsed ?: @{};
}

// MARK: - CefAppProtocol on NSApplication

// CEF requires NSApp to implement CefAppProtocol (isHandlingSendEvent) so it can detect
// an active sendEvent and decide whether to reenter nested run loops during modal dialogs or drags.
//
// SwiftUI creates NSApplication itself and may ignore NSPrincipalClass in Info.plist.
// At runtime, subclass the current class of NSApp, add the three methods and switch
// to that subclass with object_setClass. Using the current class preserves SwiftUI's
// overrides. Install it before SwiftUI views register for KVO. Changing the isa of
// an NSKVONotifying subclass breaks KVO's observationInfo lookup and crashes the app.
static BOOL gHandlingSendEvent = NO;

static void InstallAppProtocol(void) {
  NSApplication* app = [NSApplication sharedApplication];
  if ([app conformsToProtocol:@protocol(CefAppProtocol)]) {
    return;
  }
  Class base = object_getClass(app);
  const char* name = [[NSString stringWithFormat:@"CTXChromium_%s", class_getName(base)] UTF8String];
  Class sub = objc_allocateClassPair(base, name, 0);
  if (!sub) {
    return;
  }
  IMP isHandling = imp_implementationWithBlock(^BOOL(id self) {
    return gHandlingSendEvent;
  });
  IMP setHandling = imp_implementationWithBlock(^(id self, BOOL value) {
    gHandlingSendEvent = value;
  });
  IMP sendEvent = imp_implementationWithBlock(^(id self, NSEvent* event) {
    CefScopedSendingEvent sending;
    struct objc_super sup = {self, base};
    ((void (*)(struct objc_super*, SEL, id))objc_msgSendSuper)(&sup, @selector(sendEvent:), event);
  });
  class_addMethod(sub, @selector(isHandlingSendEvent), isHandling, "c@:");
  class_addMethod(sub, @selector(setHandlingSendEvent:), setHandling, "v@:c");
  class_addMethod(sub, @selector(sendEvent:), sendEvent, "v@:@");
  class_addProtocol(sub, @protocol(CefAppProtocol));
  objc_registerClassPair(sub);
  object_setClass(app, sub);
}

// MARK: - Message pump

namespace {

bool FastPumpNeeded();
extern bool gReady;
std::set<uint32_t> activeDownloads;

class Pump {
 public:
  static Pump& shared() {
    static Pump* pump = new Pump();
    return *pump;
  }

  // May run on any thread.
  void schedule(int64_t delay_ms) {
    if ([NSThread isMainThread]) {
      onSchedule(delay_ms);
      return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
      onSchedule(delay_ms);
    });
  }

  void setTranscriptScrollActive(bool active) {
    if (!gReady) return;
    if (active) ++deferralCount_;
    else {
      if (deferralCount_ == 0) return;
      --deferralCount_;
    }
    if (deferralCount_ > 0) {
      killTimer();
      immediateNeeded_ = true;
    } else {
      onSchedule(0);
    }
  }

  void stop() {
    stopped_ = true;
    immediateNeeded_ = false;
    killTimer();
  }
  NSDictionary<NSString*, NSNumber*>* metrics() const {
    return @{@"work": @(workCount_), @"immediatePosted": @(immediatePosted_),
             @"coalesced": @(coalesced_), @"fallback": @(fallbackCount_),
             @"fallbackDelayMS": @(FastPumpNeeded() ? kMaxDelayMs : kIdleDelayMs),
             @"deferred": @(deferralCount_)};
  }
  bool probeCoalescing() {
    if (!getenv("TEXO_PROBE") || ![NSThread isMainThread] || stopped_ || working_) return false;
    const auto posted = immediatePosted_, merged = coalesced_;
    for (int i = 0; i < 1000; ++i) onSchedule(0);
    const bool bounded = immediatePosted_ - posted <= 1 && coalesced_ - merged >= 999;
    onSchedule(10); // A newer delayed request cancels the pending immediate turn.
    const bool cancelled = !immediateNeeded_ && timer_ != nil;
    return bounded && cancelled;
  }
  bool probeScrollDeferral() {
    if (!getenv("TEXO_PROBE") || ![NSThread isMainThread] || stopped_ || working_ || deferralCount_ != 0) return false;
    const auto posted = immediatePosted_;
    setTranscriptScrollActive(true);
    setTranscriptScrollActive(true);
    onSchedule(0);
    const bool held = deferralCount_ == 2 && timer_ == nil && immediatePosted_ == posted;
    setTranscriptScrollActive(false);
    onSchedule(0);
    const bool stillHeld = deferralCount_ == 1 && timer_ == nil && immediatePosted_ == posted;
    setTranscriptScrollActive(false);
    const bool resumed = deferralCount_ == 0 && immediateNeeded_ && immediatePosted_ - posted <= 1;
    return held && stillHeld && resumed;
  }

 private:
  static constexpr int64_t kPlaceholder = -1;
  static constexpr int64_t kMaxDelayMs = 1000 / 30;
  static constexpr int64_t kIdleDelayMs = 250;

  void onSchedule(int64_t delay_ms) {
    if (stopped_) {
      return;
    }
    if (deferralCount_ > 0) {
      killTimer();
      immediateNeeded_ = true;
      return;
    }
    if (delay_ms == kPlaceholder && timer_) {
      return;
    }
    killTimer();
    if (delay_ms <= 0 && delay_ms != kPlaceholder) {
      if (working_) { reentered_ = true; return; }
      immediateNeeded_ = true;
      if (immediateQueued_) { ++coalesced_; return; }
      immediateQueued_ = true; ++immediatePosted_;
      // A burst needs one main-queue turn, never one block per request.
      dispatch_async(dispatch_get_main_queue(), ^{
        immediateQueued_ = false;
        if (!immediateNeeded_ || stopped_) return;
        immediateNeeded_ = false;
        doWork();
      });
      return;
    }
    if (delay_ms == kPlaceholder && immediateNeeded_) { return; }
    immediateNeeded_ = false;
    const bool placeholder = delay_ms == kPlaceholder;
    const int64_t maximum = FastPumpNeeded() ? kMaxDelayMs : kIdleDelayMs;
    if (delay_ms > maximum || placeholder) {
      delay_ms = maximum;
    }
    timer_ = [NSTimer timerWithTimeInterval:delay_ms / 1000.0
                                    repeats:NO
                                      block:^(NSTimer*) {
                                        timer_ = nil;
                                        if (placeholder) ++fallbackCount_;
                                        doWork();
                                      }];
    [[NSRunLoop mainRunLoop] addTimer:timer_ forMode:NSRunLoopCommonModes];
  }

  void doWork() {
    if (stopped_ || deferralCount_ > 0) {
      return;
    }
    if (working_) {
      reentered_ = true;
      return;
    }
    working_ = true;
    reentered_ = false;
    ++workCount_;
    CefDoMessageLoopWork();
    working_ = false;
    if (reentered_) {
      onSchedule(0);
    } else if (!timer_) {
      onSchedule(kPlaceholder);
    }
  }

  void killTimer() {
    [timer_ invalidate];
    timer_ = nil;
  }

  NSTimer* timer_ = nil;
  bool working_ = false;
  bool reentered_ = false;
  bool stopped_ = false;
  bool immediateQueued_ = false;
  bool immediateNeeded_ = false;
  uint64_t workCount_ = 0, immediatePosted_ = 0, coalesced_ = 0, fallbackCount_ = 0;
  uint64_t deferralCount_ = 0;
};

class App : public CefApp, public CefBrowserProcessHandler {
 public:
  CefRefPtr<CefBrowserProcessHandler> GetBrowserProcessHandler() override { return this; }

  void OnBeforeCommandLineProcessing(const CefString& process_type,
                                     CefRefPtr<CefCommandLine> command_line) override {
    if (!process_type.empty()) {
      return;
    }
    // Web pages here are workspaces, so even background tabs such as live chats need to keep
    // running, so prevent Chromium from throttling their timers to once a minute.
    command_line->AppendSwitch("disable-background-timer-throttling");
    // This app embeds Chromium. Disable Chrome's Google sync and error reporting.
    command_line->AppendSwitch("disable-sync");
    command_line->AppendSwitch("no-first-run");
    // The mini player navigates to each new video programmatically. Without a user gesture
    // on the page, Chromium's default autoplay policy would block playback with sound. This switch
    // applies to the whole process, so videos in regular tabs can also autoplay with sound.
    // WebKit lets us grant this permission to the player alone.
    command_line->AppendSwitchWithValue("autoplay-policy", "no-user-gesture-required");
    // **Keep credentials out of Keychain.** On macOS, Chromium normally stores the encryption
    // key for cookies and site data in the login keychain under “<app> Safe Storage”. This
    // prompts on first use and may prompt again after each signing change. We keep web passwords
    // in `WebCredentialVault` and agent keys in settings.json. The mock keychain uses a fixed
    // built-in key so cookies still persist on disk across launches without Keychain access.
    command_line->AppendSwitch("use-mock-keychain");
    // With Chrome bootstrap, Chrome handles 401 responses with a login dialog that Alloy cannot
    // display. Requests hang and `GetAuthCredentials` never fires. This switch returns control
    // to the app (CEF issue #3603).
    command_line->AppendSwitch("disable-chrome-login-prompt");
    // For diagnostics, append TEXO_CHROMIUM_EXTRA_SWITCHES="--a --b=c" verbatim.
    if (const char* extra = getenv("TEXO_CHROMIUM_EXTRA_SWITCHES")) {
      for (NSString* item in [[NSString stringWithUTF8String:extra] componentsSeparatedByString:@" "]) {
        NSString* trimmed = [item stringByReplacingOccurrencesOfString:@"--" withString:@"" options:0 range:NSMakeRange(0, MIN(2, item.length))];
        if (trimmed.length == 0) continue;
        NSRange eq = [trimmed rangeOfString:@"="];
        if (eq.location == NSNotFound) {
          command_line->AppendSwitch(ToCef(trimmed));
        } else {
          command_line->AppendSwitchWithValue(ToCef([trimmed substringToIndex:eq.location]),
                                              ToCef([trimmed substringFromIndex:eq.location + 1]));
        }
      }
    }
  }

  void OnScheduleMessagePumpWork(int64_t delay_ms) override { Pump::shared().schedule(delay_ms); }

 private:
  IMPLEMENT_REFCOUNTING(App);
};

}  // namespace

// MARK: - Callback objects

@interface CTXChromiumAuthCallback () {
  CefRefPtr<CefAuthCallback> _callback;
}
- (instancetype)initWithCallback:(CefRefPtr<CefAuthCallback>)callback;
@end

@implementation CTXChromiumAuthCallback
- (instancetype)initWithCallback:(CefRefPtr<CefAuthCallback>)callback {
  if ((self = [super init])) {
    _callback = callback;
  }
  return self;
}
- (void)resumeWithUser:(NSString*)user password:(NSString*)password {
  if (_callback) {
    _callback->Continue(ToCef(user), ToCef(password));
    _callback = nullptr;
  }
}
- (void)cancel {
  if (_callback) {
    _callback->Cancel();
    _callback = nullptr;
  }
}
- (void)dealloc {
  // Dropping an unanswered callback cancels the request. Retaining it would leave the request pending forever.
  if (_callback) {
    _callback->Cancel();
  }
}
@end

@interface CTXChromiumDownload () {
  CefRefPtr<CefBeforeDownloadCallback> _before;
  CefRefPtr<CefDownloadItemCallback> _control;
}
- (instancetype)initWithItem:(CefRefPtr<CefDownloadItem>)item
               suggestedName:(const CefString&)suggested
                      before:(CefRefPtr<CefBeforeDownloadCallback>)before;
- (void)updateFromItem:(CefRefPtr<CefDownloadItem>)item control:(CefRefPtr<CefDownloadItemCallback>)control;
@end

@implementation CTXChromiumDownload
- (instancetype)initWithItem:(CefRefPtr<CefDownloadItem>)item
               suggestedName:(const CefString&)suggested
                      before:(CefRefPtr<CefBeforeDownloadCallback>)before {
  if ((self = [super init])) {
    _identifier = item->GetId();
    _url = ToNS(item->GetURL());
    _suggestedName = ToNS(suggested);
    _mimeType = ToNS(item->GetMimeType());
    _before = before;
    [self updateFromItem:item control:nullptr];
  }
  return self;
}
- (void)updateFromItem:(CefRefPtr<CefDownloadItem>)item control:(CefRefPtr<CefDownloadItemCallback>)control {
  _totalBytes = item->GetTotalBytes();
  _receivedBytes = item->GetReceivedBytes();
  _isComplete = item->IsComplete();
  _isCanceled = item->IsCanceled();
  _isInterrupted = item->IsInterrupted();
  CefString path = item->GetFullPath();
  _fullPath = path.empty() ? nil : ToNS(path);
  if (control) {
    _control = control;
  }
}
- (void)acceptToPath:(NSString*)path {
  if (_before) {
    _before->Continue(ToCef(path), false);
    _before = nullptr;
  }
}
- (void)cancel {
  if (_before) {
    _before = nullptr;  // Dropping the callback without calling Continue cancels the download.
  }
  if (_control) {
    _control->Cancel();
    _control = nullptr;
  }
}
@end

// MARK: - Private view interface

@interface CTXChromiumView ()
- (BOOL)handleExplicitBrowserClose:(CefRefPtr<CefBrowser>)browser;
- (void)handleBrowserCreated:(CefRefPtr<CefBrowser>)browser;
- (void)handleBrowserClosing;
- (void)handleTitle:(const CefString&)title;
- (void)handleAddress:(const CefString&)url;
- (void)handleLoading:(bool)loading back:(bool)back forward:(bool)forward;
- (void)handleLoadStart:(const CefString&)url;
- (void)handleLoadEnd:(const CefString&)url status:(int)status;
- (void)handleLoadError:(const CefString&)url code:(int)code text:(const CefString&)text;
- (void)handleFavicons:(const std::vector<CefString>&)urls;
- (void)handlePopup:(const CefString&)url;
- (void)handleRenderTerminated:(int)status;
- (void)handleFullscreen:(bool)fullscreen;
- (BOOL)handleBeforeBrowse:(const CefString&)url isRedirect:(bool)isRedirect;
- (BOOL)handleBeforeUnloadWithCallback:(CefRefPtr<CefJSDialogCallback>)callback;
- (BOOL)handleAuthHost:(const CefString&)host
                  port:(int)port
             originURL:(const CefString&)originURL
                 realm:(const CefString&)realm
                scheme:(const CefString&)scheme
               isProxy:(bool)isProxy
              callback:(CefRefPtr<CefAuthCallback>)callback;
- (BOOL)handleBeforeDownload:(CefRefPtr<CefDownloadItem>)item
               suggestedName:(const CefString&)name
                    callback:(CefRefPtr<CefBeforeDownloadCallback>)callback;
- (void)handleDownloadUpdated:(CefRefPtr<CefDownloadItem>)item callback:(CefRefPtr<CefDownloadItemCallback>)callback;
- (void)handleDevToolsResult:(int)messageID success:(bool)success json:(const void*)bytes size:(size_t)size;
- (void)handleDevToolsEvent:(const CefString&)method json:(const void*)bytes size:(size_t)size;
- (void)handleDevToolsBrowserCreated:(CefRefPtr<CefBrowser>)browser;
- (void)handleDevToolsBrowserClosing;
- (CefRefPtr<CefClient>)devToolsClientForPopup;
- (void)relayout;
- (void)handleNativeCursor:(NSCursor*)cursor;
@end

namespace {

class Client : public CefClient,
               public CefLifeSpanHandler,
               public CefLoadHandler,
               public CefDisplayHandler,
               public CefRequestHandler,
               public CefDownloadHandler,
               public CefJSDialogHandler,
               public CefPermissionHandler {
 public:
  explicit Client(CTXChromiumView* view) : view_(view) {}
  CefRefPtr<CefPermissionHandler> GetPermissionHandler() override { return this; }

  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
  CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }
  CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }
  CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }
  CefRefPtr<CefDownloadHandler> GetDownloadHandler() override { return this; }
  CefRefPtr<CefJSDialogHandler> GetJSDialogHandler() override { return this; }
  bool OnCursorChange(CefRefPtr<CefBrowser> browser, CefCursorHandle cursor,
                      cef_cursor_type_t type, const CefCursorInfo& custom_cursor_info) override {
    [view_ handleNativeCursor:(__bridge NSCursor*)cursor];
    return false;  // Keep Chromium and Cocoa's native handling.
  }

  // Lifecycle
  void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
    if (browser->IsPopup()) {
      return;
    }
    [view_ handleBrowserCreated:browser];
  }
  void OnBeforeClose(CefRefPtr<CefBrowser> browser) override {
    if (browser->IsPopup()) {
      return;
    }
    [view_ handleBrowserClosing];
  }
  bool DoClose(CefRefPtr<CefBrowser> browser) override {
    if (browser->IsPopup()) return false;
    return [view_ handleExplicitBrowserClose:browser];
  }
  // With Chrome bootstrap, DevTools requires a top-level Chrome-style window created
  // by CEF. It rejects parent_view. Wire callbacks to DevToolsClient to track creation
  // and destruction, and let CEF create the window with its defaults.
  void OnBeforeDevToolsPopup(CefRefPtr<CefBrowser> browser,
                             CefWindowInfo& windowInfo,
                             CefRefPtr<CefClient>& client,
                             CefBrowserSettings& settings,
                             CefRefPtr<CefDictionaryValue>& extra_info,
                             bool* use_default_window) override {
    client = [view_ devToolsClientForPopup];
    *use_default_window = true;
  }
  bool OnBeforePopup(CefRefPtr<CefBrowser> browser,
                     CefRefPtr<CefFrame> frame,
                     int popup_id,
                     const CefString& target_url,
                     const CefString& target_frame_name,
                     WindowOpenDisposition target_disposition,
                     bool user_gesture,
                     const CefPopupFeatures& popupFeatures,
                     CefWindowInfo& windowInfo,
                     CefRefPtr<CefClient>& client,
                     CefBrowserSettings& settings,
                     CefRefPtr<CefDictionaryValue>& extra_info,
                     bool* no_javascript_access) override {
    [view_ handlePopup:target_url];
    return true;  // Cancel CEF's popup so Swift can decide where to open it.
  }

  // Loading
  void OnLoadingStateChange(CefRefPtr<CefBrowser> browser, bool isLoading, bool canGoBack, bool canGoForward) override {
    [view_ handleLoading:isLoading back:canGoBack forward:canGoForward];
  }
  void OnLoadStart(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, TransitionType) override {
    if (frame->IsMain()) {
      [view_ handleLoadStart:frame->GetURL()];
    }
  }
  void OnLoadEnd(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, int httpStatusCode) override {
    if (frame->IsMain()) {
      [view_ handleLoadEnd:frame->GetURL() status:httpStatusCode];
    }
  }
  void OnLoadError(CefRefPtr<CefBrowser> browser,
                   CefRefPtr<CefFrame> frame,
                   ErrorCode errorCode,
                   const CefString& errorText,
                   const CefString& failedUrl) override {
    if (frame->IsMain()) {
      [view_ handleLoadError:failedUrl code:errorCode text:errorText];
    }
  }

  // Display
  void OnAddressChange(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, const CefString& url) override {
    if (frame->IsMain()) {
      [view_ handleAddress:url];
    }
  }
  void OnTitleChange(CefRefPtr<CefBrowser> browser, const CefString& title) override { [view_ handleTitle:title]; }
  void OnFaviconURLChange(CefRefPtr<CefBrowser> browser, const std::vector<CefString>& icon_urls) override {
    [view_ handleFavicons:icon_urls];
  }
  void OnFullscreenModeChange(CefRefPtr<CefBrowser> browser, bool fullscreen) override {
    [view_ handleFullscreen:fullscreen];
  }

  // Requests
  // Called on the UI thread before each main-frame navigation. Return true to cancel.
  bool OnBeforeBrowse(CefRefPtr<CefBrowser> browser,
                      CefRefPtr<CefFrame> frame,
                      CefRefPtr<CefRequest> request,
                      bool user_gesture,
                      bool is_redirect) override {
    if (!frame->IsMain()) {
      return false;
    }
    return ![view_ handleBeforeBrowse:request->GetURL() isRedirect:is_redirect];
  }
  // This is one of the few CEF callbacks on the IO thread. The reply is already asynchronous
  // (Continue or Cancel), so claim the request here and consult the delegate on the main
  // thread. If it declines, call Cancel to match the default failure behavior.
  bool GetAuthCredentials(CefRefPtr<CefBrowser> browser,
                          const CefString& origin_url,
                          bool isProxy,
                          const CefString& host,
                          int port,
                          const CefString& realm,
                          const CefString& scheme,
                          CefRefPtr<CefAuthCallback> callback) override {
    if (getenv("TEXO_CHROMIUM_DEBUG")) {
      NSLog(@"[cef-auth] GetAuthCredentials host=%@ realm=%@ scheme=%@ proxy=%d", ToNS(host), ToNS(realm), ToNS(scheme), isProxy);
    }
    __weak CTXChromiumView* weak = view_;
    NSString* hostString = ToNS(host);
    NSString* originString = ToNS(origin_url);
    NSString* realmString = ToNS(realm);
    NSString* schemeString = ToNS(scheme);
    dispatch_async(dispatch_get_main_queue(), ^{
      CTXChromiumView* view = weak;
      BOOL handled = view && [view handleAuthHost:ToCef(hostString)
                                             port:port
                                        originURL:ToCef(originString)
                                            realm:ToCef(realmString)
                                           scheme:ToCef(schemeString)
                                          isProxy:isProxy
                                         callback:callback];
      if (!handled) {
        callback->Cancel();
      }
    });
    return true;
  }
  void OnRenderProcessTerminated(CefRefPtr<CefBrowser> browser,
                                 TerminationStatus status,
                                 int error_code,
                                 const CefString& error_string) override {
    [view_ handleRenderTerminated:status];
  }

  // Downloads
  bool OnBeforeDownload(CefRefPtr<CefBrowser> browser,
                        CefRefPtr<CefDownloadItem> download_item,
                        const CefString& suggested_name,
                        CefRefPtr<CefBeforeDownloadCallback> callback) override {
    activeDownloads.insert(download_item->GetId());
    return [view_ handleBeforeDownload:download_item suggestedName:suggested_name callback:callback];
  }
  void OnDownloadUpdated(CefRefPtr<CefBrowser> browser,
                         CefRefPtr<CefDownloadItem> download_item,
                         CefRefPtr<CefDownloadItemCallback> callback) override {
    if (download_item->IsInProgress()) activeDownloads.insert(download_item->GetId());
    else activeDownloads.erase(download_item->GetId());
    [view_ handleDownloadUpdated:download_item callback:callback];
  }

  // Permissions. Alloy defaults to IGNORE for unhandled requests. It displays no prompt and
  // sends no reply, leaving pages on 127.0.0.1 or the intranet loading indefinitely. Chromium
  // checks Local Network Access before opening each local address. Local and intranet services
  // are central to this development workspace, so always allow local network access. As with
  // WKWebView, deny other requests (camera, notifications, location, etc.) since the app has no UI for them.
  bool OnShowPermissionPrompt(CefRefPtr<CefBrowser> browser,
                              uint64_t prompt_id,
                              const CefString& requesting_origin,
                              uint32_t requested_permissions,
                              CefRefPtr<CefPermissionPromptCallback> callback) override {
    const uint32_t local = (1u << 25) | CEF_PERMISSION_TYPE_LOCAL_NETWORK;  // 1<<25 = LOCAL_NETWORK_ACCESS (availability depends on the API version)
    if ((requested_permissions & ~local) == 0) {
      callback->Continue(CEF_PERMISSION_RESULT_ACCEPT);
    } else {
      callback->Continue(CEF_PERMISSION_RESULT_DENY);
    }
    return true;
  }

  // Handle only beforeunload. Let CEF display alert, confirm and prompt dialogs.
  bool OnBeforeUnloadDialog(CefRefPtr<CefBrowser> browser,
                            const CefString& message_text,
                            bool is_reload,
                            CefRefPtr<CefJSDialogCallback> callback) override {
    return [view_ handleBeforeUnloadWithCallback:callback];
  }

 private:
  __weak CTXChromiumView* view_;
  IMPLEMENT_REFCOUNTING(Client);
};

/// Track only creation and destruction callbacks for the DevTools browser.
class DevToolsClient : public CefClient, public CefLifeSpanHandler {
 public:
  explicit DevToolsClient(CTXChromiumView* view) : view_(view) {}
  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
  void OnAfterCreated(CefRefPtr<CefBrowser> browser) override { [view_ handleDevToolsBrowserCreated:browser]; }
  void OnBeforeClose(CefRefPtr<CefBrowser> browser) override { [view_ handleDevToolsBrowserClosing]; }

 private:
  __weak CTXChromiumView* view_;
  IMPLEMENT_REFCOUNTING(DevToolsClient);
};

class DevToolsObserver : public CefDevToolsMessageObserver {
 public:
  explicit DevToolsObserver(CTXChromiumView* view) : view_(view) {}
  void OnDevToolsMethodResult(CefRefPtr<CefBrowser>, int message_id, bool success, const void* result, size_t size)
      override {
    [view_ handleDevToolsResult:message_id success:success json:result size:size];
  }
  void OnDevToolsEvent(CefRefPtr<CefBrowser>, const CefString& method, const void* params, size_t size) override {
    [view_ handleDevToolsEvent:method json:params size:size];
  }

 private:
  __weak CTXChromiumView* view_;
  IMPLEMENT_REFCOUNTING(DevToolsObserver);
};

// Reuse one request context per cache path. Separate contexts would have separate cookie jars.
std::map<std::string, CefRefPtr<CefRequestContext>>& Contexts() {
  static auto* contexts = new std::map<std::string, CefRefPtr<CefRequestContext>>();
  return *contexts;
}

CefRefPtr<CefRequestContext> ContextForCache(NSString* cachePath) {
  if (cachePath.length == 0) {
    return CefRequestContext::GetGlobalContext();
  }
  std::string key([RealPath(cachePath) UTF8String]);
  auto& contexts = Contexts();
  auto found = contexts.find(key);
  if (found != contexts.end()) {
    return found->second;
  }
  CefRequestContextSettings settings;
  CefString(&settings.cache_path).FromString(key);
  settings.persist_session_cookies = 1;
  auto context = CefRequestContext::CreateContext(settings, nullptr);
  contexts[key] = context;
  return context;
}

// Delete directories marked by forgetCache on the previous run before Chromium starts.
void PurgeMarkedCaches(NSString* rootCache) {
  NSFileManager* fm = [NSFileManager defaultManager];
  for (NSString* name in [fm contentsOfDirectoryAtPath:rootCache error:nil]) {
    if (![name hasPrefix:@"profile-"]) {
      continue;
    }
    NSString* dir = [rootCache stringByAppendingPathComponent:name];
    if ([fm fileExistsAtPath:[dir stringByAppendingPathComponent:@".purge"]]) {
      [fm removeItemAtPath:dir error:nil];
    }
  }
  // Remove empty directories left by an older layout that nested profiles under profiles/<uuid>, where Chromium could not create them.
  NSString* legacy = [rootCache stringByAppendingPathComponent:@"profiles"];
  BOOL empty = YES;
  for (NSString* name in [fm contentsOfDirectoryAtPath:legacy error:nil]) {
    NSArray* inside = [fm contentsOfDirectoryAtPath:[legacy stringByAppendingPathComponent:name] error:nil];
    if (inside.count > 0) empty = NO;
  }
  if (empty) {
    [fm removeItemAtPath:legacy error:nil];
  }
}

class DeleteCookiesDone : public CefDeleteCookiesCallback {
 public:
  explicit DeleteCookiesDone(void (^completion)(void)) : completion_(completion) {}
  void OnComplete(int) override {
    if (completion_) {
      void (^c)(void) = completion_;
      dispatch_async(dispatch_get_main_queue(), ^{
        c();
      });
    }
  }

 private:
  void (^completion_)(void);
  IMPLEMENT_REFCOUNTING(DeleteCookiesDone);
};

NSHashTable<CTXChromiumView*>* LiveViews() {
  static NSHashTable* views = [NSHashTable weakObjectsHashTable];
  return views;
}

bool FastPumpNeeded() {
  if (!activeDownloads.empty()) return true;
  // Hidden pages, media and agent browsers keep normal scheduling. Only an
  // empty/discarded browser lifecycle gets the slower safety poll; explicit
  // CEF callbacks still interrupt it immediately.
  for (CTXChromiumView* view in LiveViews()) {
    if (!view.isPageDiscarded || view.hasDevTools) return true;
  }
  return false;
}

bool gReady = false;

}  // namespace

// MARK: - CTXChromium

@implementation CTXChromium

+ (NSDictionary<NSString*, NSNumber*>*)messagePumpMetrics { return Pump::shared().metrics(); }
+ (BOOL)probeMessagePumpCoalescing { return Pump::shared().probeCoalescing(); }
+ (BOOL)probeTranscriptScrollDeferral { return Pump::shared().probeScrollDeferral(); }
+ (void)setTranscriptScrollActive:(BOOL)active { Pump::shared().setTranscriptScrollActive(active); }

+ (void)prepareApplication {
  InstallAppProtocol();
}

+ (BOOL)bootstrapWithFrameworksDirectory:(NSString*)frameworksDirectory
                        helperExecutable:(NSString*)helperExecutable
                              mainBundle:(NSString*)mainBundle
                               rootCache:(NSString*)rootCache
                                  locale:(NSString*)locale
                                   error:(NSError**)error {
  if (gReady) {
    return YES;
  }
  NSString* framework = [frameworksDirectory
      stringByAppendingPathComponent:@"Chromium Embedded Framework.framework/Chromium Embedded Framework"];
  if (![[NSFileManager defaultManager] fileExistsAtPath:framework]) {
    if (error) *error = MakeError(1, [@"找不到 " stringByAppendingString:framework]);
    return NO;
  }
  if (![[NSFileManager defaultManager] isExecutableFileAtPath:helperExecutable]) {
    if (error) *error = MakeError(2, [@"找不到 helper：" stringByAppendingString:helperExecutable]);
    return NO;
  }
  if (!cef_load_library([framework fileSystemRepresentation])) {
    if (error) *error = MakeError(3, @"Chromium framework 加载失败");
    return NO;
  }

  InstallAppProtocol();

  // Chromium resolves the root before checking whether cache_path lies beneath it. It treats
  // /var and /private/var as distinct. A mismatch forces in-memory storage and loses logins on exit.
  // Resolve symlinks on both sides and for every later cache path (see ContextForCache).
  rootCache = RealPath(rootCache);
  PurgeMarkedCaches(rootCache);

  CefSettings settings;
  settings.no_sandbox = 0;
  settings.external_message_pump = 1;
  settings.log_severity = LOGSEVERITY_WARNING;
  settings.persist_session_cookies = 1;
  // Avoid a white flash before the first paint in dark mode.
  settings.background_color = CefColorSetARGB(255, 0x1e, 0x1e, 0x1e);
  CefString(&settings.framework_dir_path)
      .FromString([[frameworksDirectory stringByAppendingPathComponent:@"Chromium Embedded Framework.framework"]
          UTF8String]);
  CefString(&settings.browser_subprocess_path).FromString([helperExecutable UTF8String]);
  if (mainBundle.length > 0) {
    CefString(&settings.main_bundle_path).FromString([mainBundle UTF8String]);
  }
  CefString(&settings.root_cache_path).FromString([rootCache UTF8String]);
  CefString(&settings.cache_path).FromString([[rootCache stringByAppendingPathComponent:@"default"] UTF8String]);
  CefString(&settings.log_file).FromString([[rootCache stringByAppendingPathComponent:@"chromium.log"] UTF8String]);
  if (locale.length > 0) {
    CefString(&settings.locale).FromString([locale UTF8String]);
    CefString(&settings.accept_language_list).FromString([locale UTF8String]);
  }

  CefMainArgs args(*_NSGetArgc(), *_NSGetArgv());
  CefRefPtr<App> app(new App());
  if (!CefInitialize(args, settings, app, nullptr)) {
    if (error) *error = MakeError(4, @"CefInitialize 失败（看 chromium.log；同一份数据目录被另一个进程占着也会这样）");
    return NO;
  }
  gReady = true;

  [[NSNotificationCenter defaultCenter] addObserverForName:NSApplicationWillTerminateNotification
                                                    object:nil
                                                     queue:[NSOperationQueue mainQueue]
                                                usingBlock:^(NSNotification*) {
                                                  [CTXChromium shutdown];
                                                }];
  return YES;
}

+ (BOOL)isReady {
  return gReady;
}

+ (NSString*)chromiumVersion {
  return [NSString stringWithFormat:@"%d.%d.%d.%d", CHROME_VERSION_MAJOR, CHROME_VERSION_MINOR, CHROME_VERSION_BUILD,
                                    CHROME_VERSION_PATCH];
}

+ (NSString*)userAgent {
  // CEF has no API for the default UA. Follow Chromium's format to match what it sends.
  return [NSString stringWithFormat:@"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
                                    @"(KHTML, like Gecko) Chrome/%d.0.0.0 Safari/537.36",
                                    CHROME_VERSION_MAJOR];
}

+ (void)forgetCache:(NSString*)cachePath completion:(void (^)(void))completion {
  // Persist the marker first so the next launch deletes the whole directory even if the app exits mid-cleanup.
  cachePath = RealPath(cachePath);
  [[NSData data] writeToFile:[cachePath stringByAppendingPathComponent:@".purge"] atomically:YES];
  if (!gReady) {
    if (completion) completion();
    return;
  }
  auto context = ContextForCache(cachePath);
  auto manager = context->GetCookieManager(nullptr);
  if (!manager || !manager->DeleteCookies(CefString(), CefString(), new DeleteCookiesDone(completion))) {
    if (completion) completion();
  }
}

+ (void)shutdown {
  if (!gReady) {
    return;
  }
  gReady = false;
  for (CTXChromiumView* view in [LiveViews() allObjects]) {
    [view closeBrowser];
  }
  // Let shutdown finish. OnBeforeClose takes several passes through the message loop.
  for (int i = 0; i < 20; i++) {
    CefDoMessageLoopWork();
    [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
  }
  Pump::shared().stop();
  Contexts().clear();
  CefShutdown();
}

@end

// MARK: - Divider

/// The toolbar between the page and docked DevTools doubles as a draggable divider.
/// The two buttons on the right detach and close DevTools. Docking hides the title bar,
/// and Chrome's standalone DevTools frontend has no close button of its own, so this one is essential.
@interface CTXSplitHandle : NSView
@property(nonatomic, copy, nullable) void (^onDrag)(CGFloat deltaY);
@property(nonatomic, copy, nullable) void (^onClose)(void);
@property(nonatomic, copy, nullable) void (^onDetach)(void);
@end

@implementation CTXSplitHandle {
  NSButton* _closeButton;
  NSButton* _detachButton;
}
- (instancetype)initWithFrame:(NSRect)frame {
  if ((self = [super initWithFrame:frame])) {
    self.wantsLayer = YES;
    _detachButton = [self makeButton:@"macwindow" tip:@"改成独立窗口" action:@selector(detach:)];
    _closeButton = [self makeButton:@"xmark" tip:@"关闭调试工具" action:@selector(close:)];
    [self addSubview:_detachButton];
    [self addSubview:_closeButton];
  }
  return self;
}
- (BOOL)wantsUpdateLayer { return YES; }
- (void)updateLayer {
  [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
    self.layer.backgroundColor = NSColor.windowBackgroundColor.CGColor;
  }];
}
- (NSButton*)makeButton:(NSString*)symbol tip:(NSString*)tip action:(SEL)action {
  NSImage* image = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:tip];
  NSButton* button = [NSButton buttonWithImage:image target:self action:action];
  button.bezelStyle = NSBezelStyleInline;
  button.bordered = NO;
  button.contentTintColor = NSColor.labelColor;
  button.toolTip = tip;
  button.imageScaling = NSImageScaleProportionallyDown;
  return button;
}
- (void)layout {
  [super layout];
  CGFloat h = self.bounds.size.height;
  CGFloat w = self.bounds.size.width;
  _closeButton.frame = NSMakeRect(w - h - 4, 0, h, h);
  _detachButton.frame = NSMakeRect(w - 2 * h - 8, 0, h, h);
}
- (void)close:(id)sender {
  if (self.onClose) self.onClose();
}
- (void)detach:(id)sender {
  if (self.onDetach) self.onDetach();
}
- (void)resetCursorRects {
  NSRect drag = self.bounds;
  drag.size.width = MAX(drag.size.width - 2 * self.bounds.size.height - 12, 0);
  [self addCursorRect:drag cursor:[NSCursor resizeUpDownCursor]];
}
- (void)mouseDragged:(NSEvent*)event {
  if (self.onDrag) {
    self.onDrag(event.deltaY);
  }
}
@end

// MARK: - CTXChromiumView

static NSString* const kAboutBlank = @"about:blank";

@implementation CTXChromiumView {
  NSCursor* _nativeCursorForProbe;
  CefRefPtr<CefBrowser> _browser;
  CefRefPtr<Client> _client;
  CefRefPtr<CefRegistration> _devToolsRegistration;
  NSString* _cachePath;
  NSString* _pendingURL;
  BOOL _closed;
  BOOL _profileCreationPending;
  BOOL _profileExternalBrowser;
  NSMutableArray<void (^)(BOOL)>* _profileCloseCallbacks;
  CTXChromiumView* _profileCloseKeepAlive;
  NSMutableDictionary<NSNumber*, void (^)(NSDictionary*, NSError*)>* _devToolsCompletions;
  int _nextDevToolsMessageID;
  NSMutableDictionary<NSNumber*, CTXChromiumDownload*>* _downloads;

  // Script channel
  BOOL _protocolReady;                          // Runtime and Page enabled, main frame ID known
  NSString* _mainFrameID;
  NSMutableDictionary<NSNumber*, NSDictionary*>* _contexts;  // Execution context ID → {origin, frameId, name}
  NSMutableArray<NSDictionary*>* _scripts;      // {source, world}
  NSMutableArray<NSDictionary*>* _bindings;     // {name, world}

  // DevTools window
  CefRefPtr<CefBrowser> _devToolsBrowser;
  CefRefPtr<DevToolsClient> _devToolsClient;
  BOOL _devToolsEmbedded;
  CGFloat _devToolsHeight;
  CTXSplitHandle* _divider;

  // Page eviction
  BOOL _discarding;
  BOOL _discarded;
  void (^_discardCompletion)(BOOL);
}

+ (NSSize)devToolsMinimumSize {
  return NSMakeSize(500, 340);
}

- (instancetype)initWithFrame:(NSRect)frame cachePath:(NSString*)cachePath initialURL:(NSString*)initialURL {
  return [self initWithFrame:frame cachePath:cachePath initialURL:initialURL externalBrowser:NO];
}

- (instancetype)initWithFrame:(NSRect)frame externalBrowser:(BOOL)externalBrowser {
  return [self initWithFrame:frame cachePath:nil initialURL:nil externalBrowser:externalBrowser];
}

- (instancetype)initWithFrame:(NSRect)frame cachePath:(NSString*)cachePath
                    initialURL:(NSString*)initialURL externalBrowser:(BOOL)externalBrowser {
  if ((self = [super initWithFrame:frame])) {
    _cachePath = [cachePath copy];
    _profileExternalBrowser = externalBrowser;
    _profileCloseCallbacks = [NSMutableArray array];
    _currentURL = initialURL ?: kAboutBlank;
    _title = @"";
    _devToolsCompletions = [NSMutableDictionary dictionary];
    _downloads = [NSMutableDictionary dictionary];
    _contexts = [NSMutableDictionary dictionary];
    _scripts = [NSMutableArray array];
    _bindings = [NSMutableArray array];
    _devToolsHeight = 300;
    self.wantsLayer = YES;
    if (!externalBrowser) [LiveViews() addObject:self];
    if (gReady && !externalBrowser) {
      [self createBrowserWithURL:_currentURL];
    }
  }
  return self;
}

- (instancetype)initWithFrame:(NSRect)frame {
  return [self initWithFrame:frame cachePath:nil initialURL:nil];
}

- (void)dealloc {
  if (_browser && !_closed) {
    // If the browser outlives its view, the renderer keeps running with nothing visible.
    _browser->GetHost()->CloseBrowser(true);
  }
}

- (void)createBrowserWithURL:(NSString*)url {
  _profileCreationPending = YES;
  _client = new Client(self);
  CefWindowInfo info;
  NSRect b = self.bounds;
  info.SetAsChild((__bridge void*)self, CefRect(0, 0, (int)b.size.width, (int)b.size.height));
  CefBrowserSettings settings;
  settings.background_color = CefColorSetARGB(255, 0x1e, 0x1e, 0x1e);
  if (!CefBrowserHost::CreateBrowser(info, _client, ToCef(url), settings, nullptr, ContextForCache(_cachePath))) {
    _profileCreationPending = NO;
    _client = nullptr;
    if (_closed) [self completeProfileClose];
  }
}

- (BOOL)hasBrowser {
  return _browser != nullptr;
}

- (NSCursor*)nativeCursorForProbe { return _nativeCursorForProbe; }
- (void)handleNativeCursor:(NSCursor*)cursor { _nativeCursorForProbe = cursor; }

- (BOOL)isFlipped {
  return NO;
}

// MARK: Layout

- (void)layout {
  [super layout];
  [self relayout];
}

- (void)setFrameSize:(NSSize)newSize {
  [super setFrameSize:newSize];
  [self relayout];
}

- (NSView*)browserView {
  if (!_browser) {
    return nil;
  }
  return (__bridge NSView*)_browser->GetHost()->GetWindowHandle();
}

- (NSView*)devToolsView {
  if (!_devToolsBrowser) {
    return nil;
  }
  return (__bridge NSView*)_devToolsBrowser->GetHost()->GetWindowHandle();
}

static const CGFloat kDividerHeight = 22;

- (NSRect)pageFrame {
  NSRect b = self.bounds;
  if (!_devToolsEmbedded || !_devToolsBrowser) {
    return b;
  }
  CGFloat devHeight = MIN(MAX(_devToolsHeight, 120), MAX(b.size.height - 120, 120));
  CGFloat pageHeight = b.size.height - devHeight - kDividerHeight;
  // In unflipped coordinates, place the page at the top by measuring down from the upper edge.
  return NSMakeRect(0, devHeight + kDividerHeight, b.size.width, MAX(pageHeight, 0));
}

- (void)relayout {
  NSView* bv = [self browserView];
  NSRect page = [self pageFrame];
  if (bv && !NSEqualRects(bv.frame, page)) {
    bv.frame = page;
  }
  if (_devToolsEmbedded && _devToolsBrowser) {
    NSRect dev = NSMakeRect(0, 0, self.bounds.size.width, MAX(page.origin.y - kDividerHeight, 0));
    NSRect divider = NSMakeRect(0, dev.size.height, self.bounds.size.width, kDividerHeight);
    if (!_divider) {
      _divider = [[CTXSplitHandle alloc] initWithFrame:divider];
      __weak CTXChromiumView* weakSelf = self;
      _divider.onDrag = ^(CGFloat deltaY) {
        CTXChromiumView* strong = weakSelf;
        if (!strong) return;
        // Dragging down (deltaY > 0) reduces the height of DevTools.
        strong->_devToolsHeight -= deltaY;
        [strong relayout];
      };
      _divider.onClose = ^{
        [weakSelf closeDevTools];
      };
      _divider.onDetach = ^{
        [weakSelf showDevToolsDetached];
      };
      [self addSubview:_divider];
    }
    _divider.frame = divider;
    [self.window invalidateCursorRectsForView:_divider];
  } else if (_divider) {
    [_divider removeFromSuperview];
    _divider = nil;
  }
  [self applyDevToolsPlacement];
}

- (BOOL)acceptsFirstResponder {
  return YES;
}

- (BOOL)becomeFirstResponder {
  NSView* bv = [self browserView];
  if (bv && self.window) {
    [self.window makeFirstResponder:bv];
    return NO;
  }
  return [super becomeFirstResponder];
}

- (void)focus {
  // Let CEF focus the actual RenderWidgetHostViewCocoa. Making the outer browserView
  // container first responder would steal focus from the native input method.
  if (_browser) {
    _browser->GetHost()->SetFocus(true);
  }
}

// MARK: Navigation

- (void)loadURL:(NSString*)url {
  if (!_browser) {
    _pendingURL = [url copy];
    _currentURL = [url copy];
    return;
  }
  _browser->GetMainFrame()->LoadURL(ToCef(url));
}

- (void)navigateToURL:(NSString*)url referrer:(NSString*)referrer {
  if (referrer.length == 0 || !_browser) {
    [self loadURL:url];
    return;
  }
  [self executeDevToolsMethod:@"Page.navigate" params:@{@"url" : url, @"referrer" : referrer} completion:nil];
}

- (void)loadHTML:(NSString*)html {
  NSString* encoded = [[html dataUsingEncoding:NSUTF8StringEncoding] base64EncodedStringWithOptions:0];
  [self loadURL:[@"data:text/html;charset=utf-8;base64," stringByAppendingString:encoded]];
}

- (void)goBack {
  if (_browser) _browser->GoBack();
}
- (void)goForward {
  if (_browser) _browser->GoForward();
}
- (void)reload {
  if (_browser) _browser->Reload();
}
- (void)reloadIgnoringCache {
  if (_browser) _browser->ReloadIgnoreCache();
}
- (void)stopLoading {
  if (_browser) _browser->StopLoad();
}

- (void)closeBrowser {
  if (_closed) {
    return;
  }
  _closed = YES;
  if (_browser && _devToolsBrowser) {
    _browser->GetHost()->CloseDevTools();
  }
  if (_browser) {
    _browser->GetHost()->CloseBrowser(true);
  }
}

- (void)closeCEFBrowserWithCompletion:(void (^)(BOOL))completion {
  if (_profileExternalBrowser) {
    completion(NO);
    return;
  }
  [_profileCloseCallbacks addObject:[completion copy]];
  _profileCloseKeepAlive = self;
  [self closeBrowser];
  if (!_browser && !_profileCreationPending) [self completeProfileClose];
}

- (void)completeProfileClose {
  if (_profileExternalBrowser || !_closed || _browser || _profileCreationPending) return;
  [LiveViews() removeObject:self];
  NSArray<void (^)(BOOL)>* callbacks = [_profileCloseCallbacks copy];
  [_profileCloseCallbacks removeAllObjects];
  for (void (^callback)(BOOL) in callbacks) callback(YES);
  _profileCloseKeepAlive = nil;
}

- (BOOL)handleExplicitBrowserClose:(CefRefPtr<CefBrowser>)browser {
  if (!_closed || !_browser || !_browser->IsSame(browser)) return NO;
  // CEF's default Alloy macOS close sends performClose: to the entire Main
  // window. Retire only this exact child view instead. CEF observes its real
  // deallocation; OnBeforeClose, not detachment, confirms the lifetime ended.
  NSView* native = [self browserView];
  NSWindow* window = native.window;
  NSResponder* responder = window.firstResponder;
  if ([responder isKindOfClass:[NSView class]] && [(NSView*)responder isDescendantOf:native]) {
    [window makeFirstResponder:nil];
  }
  [native removeFromSuperview];
  return YES;
}

// MARK: Page eviction

static BOOL IsHTTP(NSString* url) {
  NSString* scheme = [[NSURL URLWithString:url] scheme].lowercaseString;
  return [scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"];
}

- (BOOL)isPageDiscarded {
  return _discarded;
}

- (void)discardPageKeepingHistory:(void (^)(BOOL))completion {
  if (!_browser || _discarded || _discarding || _closed) {
    completion(NO);
    return;
  }
  _discarding = YES;
  _discardCompletion = [completion copy];
  if (IsHTTP(_currentURL)) {
    // Replace the page in place to avoid a history entry. OnBeforeUnloadDialog intercepts beforeunload.
    _browser->GetMainFrame()->ExecuteJavaScript(ToCef(@"location.replace('about:blank')"), CefString(), 0);
  } else {
    _browser->GetMainFrame()->LoadURL(ToCef(kAboutBlank));
  }
  __weak CTXChromiumView* weakSelf = self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    CTXChromiumView* strong = weakSelf;
    if (strong && strong->_discarding) {
      // If the blank page has not loaded after five seconds, assume the page blocked navigation
      // by some other means and treat the eviction as unsuccessful.
      [strong finishDiscard:NO];
    }
  });
}

- (void)finishDiscard:(BOOL)ok {
  _discarding = NO;
  _discarded = ok;
  void (^completion)(BOOL) = _discardCompletion;
  _discardCompletion = nil;
  if (completion) {
    completion(ok);
  }
}

- (void)restorePage:(NSString*)url {
  BOOL wasDiscarded = _discarded;
  _discarded = NO;
  _currentURL = [url copy];
  if (!_browser) {
    _pendingURL = [url copy];
    return;
  }
  if (wasDiscarded && IsHTTP(url)) {
    NSData* json = [NSJSONSerialization dataWithJSONObject:@[ url ] options:0 error:nil];
    NSString* literal = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
    // Extract the string literal from `["https://…"]`.
    literal = [literal substringWithRange:NSMakeRange(1, literal.length - 2)];
    _browser->GetMainFrame()->ExecuteJavaScript(
        ToCef([NSString stringWithFormat:@"location.replace(%@)", literal]), CefString(), 0);
  } else {
    _browser->GetMainFrame()->LoadURL(ToCef(url));
  }
}

- (BOOL)handleBeforeUnloadWithCallback:(CefRefPtr<CefJSDialogCallback>)callback {
  if (!_discarding) {
    return NO;  // The user initiated this navigation. Let CEF show its default “Leave this page?” dialog.
  }
  // The page reports unsaved changes. Keep it open to avoid losing work during eviction.
  callback->Continue(false, CefString());
  [self finishDiscard:NO];
  return YES;
}

// MARK: Scripts

- (void)evaluateJavaScript:(NSString*)script {
  if (!_browser) {
    return;
  }
  _browser->GetMainFrame()->ExecuteJavaScript(ToCef(script), _browser->GetMainFrame()->GetURL(), 0);
}

static id UnwrapEvaluate(NSDictionary* result, NSError** error) {
  NSDictionary* exception = result[@"exceptionDetails"];
  if ([exception isKindOfClass:[NSDictionary class]]) {
    NSString* text = exception[@"text"] ?: @"JavaScript 抛了异常";
    NSDictionary* thrown = exception[@"exception"];
    if ([thrown isKindOfClass:[NSDictionary class]] && thrown[@"description"]) {
      text = thrown[@"description"];
    }
    if (error) *error = MakeError(10, text);
    return nil;
  }
  NSDictionary* inner = result[@"result"];
  return [inner isKindOfClass:[NSDictionary class]] ? inner[@"value"] : nil;
}

- (void)evaluateJavaScript:(NSString*)script completion:(void (^)(id, NSError*))completion {
  [self evaluateJavaScript:script contextID:nil userGesture:NO completion:completion];
}

- (void)evaluateJavaScript:(NSString*)script inContext:(NSInteger)contextID completion:(void (^)(id, NSError*))completion {
  [self evaluateJavaScript:script contextID:@(contextID) userGesture:NO completion:completion];
}

- (void)evaluateJavaScript:(NSString*)script
                 inContext:(NSInteger)contextID
             asUserGesture:(BOOL)asUserGesture
                completion:(void (^)(id, NSError*))completion {
  [self evaluateJavaScript:script contextID:@(contextID) userGesture:asUserGesture completion:completion];
}

- (void)evaluateJavaScript:(NSString*)script
                 contextID:(NSNumber*)contextID
               userGesture:(BOOL)userGesture
                completion:(void (^)(id, NSError*))completion {
  NSMutableDictionary* params =
      [@{@"expression" : script, @"returnByValue" : @YES, @"awaitPromise" : @YES} mutableCopy];
  if (contextID) {
    params[@"contextId"] = contextID;
  }
  if (userGesture) {
    params[@"userGesture"] = @YES;
  }
  [self executeDevToolsMethod:@"Runtime.evaluate"
                       params:params
                   completion:^(NSDictionary* result, NSError* error) {
                     if (!completion) return;
                     if (error) {
                       completion(nil, error);
                       return;
                     }
                     NSError* thrown = nil;
                     id value = UnwrapEvaluate(result, &thrown);
                     completion(value, thrown);
                   }];
}

- (NSNumber*)mainFrameContextInWorld:(NSString*)world {
  if (!_mainFrameID) {
    return nil;
  }
  for (NSNumber* key in _contexts) {
    NSDictionary* context = _contexts[key];
    if ([context[@"name"] isEqualToString:world] && [context[@"frameId"] isEqualToString:_mainFrameID]) {
      return key;
    }
  }
  return nil;
}

- (void)withMainFrameWorld:(NSString*)world then:(void (^)(NSNumber* contextID, NSError* error))then {
  NSNumber* existing = [self mainFrameContextInWorld:world];
  if (existing) {
    then(existing, nil);
    return;
  }
  if (!_mainFrameID) {
    then(nil, MakeError(14, @"还不知道主框架是谁（协议还没就绪）"));
    return;
  }
  [self executeDevToolsMethod:@"Page.createIsolatedWorld"
                       params:@{@"frameId" : _mainFrameID, @"worldName" : world}
                   completion:^(NSDictionary* result, NSError* error) {
                     if (error) {
                       then(nil, error);
                       return;
                     }
                     NSNumber* id = result[@"executionContextId"];
                     if (![id isKindOfClass:[NSNumber class]]) {
                       then(nil, MakeError(15, @"createIsolatedWorld 没给上下文 id"));
                       return;
                     }
                     then(id, nil);
                   }];
}

- (void)evaluateJavaScript:(NSString*)script inWorld:(NSString*)world completion:(void (^)(id, NSError*))completion {
  [self withMainFrameWorld:world
                      then:^(NSNumber* contextID, NSError* error) {
                        if (error) {
                          if (completion) completion(nil, error);
                          return;
                        }
                        [self evaluateJavaScript:script contextID:contextID userGesture:NO completion:completion];
                      }];
}

- (void)addUserScript:(NSString*)source inWorld:(NSString*)world {
  NSDictionary* entry = @{@"source" : source, @"world" : world};
  [_scripts addObject:entry];
  if (_protocolReady) {
    [self installScript:entry];
  }
}

- (void)addBinding:(NSString*)name inWorld:(NSString*)world {
  NSDictionary* entry = @{@"name" : name, @"world" : world};
  [_bindings addObject:entry];
  if (_protocolReady) {
    [self installBinding:entry];
  }
}

- (void)installBinding:(NSDictionary*)entry {
  [self executeDevToolsMethod:@"Runtime.addBinding"
                       params:@{@"name" : entry[@"name"], @"executionContextName" : entry[@"world"]}
                   completion:nil];
}

- (void)installScript:(NSDictionary*)entry {
  NSString* world = entry[@"world"];
  NSString* source = entry[@"source"];
  [self executeDevToolsMethod:@"Page.addScriptToEvaluateOnNewDocument"
                       params:@{@"source" : source, @"worldName" : world}
                   completion:nil];
  // Inject once into the open page. Reinstall the binding first in case this call just created the world.
  [self withMainFrameWorld:world
                      then:^(NSNumber* contextID, NSError* error) {
                        if (error) return;
                        for (NSDictionary* binding in self->_bindings) {
                          if ([binding[@"world"] isEqualToString:world]) {
                            [self installBinding:binding];
                          }
                        }
                        [self evaluateJavaScript:source contextID:contextID userGesture:NO completion:nil];
                      }];
}

/// Once the browser exists, enable Runtime and Page events, get the main frame ID,
/// then install all registered scripts and bindings.
- (void)prepareProtocol {
  [self executeDevToolsMethod:@"Runtime.enable" params:nil completion:nil];
  [self executeDevToolsMethod:@"Page.enable" params:nil completion:nil];
  if (getenv("TEXO_CHROMIUM_DEBUG")) {
    [self executeDevToolsMethod:@"Network.enable" params:nil completion:nil];
  }
  [self executeDevToolsMethod:@"Page.getFrameTree"
                       params:nil
                   completion:^(NSDictionary* result, NSError* error) {
                     NSDictionary* frame = result[@"frameTree"][@"frame"];
                     NSString* id = [frame isKindOfClass:[NSDictionary class]] ? frame[@"id"] : nil;
                     if ([id isKindOfClass:[NSString class]]) {
                       self->_mainFrameID = id;
                     }
                     self->_protocolReady = YES;
                     for (NSDictionary* binding in self->_bindings) {
                       [self installBinding:binding];
                     }
                     for (NSDictionary* script in self->_scripts) {
                       [self installScript:script];
                     }
                   }];
}

static CefRefPtr<CefValue> ToCefValue(id value);

static CefRefPtr<CefDictionaryValue> ToCefDictionary(NSDictionary* dict) {
  auto out = CefDictionaryValue::Create();
  for (NSString* key in dict) {
    out->SetValue(ToCef(key), ToCefValue(dict[key]));
  }
  return out;
}

static CefRefPtr<CefValue> ToCefValue(id value) {
  auto out = CefValue::Create();
  if ([value isKindOfClass:[NSString class]]) {
    out->SetString(ToCef(value));
  } else if ([value isKindOfClass:[NSNumber class]]) {
    NSNumber* n = value;
    if (strcmp(n.objCType, @encode(BOOL)) == 0 || strcmp(n.objCType, @encode(char)) == 0) {
      out->SetBool(n.boolValue);
    } else if (strcmp(n.objCType, @encode(double)) == 0 || strcmp(n.objCType, @encode(float)) == 0) {
      out->SetDouble(n.doubleValue);
    } else {
      out->SetInt(n.intValue);
    }
  } else if ([value isKindOfClass:[NSDictionary class]]) {
    out->SetDictionary(ToCefDictionary(value));
  } else if ([value isKindOfClass:[NSArray class]]) {
    auto list = CefListValue::Create();
    NSArray* array = value;
    list->SetSize(array.count);
    for (NSUInteger i = 0; i < array.count; i++) {
      list->SetValue(i, ToCefValue(array[i]));
    }
    out->SetList(list);
  } else {
    out->SetNull();
  }
  return out;
}

- (void)executeDevToolsMethod:(NSString*)method
                       params:(NSDictionary*)params
                   completion:(void (^)(NSDictionary*, NSError*))completion {
  if (!_browser) {
    if (completion) completion(nil, MakeError(11, @"browser 还没建出来"));
    return;
  }
  if (!_devToolsRegistration) {
    _devToolsRegistration = _browser->GetHost()->AddDevToolsMessageObserver(new DevToolsObserver(self));
  }
  if (_nextDevToolsMessageID == INT_MAX) {
    if (completion) completion(nil, MakeError(12, @"DevTools 原请求编号已耗尽"));
    return;
  }
  const int messageID = ++_nextDevToolsMessageID;
  // Validation errors may be delivered synchronously. Install the original
  // completion before submission; otherwise a real error arrives before the
  // map entry exists and is silently lost. All calls from this view use this
  // sequence, including calls without a completion.
  if (completion) _devToolsCompletions[@(messageID)] = [completion copy];
  CefRefPtr<CefBrowser> original = _browser;
  int submitted = original->GetHost()->ExecuteDevToolsMethod(messageID, ToCef(method), params ? ToCefDictionary(params) : nullptr);
  if (submitted == 0) {
    void (^pending)(NSDictionary*, NSError*) = _devToolsCompletions[@(messageID)];
    [_devToolsCompletions removeObjectForKey:@(messageID)];
    if (pending) pending(nil, MakeError(12, @"DevTools 方法没发出去"));
  }
}

- (void)handleDevToolsResult:(int)messageID success:(bool)success json:(const void*)bytes size:(size_t)size {
  void (^completion)(NSDictionary*, NSError*) = _devToolsCompletions[@(messageID)];
  if (!completion) {
    return;
  }
  static BOOL debug = getenv("TEXO_CHROMIUM_DEBUG") != NULL;
  if (debug) {
    NSLog(@"[cef-result] #%d ok=%d %@", messageID, success, ParseJSON(bytes, size));
  }
  [_devToolsCompletions removeObjectForKey:@(messageID)];
  id parsed = ParseJSON(bytes, size);
  NSDictionary* dict = [parsed isKindOfClass:[NSDictionary class]] ? parsed : @{};
  if (!success) {
    completion(nil, MakeError(13, dict[@"message"] ?: @"DevTools 方法失败"));
    return;
  }
  completion(dict, nil);
}

- (void)handleDevToolsEvent:(const CefString&)method json:(const void*)bytes size:(size_t)size {
  NSString* name = ToNS(method);
  id parsed = ParseJSON(bytes, size);
  NSDictionary* params = [parsed isKindOfClass:[NSDictionary class]] ? parsed : @{};

  static BOOL debug = getenv("TEXO_CHROMIUM_DEBUG") != NULL;
  if (debug && ![name hasPrefix:@"Network.dataReceived"]) {
    NSLog(@"[cef-event] %@ %@", name, params);
  }
  if ([name isEqualToString:@"Runtime.executionContextCreated"]) {
    NSDictionary* context = params[@"context"];
    NSNumber* id = context[@"id"];
    if ([id isKindOfClass:[NSNumber class]]) {
      NSDictionary* aux = context[@"auxData"];
      _contexts[id] = @{
        @"origin" : context[@"origin"] ?: @"",
        @"name" : context[@"name"] ?: @"",
        @"frameId" : ([aux isKindOfClass:[NSDictionary class]] ? aux[@"frameId"] : nil) ?: @"",
      };
    }
  } else if ([name isEqualToString:@"Runtime.executionContextDestroyed"]) {
    NSNumber* id = params[@"executionContextId"];
    if (id) [_contexts removeObjectForKey:id];
  } else if ([name isEqualToString:@"Runtime.executionContextsCleared"]) {
    [_contexts removeAllObjects];
  } else if ([name isEqualToString:@"Page.frameNavigated"]) {
    NSDictionary* frame = params[@"frame"];
    if ([frame isKindOfClass:[NSDictionary class]] && !frame[@"parentId"] && [frame[@"id"] isKindOfClass:[NSString class]]) {
      _mainFrameID = frame[@"id"];
    }
  } else if ([name isEqualToString:@"Runtime.bindingCalled"]) {
    NSNumber* contextID = params[@"executionContextId"];
    NSDictionary* context = contextID ? _contexts[contextID] : nil;
    id<CTXChromiumViewDelegate> d = self.delegate;
    if (context && [d respondsToSelector:@selector(chromiumView:binding:payload:origin:isMainFrame:contextID:)]) {
      NSString* frameID = context[@"frameId"];
      [d chromiumView:self
              binding:params[@"name"] ?: @""
              payload:params[@"payload"] ?: @""
               origin:context[@"origin"] ?: @""
          isMainFrame:(_mainFrameID != nil && [frameID isEqualToString:_mainFrameID])
            contextID:contextID.integerValue];
    }
  }
}

// MARK: DevTools window
//
// With Chrome bootstrap, CEF creates only a top-level Chrome-style DevTools window.
// Passing parent_view triggers a CHECK. Dock the window as a child of our window, strip
// its title bar and reserve the lower part of the page for it. applyDevToolsPlacement keeps
// it aligned during divider drags and window resizes, and hides it when tabs change.

- (void)showDevToolsEmbedded {
  [self showDevToolsEmbedded:YES];
}

- (void)showDevToolsDetached {
  [self showDevToolsEmbedded:NO];
}

- (CefRefPtr<CefClient>)devToolsClientForPopup {
  if (!_devToolsClient) {
    _devToolsClient = new DevToolsClient(self);
  }
  return _devToolsClient;
}

- (void)showDevToolsEmbedded:(BOOL)embedded {
  if (!_browser) {
    return;
  }
  _devToolsEmbedded = embedded;
  if (_devToolsBrowser) {
    // Already open. Update the placement only.
    [self applyDevToolsPlacement];
    if (!embedded) {
      [[self devToolsView].window makeKeyAndOrderFront:nil];
    }
    return;
  }
  CefWindowInfo info;
  CefBrowserSettings settings;
  _browser->GetHost()->ShowDevTools(info, nullptr, settings, CefPoint());
}

- (void)closeDevTools {
  if (_browser) _browser->GetHost()->CloseDevTools();
}

- (BOOL)hasDevTools {
  return _devToolsBrowser != nullptr;
}

- (BOOL)devToolsEmbedded {
  return _devToolsBrowser != nullptr && _devToolsEmbedded;
}

- (NSWindow*)devToolsWindow {
  return [self devToolsView].window;
}

- (NSRect)dockFrameOnScreen {
  NSRect b = self.bounds;
  CGFloat devHeight = b.size.height - NSMaxY([self pageFrame]) + [self pageFrame].origin.y - kDividerHeight;
  devHeight = [self pageFrame].origin.y - kDividerHeight;
  NSRect dock = NSMakeRect(0, 0, b.size.width, MAX(devHeight, 0));
  NSRect inWindow = [self convertRect:dock toView:nil];
  return [self.window convertRectToScreen:inWindow];
}

- (void)applyDevToolsPlacement {
  NSWindow* dw = [self devToolsView].window;
  if (!dw) {
    return;
  }
  NSWindow* host = self.window;
  BOOL visible = host != nil && !self.hiddenOrHasHiddenAncestor && host.isVisible;
  if (_devToolsEmbedded && host) {
    if (dw.parentWindow != host) {
      [dw.parentWindow removeChildWindow:dw];
      dw.styleMask = (dw.styleMask & ~(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                       NSWindowStyleMaskMiniaturizable)) |
                     NSWindowStyleMaskBorderless;
      dw.movable = NO;
      [host addChildWindow:dw ordered:NSWindowAbove];
    }
    NSRect target = [self dockFrameOnScreen];
    if (!NSEqualRects(dw.frame, target)) {
      [dw setFrame:target display:YES];
    }
    if (visible) {
      if (!dw.isVisible) [dw orderFront:nil];
    } else {
      [dw orderOut:nil];
    }
  } else {
    if (dw.parentWindow) {
      [dw.parentWindow removeChildWindow:dw];
      dw.styleMask |= NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable |
                      NSWindowStyleMaskResizable;
      dw.movable = YES;
      NSRect standalone = NSMakeRect(NSMinX(dw.frame), NSMinY(dw.frame), 1100, 700);
      [dw setFrame:standalone display:YES];
    }
    if (!dw.isVisible) [dw orderFront:nil];
  }
}

- (void)viewDidMoveToWindow {
  [super viewDidMoveToWindow];
  [self applyDevToolsPlacement];
}

- (void)viewDidHide {
  [super viewDidHide];
  [self applyDevToolsPlacement];
}

- (void)viewDidUnhide {
  [super viewDidUnhide];
  [self applyDevToolsPlacement];
}

- (void)handleDevToolsBrowserCreated:(CefRefPtr<CefBrowser>)browser {
  _devToolsBrowser = browser;
  [self relayout];
  // The views layer creates NSWindow asynchronously. Retry a few times if it is still missing.
  [self applyDevToolsPlacementRetrying:20];
}

- (void)applyDevToolsPlacementRetrying:(int)remaining {
  [self applyDevToolsPlacement];
  if (remaining <= 0 || !_devToolsBrowser || [self devToolsView].window) {
    return;
  }
  __weak CTXChromiumView* weakSelf = self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    [weakSelf applyDevToolsPlacementRetrying:remaining - 1];
  });
}

- (void)handleDevToolsBrowserClosing {
  _devToolsBrowser = nullptr;
  [self relayout];
  id<CTXChromiumViewDelegate> d = self.delegate;
  if ([d respondsToSelector:@selector(chromiumViewDevToolsDidClose:)]) {
    [d chromiumViewDevToolsDidClose:self];
  }
}

- (void)setZoomLevel:(double)level {
  if (_browser) _browser->GetHost()->SetZoomLevel(level);
}

// MARK: CEF callbacks

- (void)handleBrowserCreated:(CefRefPtr<CefBrowser>)browser {
  _profileCreationPending = NO;
  _browser = browser;
  NSView* bv = [self browserView];
  if (bv) {
    bv.autoresizingMask = NSViewNotSizable;
    bv.frame = [self pageFrame];
  }
  if (_closed) {
    browser->GetHost()->CloseBrowser(true);
    return;
  }
  [self prepareProtocol];
  if (_pendingURL) {
    NSString* url = _pendingURL;
    _pendingURL = nil;
    [self loadURL:url];
  }
  id<CTXChromiumViewDelegate> d = self.delegate;
  if ([d respondsToSelector:@selector(chromiumViewDidCreateBrowser:)]) {
    [d chromiumViewDidCreateBrowser:self];
  }
}

- (void)handleBrowserClosing {
  _closed = YES;
  _profileCreationPending = NO;
  [LiveViews() removeObject:self];
  _devToolsRegistration = nullptr;
  _browser = nullptr;
  _client = nullptr;
  _devToolsBrowser = nullptr;
  _devToolsClient = nullptr;
  _protocolReady = NO;
  // Accepted evaluations own their original source until completion. Silently
  // dropping them strands Swift's sensitive-IO lease and retains a closed view.
  // Empty the map first: a callback cannot consume or replace another request.
  NSDictionary<NSNumber*, void (^)(NSDictionary*, NSError*)>* completions = [_devToolsCompletions copy];
  [_devToolsCompletions removeAllObjects];
  [_contexts removeAllObjects];
  for (NSNumber* request in completions) {
    void (^completion)(NSDictionary*, NSError*) = completions[request];
    completion(nil, MakeError(14, @"原网页已关闭，执行结果未确认"));
  }
  [self completeProfileClose];
}

- (void)handleTitle:(const CefString&)title {
  if (_discarding || _discarded) {
    return;  // Keep the tab's title when the blank page loads.
  }
  _title = ToNS(title);
  id<CTXChromiumViewDelegate> d = self.delegate;
  if ([d respondsToSelector:@selector(chromiumView:didChangeTitle:)]) {
    [d chromiumView:self didChangeTitle:_title];
  }
}

- (void)handleAddress:(const CefString&)url {
  if (_discarding || _discarded) {
    return;
  }
  _currentURL = ToNS(url);
  id<CTXChromiumViewDelegate> d = self.delegate;
  if ([d respondsToSelector:@selector(chromiumView:didChangeAddress:)]) {
    [d chromiumView:self didChangeAddress:_currentURL];
  }
}

- (void)handleLoading:(bool)loading back:(bool)back forward:(bool)forward {
  _isLoading = loading;
  _canGoBack = back;
  _canGoForward = forward;
  if (_discarding || _discarded) {
    return;
  }
  id<CTXChromiumViewDelegate> d = self.delegate;
  if ([d respondsToSelector:@selector(chromiumView:loadingStateChanged:canGoBack:canGoForward:)]) {
    [d chromiumView:self loadingStateChanged:loading canGoBack:back canGoForward:forward];
  }
}

- (void)handleLoadStart:(const CefString&)url {
  if (_discarding || _discarded) {
    return;
  }
  id<CTXChromiumViewDelegate> d = self.delegate;
  if ([d respondsToSelector:@selector(chromiumView:didStartLoadingMainFrame:)]) {
    [d chromiumView:self didStartLoadingMainFrame:ToNS(url)];
  }
}

- (void)handleLoadEnd:(const CefString&)url status:(int)status {
  NSString* loaded = ToNS(url);
  if (_discarding) {
    if ([loaded isEqualToString:kAboutBlank]) {
      [self finishDiscard:YES];
    }
    return;
  }
  if (_discarded) {
    return;
  }
  id<CTXChromiumViewDelegate> d = self.delegate;
  if ([d respondsToSelector:@selector(chromiumView:didFinishLoadingMainFrame:status:)]) {
    [d chromiumView:self didFinishLoadingMainFrame:loaded status:status];
  }
}

- (void)handleLoadError:(const CefString&)url code:(int)code text:(const CefString&)text {
  if (_discarding || _discarded) {
    return;
  }
  id<CTXChromiumViewDelegate> d = self.delegate;
  if ([d respondsToSelector:@selector(chromiumView:didFailLoading:code:text:)]) {
    [d chromiumView:self didFailLoading:ToNS(url) code:code text:ToNS(text)];
  }
}

- (void)handleFavicons:(const std::vector<CefString>&)urls {
  if (_discarding || _discarded) {
    return;
  }
  id<CTXChromiumViewDelegate> d = self.delegate;
  if (![d respondsToSelector:@selector(chromiumView:didChangeFaviconURLs:)]) {
    return;
  }
  NSMutableArray* out = [NSMutableArray arrayWithCapacity:urls.size()];
  for (const auto& u : urls) {
    [out addObject:ToNS(u)];
  }
  [d chromiumView:self didChangeFaviconURLs:out];
}

- (void)handlePopup:(const CefString&)url {
  id<CTXChromiumViewDelegate> d = self.delegate;
  if ([d respondsToSelector:@selector(chromiumView:requestsNewWindow:)]) {
    [d chromiumView:self requestsNewWindow:ToNS(url)];
  }
}

- (void)handleRenderTerminated:(int)status {
  id<CTXChromiumViewDelegate> d = self.delegate;
  if ([d respondsToSelector:@selector(chromiumView:renderProcessTerminated:)]) {
    [d chromiumView:self renderProcessTerminated:status];
  }
}

- (void)handleFullscreen:(bool)fullscreen {
  id<CTXChromiumViewDelegate> d = self.delegate;
  if ([d respondsToSelector:@selector(chromiumView:fullscreenModeChanged:)]) {
    [d chromiumView:self fullscreenModeChanged:fullscreen];
  }
}

- (BOOL)handleBeforeBrowse:(const CefString&)url isRedirect:(bool)isRedirect {
  // Skip the delegate check for our own navigation to a blank page during eviction.
  if (_discarding) {
    return YES;
  }
  id<CTXChromiumViewDelegate> d = self.delegate;
  if (![d respondsToSelector:@selector(chromiumView:shouldStartNavigationTo:isRedirect:)]) {
    return YES;
  }
  return [d chromiumView:self shouldStartNavigationTo:ToNS(url) isRedirect:isRedirect];
}

- (BOOL)handleAuthHost:(const CefString&)host
                  port:(int)port
             originURL:(const CefString&)originURL
                 realm:(const CefString&)realm
                scheme:(const CefString&)scheme
               isProxy:(bool)isProxy
              callback:(CefRefPtr<CefAuthCallback>)callback {
  id<CTXChromiumViewDelegate> d = self.delegate;
  if (![d respondsToSelector:@selector(chromiumView:authChallengeForHost:port:originURL:realm:scheme:isProxy:callback:)]) {
    return NO;
  }
  CTXChromiumAuthCallback* wrapped = [[CTXChromiumAuthCallback alloc] initWithCallback:callback];
  return [d chromiumView:self
      authChallengeForHost:ToNS(host)
                      port:port
                 originURL:ToNS(originURL)
                     realm:ToNS(realm)
                    scheme:ToNS(scheme)
                   isProxy:isProxy
                  callback:wrapped];
}

- (BOOL)handleBeforeDownload:(CefRefPtr<CefDownloadItem>)item
               suggestedName:(const CefString&)name
                    callback:(CefRefPtr<CefBeforeDownloadCallback>)callback {
  id<CTXChromiumViewDelegate> d = self.delegate;
  if (![d respondsToSelector:@selector(chromiumView:shouldDownload:)]) {
    return NO;
  }
  CTXChromiumDownload* download = [[CTXChromiumDownload alloc] initWithItem:item suggestedName:name before:callback];
  _downloads[@(download.identifier)] = download;
  [d chromiumView:self shouldDownload:download];
  return YES;
}

- (void)handleDownloadUpdated:(CefRefPtr<CefDownloadItem>)item callback:(CefRefPtr<CefDownloadItemCallback>)callback {
  CTXChromiumDownload* download = _downloads[@(item->GetId())];
  if (!download) {
    return;
  }
  [download updateFromItem:item control:callback];
  id<CTXChromiumViewDelegate> d = self.delegate;
  if ([d respondsToSelector:@selector(chromiumView:downloadUpdated:)]) {
    [d chromiumView:self downloadUpdated:download];
  }
  if (download.isComplete || download.isCanceled || download.isInterrupted) {
    [_downloads removeObjectForKey:@(item->GetId())];
  }
}

@end
