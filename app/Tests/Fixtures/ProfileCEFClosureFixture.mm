#import <AppKit/AppKit.h>
#import "CEFBridge.h"

static void Require(BOOL value, NSString* detail) {
  if (!value) @throw [NSException exceptionWithName:@"FixtureFailure" reason:detail userInfo:nil];
}
// Real NSApplication loop, with each stage returning to the main queue. No
// nested blocking run loop and no synthetic keyboard/window events.
@interface ProfileCEFClosureFixture : NSObject
@property NSString* root;
@property NSString* proof;
@property CTXChromiumView* live;
@property CTXChromiumView* pending;
@property CTXChromiumView* other;
@property NSWindow* ownerWindow;
@property NSInteger ownerCloseNotifications;
@property NSTimer* timer;
@property NSDate* deadline;
@property NSInteger stage;
@property NSInteger closed;
@property NSInteger repeated;
@property NSInteger late;
@property NSInteger ioCallbacks;
@property NSInteger ioError;
@property BOOL extensionProbeRequested;
@property BOOL extensionProbeDone;
@property NSString* extensionProbeError;
@property NSInteger extensionCount;
@property NSInteger extensionCallbacks;
- (void)tick;
@end
@implementation ProfileCEFClosureFixture
- (void)tick {
  @try {
    Require(self.deadline.timeIntervalSinceNow>0,@"original callback timed out");
    if (self.stage==0 && self.live.hasBrowser && self.other.hasBrowser) {
      if (!self.extensionProbeRequested) {
        self.extensionProbeRequested=YES;
        [self.live executeDevToolsMethod:@"Extensions.getExtensions" params:@{} completion:^(NSDictionary* result,NSError* error){
          self.extensionCallbacks++;
          self.extensionProbeError=error.localizedDescription ?: @"";
          self.extensionCount=[result[@"extensions"] isKindOfClass:[NSArray class]] ? [result[@"extensions"] count] : -1;
          self.extensionProbeDone=YES;
        }];
        return;
      }
      if (!self.extensionProbeDone) return;
      Require(self.extensionCallbacks==1,@"read-only method failure callback duplicated");
      self.stage=1;self.deadline=[NSDate dateWithTimeIntervalSinceNow:25];
      fprintf(stderr,"stage=live-close\n");
      [self.live evaluateJavaScript:@"new Promise(function(){})" completion:^(id value,NSError* error){self.ioCallbacks++;self.ioError=error.code;Require(value==nil && error!=nil,@"retired evaluation produced a value");}];
      Require(self.ioCallbacks==0,@"test did not capture an accepted pending evaluation");
      [self.live closeCEFBrowserWithCompletion:^(BOOL yes){Require(yes,@"live close rejected");self.closed++;}];
      [self.live closeCEFBrowserWithCompletion:^(BOOL yes){Require(yes,@"repeated close rejected");self.repeated++;}];
    } else if (self.stage==1 && self.closed==1 && self.repeated==1) {
      Require(!self.live.hasBrowser,@"closed browser retained");
      Require(self.ioCallbacks==1 && self.ioError!=0,@"accepted evaluation completion was lost or duplicated");
      Require(self.other.hasBrowser && self.ownerCloseNotifications==0,@"closing one page closed its Main or sibling page");
      self.stage=2;self.deadline=[NSDate dateWithTimeIntervalSinceNow:25];
      self.pending=[[CTXChromiumView alloc] initWithFrame:NSMakeRect(0,0,320,200) cachePath:[self.root stringByAppendingPathComponent:@"cef/pending"] initialURL:@"about:blank"];
      [self.ownerWindow.contentView addSubview:self.pending];
      Require(!self.pending.hasBrowser,@"did not enter accepted-create window");
      [self.pending closeCEFBrowserWithCompletion:^(BOOL yes){Require(yes,@"late create rejected");self.late++;}];
      Require(self.late==0,@"hasBrowser=false mistaken for creation completion");
      fprintf(stderr,"stage=accepted-create-close\n");
    } else if (self.stage==2 && self.late==1) {
      Require(!self.pending.hasBrowser,@"late-created browser survived");
      Require(self.extensionCallbacks==1,@"read-only probe was completed twice after close");
      Require(self.other.hasBrowser && self.ownerCloseNotifications==0,@"late closure affected another original page");
      __block int after=0;
      [self.pending closeCEFBrowserWithCompletion:^(BOOL yes){Require(yes,@"terminal query rejected");after++;}];
      Require(after==1,@"terminal callback not exactly once");
      NSDictionary* value=@{@"ok":@YES,@"pid":@(getpid()),@"noCreate":@YES,@"externalRejected":@YES,@"liveCallbacks":@(self.closed),@"sameViewCallbacks":@(self.repeated),@"lateCreateCallbacks":@(self.late),@"acceptedEvaluationCallbacks":@(self.ioCallbacks),@"acceptedEvaluationError":@(self.ioError),@"hasBrowserWasFalseBeforeAcceptedCreateSettled":@YES,@"siblingBrowserStillAlive":@(self.other.hasBrowser),@"ownerWindowCloseNotifications":@(self.ownerCloseNotifications),@"activationPolicy":@([NSApp activationPolicy]),@"visibleWindows":@([[NSApp windows] filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"visible == YES"]].count),@"storeClearProved":@NO,@"canMainDeleteProfile":@NO};
      NSMutableDictionary* proof=[value mutableCopy];
      proof[@"extensionReadProbe"]=@{@"completed":@(self.extensionProbeDone),@"callbacks":@(self.extensionCallbacks),@"error":self.extensionProbeError ?: @"",@"extensionCount":@(self.extensionCount),@"extensionInstalled":@NO,@"cleanupExecuted":@NO};
      [[NSJSONSerialization dataWithJSONObject:proof options:NSJSONWritingPrettyPrinted error:nil] writeToFile:self.proof atomically:YES];
      [self.timer invalidate];[CTXChromium shutdown];exit(0);
    }
  } @catch(NSException* error) {
    fprintf(stderr,"CEF fixture failed stage=%ld: %s metrics=%s\n",(long)self.stage,error.reason.UTF8String,[[CTXChromium messagePumpMetrics] description].UTF8String);
    [self.timer invalidate];exit(1);
  }
}
@end
int main(int argc,const char* argv[]) {
  @autoreleasepool {
    if (argc!=4) return 2;
    NSString* root=@(argv[1]);NSString* frameworks=@(argv[2]);NSString* proof=@(argv[3]);
    NSString* task=@(getenv("TEXO_PROFILE_CEF_TASK_ROOT") ?: "");
    if (![root hasPrefix:[task stringByAppendingString:@"/diagnostics/"]] || ![root hasSuffix:@"/private/home"] || ![proof hasPrefix:root] || ![task containsString:@"/.work/"]) return 2;
    [NSApplication sharedApplication];[NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
    @try {
      __block BOOL inertClosed=NO,externalRejected=NO;
      CTXChromiumView* inert=[[CTXChromiumView alloc] initWithFrame:NSMakeRect(0,0,200,100) cachePath:nil initialURL:nil];
      [inert closeCEFBrowserWithCompletion:^(BOOL yes){inertClosed=yes;}];
      Require(inertClosed,@"never submitted create should close without runtime");
      CTXChromiumView* external=[[CTXChromiumView alloc] initWithFrame:NSZeroRect externalBrowser:YES];
      [external closeCEFBrowserWithCompletion:^(BOOL yes){externalRejected=!yes;}];
      Require(externalRejected,@"external browser cannot issue CEF closure receipt");
      NSError* error=nil;
      Require([CTXChromium bootstrapWithFrameworksDirectory:frameworks helperExecutable:[frameworks stringByAppendingPathComponent:@"Texo Helper.app/Contents/MacOS/Texo Helper"] mainBundle:[[NSBundle mainBundle] bundlePath] rootCache:[root stringByAppendingPathComponent:@"cef"] locale:@"en-US" error:&error],error.localizedDescription ?: @"bootstrap failed");
      ProfileCEFClosureFixture* fixture=[ProfileCEFClosureFixture new];fixture.root=root;fixture.proof=proof;fixture.deadline=[NSDate dateWithTimeIntervalSinceNow:25];
      fixture.ownerWindow=[[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,700,400) styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
      fixture.ownerWindow.releasedWhenClosed=NO;
      [[NSNotificationCenter defaultCenter] addObserverForName:NSWindowWillCloseNotification object:fixture.ownerWindow queue:nil usingBlock:^(NSNotification* note){fixture.ownerCloseNotifications++;}];
      fixture.live=[[CTXChromiumView alloc] initWithFrame:NSMakeRect(0,0,320,200) cachePath:[root stringByAppendingPathComponent:@"cef/live"] initialURL:@"about:blank"];
      fixture.other=[[CTXChromiumView alloc] initWithFrame:NSMakeRect(330,0,320,200) cachePath:[root stringByAppendingPathComponent:@"cef/other"] initialURL:@"about:blank"];
      [fixture.ownerWindow.contentView addSubview:fixture.live];[fixture.ownerWindow.contentView addSubview:fixture.other];
      fprintf(stderr,"stage=live-create\n");
      fixture.timer=[NSTimer scheduledTimerWithTimeInterval:0.01 repeats:YES block:^(NSTimer* timer){[fixture tick];}];
      [NSApp run];return 2;
    } @catch(NSException* error) {fprintf(stderr,"CEF startup failed: %s\n",error.reason.UTF8String);return 1;}
  }
}
