//
//  BugSplat.m
//
//  Copyright © BugSplat, LLC. All rights reserved.
//

#import <TargetConditionals.h>

#import <BugSplat/BugSplat.h>

#import <CrashReporter/CrashReporter.h>

#include <sys/types.h>
#include <sys/sysctl.h>
#include <unistd.h>
#include <fcntl.h>
#include <sys/file.h>
#include <pthread.h>
#import <stdatomic.h>
#import <mach/mach.h>

#import "BugSplatUtilities.h"
#import "BugSplatUploadService.h"
#import "BugSplatZipHelper.h"
#import "BugSplatTestSupport.h"
#import "BugSplat+Testing.h"
#import "BugSplatHangTracker.h"

#if TARGET_OS_OSX
#import "BugSplatCrashReportWindow.h"
#else
#import <UIKit/UIKit.h>
#endif

// NSUserDefaults keys - only for dialog pre-population and user preferences
NSString *const kBugSplatUserDefaultsUserName = @"com.bugsplat.userName";
NSString *const kBugSplatUserDefaultsUserEmail = @"com.bugsplat.userEmail";
NSString *const kBugSplatUserDefaultsAlwaysSend = @"com.bugsplat.alwaysSend";

// File extensions for persisted crash data
static NSString *const kBugSplatCrashFileExtension = @"crash";
static NSString *const kBugSplatMetaFileExtension = @"meta";
static NSString *const kBugSplatAttachmentFileExtension = @"data";

// Suffix appended to hang-report filenames so they can be distinguished from crash filenames on disk.
static NSString *const kBugSplatHangFilenameSuffix = @"-hang";

// Attribute keys attached to hang reports (and to crash reports sharing the same launch).
static NSString *const kBugSplatHangAttrDurationMs = @"bugsplat-hang-duration-ms";
static NSString *const kBugSplatHangAttrDetectedAt = @"bugsplat-hang-detected-at";
static NSString *const kBugSplatHangAttrAppState = @"bugsplat-hang-app-state";
static NSString *const kBugSplatHangAttrLaunchId = @"bugsplat-hang-launch-id";

// Attribute keys stamped onto reports posted for non-fatal events (caught exceptions and
// errors). Non-fatals upload as ordinary Apple crash reports so they symbolicate against the
// same dSYMs, which means these attributes are the only thing that tells them apart from a
// real crash in the dashboard. The SDK owns them: caller-supplied attributes are merged
// underneath, never over, so a filter on bugsplat-nonfatal can be trusted.
static NSString *const kBugSplatNonFatalAttrMarker = @"bugsplat-nonfatal";
static NSString *const kBugSplatNonFatalAttrName = @"bugsplat-nonfatal-name";
static NSString *const kBugSplatNonFatalAttrCapturedAt = @"bugsplat-nonfatal-captured-at";
static NSString *const kBugSplatNonFatalAttrErrorDomain = @"bugsplat-nonfatal-error-domain";
static NSString *const kBugSplatNonFatalAttrErrorCode = @"bugsplat-nonfatal-error-code";

// Errors surfaced by the non-fatal posting APIs before an upload is ever attempted. Once the
// upload starts, errors come from BugSplatUploadService's own domain instead.
static NSString *const kBugSplatNonFatalErrorDomain = @"com.bugsplat.nonfatal";
typedef NS_ENUM(NSInteger, BugSplatNonFatalErrorCode) {
    BugSplatNonFatalErrorCodeInvalidArgument = 1,
    BugSplatNonFatalErrorCodeNotStarted = 2,
    BugSplatNonFatalErrorCodeCaptureFailed = 3
};

// Attributes carried only by non-fatal (recovered) hang reports.
static NSString *const kBugSplatHangAttrFatal = @"bugsplat-hang-fatal";
static NSString *const kBugSplatHangAttrRecoveredAfterMs = @"bugsplat-hang-recovered-after-ms";

// Exception names for the synthetic hang exception. The two names are deliberately
// distinct so the backend groups hangs that ended in termination separately from hangs
// the app recovered from; everything else about the two reports has the same shape.
static NSString *const kBugSplatHangExceptionNameFatal = @"App Hang (Fatal)";
static NSString *const kBugSplatHangExceptionNameNonFatal = @"App Hang (Non-Fatal)";

// Volume controls for non-fatal hang uploads. A main thread can wedge, recover, and wedge
// again many times in one session; the per-window throttle inside BugSplatHangTracker only
// collapses a single hang into one report, so these bound what a session can cost.
static const NSUInteger kBugSplatMaxNonFatalHangReportsPerSession = 3;
static const NSTimeInterval kBugSplatMinNonFatalHangReportIntervalSeconds = 60.0;

// Domain and code for the non-fatal hang paths that fail before the upload service is
// reached, so a delegate that saw willSend always gets a didFail it can read.
static NSString *const kBugSplatHangErrorDomain = @"com.bugsplat.hang";
static const NSInteger kBugSplatHangErrorCodeUploadUnavailable = 1;

// Keys for crash metadata
static NSString *const kBugSplatMetaKeyUserName = @"userName";
static NSString *const kBugSplatMetaKeyUserEmail = @"userEmail";
static NSString *const kBugSplatMetaKeyComments = @"comments";
static NSString *const kBugSplatMetaKeyAttributes = @"attributes";
static NSString *const kBugSplatMetaKeyApplicationLog = @"applicationLog";
static NSString *const kBugSplatMetaKeyTimestamp = @"timestamp";
static NSString *const kBugSplatMetaKeyUserSubmitted = @"userSubmitted";
// Crash-time context (may differ from current app if updated before upload)
static NSString *const kBugSplatMetaKeyDatabase = @"database";
static NSString *const kBugSplatMetaKeyApplicationName = @"applicationName";
static NSString *const kBugSplatMetaKeyApplicationVersion = @"applicationVersion";
static NSString *const kBugSplatMetaKeyAppKey = @"appKey";
static NSString *const kBugSplatMetaKeyNotes = @"notes";
static NSString *const kBugSplatMetaKeySessionID = @"sessionID";
// Set once a persisted hang report has had its delegate attachments / application log
// gathered at next launch, so offline-retry launches don't re-invoke the delegate.
static NSString *const kBugSplatMetaKeyHangEnriched = @"hangEnriched";
// NO when the hang report was captured with only non-fatal reporting enabled: a report
// still on disk at the next launch is by definition a hang the app never recovered from,
// and the integrator did not opt in to fatal hang reports, so it is discarded rather than
// uploaded. Set to YES once a report has been rewritten as non-fatal, so an in-session
// upload that fails is still retried at the next launch.
static NSString *const kBugSplatMetaKeyHangReportOnNextLaunch = @"hangReportOnNextLaunch";

/// Reads that key: NO bars the report from every launch after the one that captured it.
static BOOL BugSplatHangReportBarredFromLaterLaunch(NSDictionary * _Nullable metadata)
{
    NSNumber *reportOnNextLaunch = metadata[kBugSplatMetaKeyHangReportOnNextLaunch];
    return [reportOnNextLaunch isKindOfClass:[NSNumber class]] && !reportOnNextLaunch.boolValue;
}

// The app that wrote the report (see -appStorageIdentifier). Reports naming a different app
// are never shown, sent or deleted by this one.
static NSString *const kBugSplatMetaKeyBundleIdentifier = @"bundleIdentifier";

// YES when filename is one of crashFilename's attachments, <crashFilename>-<index>.data. Requiring a
// numeric index keeps crash 100's prefix from also matching hang report 100-hang's 100-hang-0.data.
static BOOL BugSplatIsAttachmentOfCrash(NSString *filename, NSString *crashFilename)
{
    NSString *prefix = [crashFilename stringByAppendingString:@"-"];
    NSString *suffix = [@"." stringByAppendingString:kBugSplatAttachmentFileExtension];
    if (filename.length <= prefix.length + suffix.length || ![filename hasPrefix:prefix] || ![filename hasSuffix:suffix]) {
        return NO;
    }
    NSString *index = [filename substringWithRange:NSMakeRange(prefix.length, filename.length - prefix.length - suffix.length)];
    return [index rangeOfCharacterFromSet:[[NSCharacterSet decimalDigitCharacterSet] invertedSet]].location == NSNotFound;
}

static id<BugSplatCrashReporterProtocol> BugSplatCreateCrashReporter(BOOL useBSDSignalHandlers)
{
    // Note: Mach exception handling is not available on tvOS, use BSD signal handling instead
#if TARGET_OS_TV
    PLCrashReporterSignalHandlerType signalHandlerType = PLCrashReporterSignalHandlerTypeBSD;
#else
    PLCrashReporterSignalHandlerType signalHandlerType =
        useBSDSignalHandlers ? PLCrashReporterSignalHandlerTypeBSD : PLCrashReporterSignalHandlerTypeMach;
#endif
    PLCrashReporterConfig *config = [[PLCrashReporterConfig alloc]
        initWithSignalHandlerType:signalHandlerType
        symbolicationStrategy:PLCrashReporterSymbolicationStrategyNone];

    return (id<BugSplatCrashReporterProtocol>)[[PLCrashReporter alloc] initWithConfiguration:config];
}

@interface BugSplat () <BugSplatHangTrackerDelegate>

@property (atomic, assign) BOOL isStartInvoked;
@property (atomic, assign) BOOL sendingInProgress;
@property (nonatomic, nullable) NSDictionary<NSString *, NSString *> *attributes;
@property (nonatomic, strong) id<BugSplatCrashReporterProtocol> crashReporterInternal;
@property (nonatomic, strong, nullable) id<BugSplatCrashStorageProtocol> crashStorageInternal;
@property (nonatomic, strong, nullable) id<BugSplatUserDefaultsProtocol> userDefaultsInternal;
@property (nonatomic, strong, nullable) id<BugSplatBundleProtocol> bundleInternal;
@property (nonatomic, strong, nullable) BugSplatUploadService *uploadService;
@property (nonatomic, copy, nullable) NSString *currentCrashFilename;
// Root directory for persisted crash and hang reports. Nil means the default location under
// Application Support; -setCrashesDirectoryPathOverride: (BugSplat+Testing.h) points it
// somewhere else so parallel test classes do not share one directory.
@property (nonatomic, copy, nullable) NSString *crashesDirectoryPathOverride;
// The shared crashes directory earlier SDK versions used, to adopt this app's reports from.
// Nil means the default location, or none at all while crashesDirectoryPathOverride is set.
@property (nonatomic, copy, nullable) NSString *legacyCrashesDirectoryPathOverride;
@property (nonatomic, assign) BOOL isTestInstance;
@property (nonatomic, strong, readwrite) NSUUID *sessionID;

@property (nonatomic, strong, nullable) BugSplatHangTracker *hangTracker;
@property (atomic, copy, nullable) NSString *currentHangFilename;
/// Hangs detected but not yet recovered from, keyed by detection index: the filename (NSNull
/// when persisting failed) and the CFAbsoluteTime of detection. Hang queue only.
@property (nonatomic, strong, nullable) NSMutableDictionary<NSNumber *, id> *pendingHangFilenames;
@property (nonatomic, strong, nullable) NSMutableDictionary<NSNumber *, NSNumber *> *pendingHangDetectedAt;
/// Detection indexes whose recovery reached the hang queue before the detection did. Hang queue only.
@property (nonatomic, strong, nullable) NSMutableIndexSet *hangsRecoveredBeforePersist;
/// Non-fatal hang reports uploaded (or attempted) during this launch. Bounded by
/// kBugSplatMaxNonFatalHangReportsPerSession.
@property (atomic, assign) NSUInteger nonFatalHangReportCount;
/// CFAbsoluteTime of the most recent non-fatal hang report, for the minimum-interval
/// throttle. 0 when none has been reported yet.
@property (atomic, assign) CFAbsoluteTime lastNonFatalHangReportTime;
@property (nonatomic, copy, nullable) NSString *launchId;
@property (nonatomic, strong, nullable) dispatch_queue_t hangQueue;

#if TARGET_OS_OSX
@property (nonatomic, strong, nullable) BugSplatCrashReportWindow *crashReportWindow;
#endif

@end

@implementation BugSplat
{
    // The tracker alternates strictly between detection and recovery, so the Nth recovery
    // belongs to the Nth detection. The two callbacks reach the hang queue by different
    // routes, so they are paired by these counts rather than by arrival order.
    _Atomic(NSUInteger) _hangDetectionCount;
    _Atomic(NSUInteger) _hangRecoveryCount;
    NSString *_bugSplatDatabase;
    NSString *_applicationName;
    NSString *_applicationVersion;
    NSNumber *_debuggerAttachedOverride;

    // Mach port of the main thread, captured on the main thread during -start (or test
    // setup). Used to mark main as the crashed thread when generating a live hang report
    // from the hang queue. MACH_PORT_NULL until captured.
    //
    // pthread_mach_thread_np does not add a port reference, so no cleanup is needed and
    // the port remains valid for the lifetime of the main thread (i.e. the process).
    mach_port_t _mainThreadMachPort;
}

+ (instancetype)shared
{
    static BugSplat *sharedInstance = nil;
    static dispatch_once_t pred;
    
    dispatch_once(&pred, ^{
        sharedInstance = [[BugSplat alloc] init];
    });
    
    return sharedInstance;
}

- (BOOL)isDebuggerAttached
{
    if (_debuggerAttachedOverride != nil) {
        return [_debuggerAttachedOverride boolValue];
    }

    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid() };
    struct kinfo_proc info = {0};
    size_t size = sizeof(info);

    if (sysctl(mib, sizeof(mib) / sizeof(*mib), &info, &size, NULL, 0) != 0) {
        NSLog(@"BugSplat: Failed to query debugger status via sysctl; assuming debugger is attached");
        return YES;
    }

    return (info.kp_proc.p_flag & P_TRACED) != 0;
}

- (instancetype)init
{
    if (self = [super init]) {
        self.isStartInvoked = NO;
        self.sendingInProgress = NO;
        self.currentCrashFilename = nil;
        self.isTestInstance = NO;
        self.hangDetectionThreshold = 2.0;
        // Auto-submitted by default: the user was never asked, because the app was frozen then killed.
        self.autoSubmitFatalHangReport = YES;
        _sessionID = [NSUUID UUID];

        _crashReporterInternal = BugSplatCreateCrashReporter(NO);

        // Use real defaults by default
        _userDefaultsInternal = (id<BugSplatUserDefaultsProtocol>)[NSUserDefaults standardUserDefaults];
        _bundleInternal = (id<BugSplatBundleProtocol>)[NSBundle mainBundle];

#if TARGET_OS_OSX
        _autoSubmitCrashReport = NO;
        _askUserDetails = YES;
        _expirationTimeInterval = -1;

        NSImage *bannerImage = [NSImage imageNamed:@"bugsplat-logo"];
        if (bannerImage) {
            _bannerImage = bannerImage;
        }
#else
        // iOS: Default to silent crash reporting (no user prompt)
        // Set to NO to prompt users with Send/Don't Send/Always Send options
        _autoSubmitCrashReport = YES;
#endif
    }

    return self;
}

- (instancetype)initForTestingWithCrashReporter:(id<BugSplatCrashReporterProtocol>)crashReporter
                                   crashStorage:(id<BugSplatCrashStorageProtocol>)crashStorage
                                   userDefaults:(id<BugSplatUserDefaultsProtocol>)userDefaults
                                         bundle:(id<BugSplatBundleProtocol>)bundle
{
    if (self = [super init]) {
        self.isStartInvoked = NO;
        self.sendingInProgress = NO;
        self.currentCrashFilename = nil;
        self.isTestInstance = YES;
        self.hangDetectionThreshold = 2.0;
        // Auto-submitted by default: the user was never asked, because the app was frozen then killed.
        self.autoSubmitFatalHangReport = YES;
        _sessionID = [NSUUID UUID];

        _crashReporterInternal = crashReporter;
        _crashStorageInternal = crashStorage;
        _userDefaultsInternal = userDefaults;
        _bundleInternal = bundle;
        
#if TARGET_OS_OSX
        _autoSubmitCrashReport = NO;
        _askUserDetails = YES;
        _expirationTimeInterval = -1;
#else
        _autoSubmitCrashReport = YES;
#endif
    }
    return self;
}

// Convenience accessor that returns the crashReporter as PLCrashReporter for internal use
- (PLCrashReporter *)crashReporter
{
    return (PLCrashReporter *)self.crashReporterInternal;
}

- (void)setUseBSDSignalHandlers:(BOOL)useBSDSignalHandlers
{
    if (self.isStartInvoked) {
        NSLog(@"BugSplat: useBSDSignalHandlers must be set before start; ignoring.");
        return;
    }
    _useBSDSignalHandlers = useBSDSignalHandlers;

    // The handler type is fixed when PLCrashReporter is created, so create it again. Nothing is
    // lost: the reporter is not enabled until -start, which also sets its custom data again.
    if (!self.isTestInstance) {
        self.crashReporterInternal = BugSplatCreateCrashReporter(useBSDSignalHandlers);
    }
}

- (void)start
{
    NSLog(@"BugSplat start...");

    // Debug: Check what bundle and info dictionary we're reading from
    NSBundle *mainBundle = [NSBundle mainBundle];
    NSLog(@"BugSplat: mainBundle = %@", mainBundle);
    NSLog(@"BugSplat: bundleIdentifier = %@", mainBundle.bundleIdentifier);
    NSLog(@"BugSplat: infoDictionary = %@", mainBundle.infoDictionary);
    NSLog(@"BugSplat: BugSplatDatabase from infoDictionary = %@", [mainBundle objectForInfoDictionaryKey:@"BugSplatDatabase"]);
    NSLog(@"BugSplat: self.bundleProtocol = %@", self.bundleProtocol);
    NSLog(@"BugSplat: self.bugSplatDatabase = %@", self.bugSplatDatabase);

    if (!self.bugSplatDatabase) {
        NSLog(@"*** BugSplatDatabase is nil. Please add this key/value to your app's Info.plist or set bugSplatDatabase before invoking start. ***");
        NSAssert(NO, @"*** BugSplatDatabase is nil. Please add this key/value to your app's Info.plist or set bugSplatDatabase before invoking start. ***");
        self.isStartInvoked = NO;
        return;
    }

    if (self.isStartInvoked) {
        NSLog(@"*** BugSplat `start` was already invoked. ***");
        return;
    }

    NSLog(@"BugSplat Database: [%@]", self.bugSplatDatabase);
    NSLog(@"BugSplat Application: [%@] Version: [%@]", self.resolvedApplicationName, self.resolvedApplicationVersion);
    
    // Create upload service
    self.uploadService = [[BugSplatUploadService alloc] initWithDatabase:self.bugSplatDatabase
                                                         applicationName:self.resolvedApplicationName
                                                      applicationVersion:self.resolvedApplicationVersion];

    // Adopt this app's reports from the shared folder earlier SDK versions wrote to, so
    // they are delivered from the per-app folder below. Reports from other apps stay put.
    [self migrateLegacyCrashReports];

    // First, check for any NEW crash report from PLCrashReporter
    // The crash-time metadata is embedded in the crash report via customData
    if ([self.crashReporter hasPendingCrashReport]) {
        [self handleNewCrashFromPLCrashReporter];
    }

    // Enrich any persisted hang reports (recorded during a prior session) with the
    // delegate's attachments and application log. Hang reports are written while the
    // main thread is wedged, where calling back into the delegate would risk deadlock,
    // so enrichment is deferred to here — the next launch, on the main thread — exactly
    // as crash attachments are gathered in handleNewCrashFromPLCrashReporter.
    [self enrichPendingHangReports];

    // Then, process any pending crash reports from our crashes directory
    // This includes both new crashes and previously failed uploads
    [self processPendingCrashReports];
    
    // When a debugger is attached, PLCrashReporter's Mach exception handler conflicts
    // with LLDB's exception ports, causing SIGTRAP (signal 5) termination.
    // Skip enabling the crash reporter but still process pending crashes above.
    if ([self isDebuggerAttached]) {
        NSLog(@"BugSplat: Debugger attached - crash reporting disabled for this session");
        self.isStartInvoked = YES;
        return;
    }

    // Set crash-time metadata on PLCrashReporter BEFORE enabling it
    // If a crash occurs, this metadata will be saved WITH the crash report
    [self updateCrashReporterCustomData];

    // Enable crash reporter for this session
    NSError *error = nil;
    if (![self.crashReporter enableCrashReporterAndReturnError:&error]) {
        NSLog(@"BugSplat: Failed to enable crash reporter: %@", error);
        return;
    }

    [self startHangDetectionIfEnabled];

    self.isStartInvoked = YES;
}

#pragma mark - Hang Detection

/// YES while the main run loop is in a mode that stops it servicing the main queue.
///
/// Hangs are detected by counting pings dispatched to the main queue that go unanswered, and
/// ordinary modal AppKit UI blocks the main thread in exactly that way: -runModal on an alert
/// or a save panel, menu tracking, a live window drag. None of those are hangs, but all of
/// them look like one from the watchdog thread, so detection is suppressed while they are up.
///
/// The mode is read from the main run loop rather than the current one, because this is
/// called on the watchdog thread. Always NO off macOS - UIKit has no blocking modal run loop.
static BOOL BugSplatMainThreadBlockedByUI(void)
{
#if TARGET_OS_OSX
    CFStringRef mode = CFRunLoopCopyCurrentMode(CFRunLoopGetMain());
    if (!mode) {
        return NO;
    }
    BOOL blocked = CFEqual(mode, (__bridge CFStringRef)NSModalPanelRunLoopMode)
                || CFEqual(mode, (__bridge CFStringRef)NSEventTrackingRunLoopMode);
    CFRelease(mode);
    return blocked;
#else
    return NO;
#endif
}


/// Returns YES when the current executable is an app extension (.appex bundle).
- (BOOL)isRunningInAppExtension
{
    NSString *bundlePath = [[NSBundle mainBundle] bundlePath];
    return [bundlePath hasSuffix:@".appex"];
}

- (void)startHangDetectionIfEnabled
{
    // Either opt-in starts the same monitoring; they differ only in what happens to the
    // captured report.
    if (!self.enableHangDetection && !self.enableNonFatalHangReporting) {
        return;
    }
    if (self.hangTracker) {
        return;
    }
    if (self.isTestInstance) {
        // Tests exercise the tracker directly; do not auto-start a real one.
        return;
    }
    if ([self isRunningInAppExtension]) {
        NSLog(@"BugSplat: Hang detection not supported in app extensions; skipping");
        return;
    }

    // Capture the main thread's mach port while we are definitely on main, so the live
    // hang report can mark main as the crashed thread (the report is generated later
    // from the hang queue, where pthread_self would yield the wrong thread).
    NSAssert([NSThread isMainThread], @"BugSplat -start must be invoked on the main thread for hang detection");
    if (_mainThreadMachPort == MACH_PORT_NULL) {
        _mainThreadMachPort = pthread_mach_thread_np(pthread_self());
    }

    // Attach the per-launch session id as an attribute so crashes from this launch
    // can be correlated with any fatal hang that was persisted before termination.
    if (!self.launchId) {
        self.launchId = self.sessionID.UUIDString;
        [self setValue:self.launchId forAttribute:kBugSplatHangAttrLaunchId];
    }

    // Serialize hang delegate callbacks so detect / recover can't race on file I/O.
    if (!self.hangQueue) {
        self.hangQueue = dispatch_queue_create("com.bugsplat.hang-handler", DISPATCH_QUEUE_SERIAL);
    }

#if TARGET_OS_IOS || TARGET_OS_TV
    // Install the notification observers that maintain the cached application-active
    // state the watchdog polls. Idempotent.
    [BugSplat installApplicationActiveObservers];
#endif

    __weak __typeof(self) weakSelf = self;
    NSTimeInterval threshold = self.hangDetectionThreshold;
    self.hangTracker = [[BugSplatHangTracker alloc] initWithThresholdSeconds:threshold
                                                                    delegate:self
                                                      isDebuggerAttachedBlock:^BOOL {
        __strong __typeof(weakSelf) strongSelf = weakSelf;
        return strongSelf ? [strongSelf isDebuggerAttached] : NO;
    }
                                                            isAppActiveBlock:^BOOL {
        return [BugSplat isApplicationActive];
    }
                                                isMainThreadBlockedByUIBlock:^BOOL {
        return BugSplatMainThreadBlockedByUI();
    }];

    [self.hangTracker start];
    NSLog(@"BugSplat: Hang detection enabled (threshold %.2fs, fatal %@, non-fatal %@)",
          self.hangTracker.thresholdSeconds,
          self.enableHangDetection ? @"YES" : @"NO",
          self.enableNonFatalHangReporting ? @"YES" : @"NO");
}

#if TARGET_OS_IOS || TARGET_OS_TV
/// Cached foreground-active state, updated via NSNotificationCenter on the main thread
/// and read without locking (or dispatching) from the hang-tracker watchdog thread.
///
/// Using dispatch_sync to the main queue here would deadlock: when the main thread is
/// actually hung (exactly the case we want to report), the watchdog can never acquire
/// main to read applicationState, so no hang report would ever be persisted.
static _Atomic(bool) sBugSplatApplicationActive = true;

+ (void)installApplicationActiveObservers
{
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSOperationQueue *mainQueue = [NSOperationQueue mainQueue];
        NSNotificationCenter *center = [NSNotificationCenter defaultCenter];

        // Seed the cached state from the current application state.
        atomic_store(&sBugSplatApplicationActive,
                     [UIApplication sharedApplication].applicationState == UIApplicationStateActive);

        [center addObserverForName:UIApplicationDidBecomeActiveNotification
                            object:nil
                             queue:mainQueue
                        usingBlock:^(NSNotification *note) {
            atomic_store(&sBugSplatApplicationActive, true);
        }];
        [center addObserverForName:UIApplicationWillResignActiveNotification
                            object:nil
                             queue:mainQueue
                        usingBlock:^(NSNotification *note) {
            atomic_store(&sBugSplatApplicationActive, false);
        }];
        [center addObserverForName:UIApplicationDidEnterBackgroundNotification
                            object:nil
                             queue:mainQueue
                        usingBlock:^(NSNotification *note) {
            atomic_store(&sBugSplatApplicationActive, false);
        }];
        [center addObserverForName:UIApplicationWillEnterForegroundNotification
                            object:nil
                             queue:mainQueue
                        usingBlock:^(NSNotification *note) {
            // Foreground but not yet active - treat as inactive for hang purposes,
            // DidBecomeActive will flip the flag shortly.
            atomic_store(&sBugSplatApplicationActive, false);
        }];
    });
}
#endif

/// Lock-free check for whether the app is currently active. Safe to call from any thread,
/// including while the main thread is hung.
+ (BOOL)isApplicationActive
{
#if TARGET_OS_IOS || TARGET_OS_TV
    return atomic_load(&sBugSplatApplicationActive);
#else
    return YES;
#endif
}

#pragma mark - BugSplatHangTrackerDelegate

- (void)hangTracker:(BugSplatHangTracker *)tracker
didDetectHangWithDuration:(NSTimeInterval)duration
           appState:(NSString *)appState
{
    // Callback runs on the tracker's watchdog thread; marshal to our serial queue.
    // Stamp the detection time here rather than inside the persist step so
    // bugsplat-hang-recovered-after-ms measures from detection, not from capture.
    CFAbsoluteTime detectedAt = CFAbsoluteTimeGetCurrent();
    NSUInteger index = atomic_fetch_add(&_hangDetectionCount, 1);
    dispatch_async(self.hangQueue, ^{
        NSString *filename = [self persistHangReportWithDuration:duration appState:appState];

        if ([self.hangsRecoveredBeforePersist containsIndex:index]) {
            [self.hangsRecoveredBeforePersist removeIndex:index];
            if (filename) {
                [self handleRecoveredHangWithFilename:filename detectedAt:detectedAt];
            }
            return;
        }

        if (!self.pendingHangFilenames) {
            self.pendingHangFilenames = [NSMutableDictionary dictionary];
            self.pendingHangDetectedAt = [NSMutableDictionary dictionary];
        }
        self.pendingHangFilenames[@(index)] = filename ?: (id)[NSNull null];
        self.pendingHangDetectedAt[@(index)] = @(detectedAt);
    });
}

- (void)hangTrackerDidRecoverFromHang:(BugSplatHangTracker *)tracker
{
    NSUInteger index = atomic_fetch_add(&_hangRecoveryCount, 1);
    dispatch_async(self.hangQueue, ^{
        id filename = self.pendingHangFilenames[@(index)];
        if (!filename) {
            if (!self.hangsRecoveredBeforePersist) {
                self.hangsRecoveredBeforePersist = [NSMutableIndexSet indexSet];
            }
            [self.hangsRecoveredBeforePersist addIndex:index];
            return;
        }

        CFAbsoluteTime detectedAt = self.pendingHangDetectedAt[@(index)].doubleValue;
        [self.pendingHangFilenames removeObjectForKey:@(index)];
        [self.pendingHangDetectedAt removeObjectForKey:@(index)];
        if ([filename isKindOfClass:[NSString class]]) {
            [self handleRecoveredHangWithFilename:filename detectedAt:detectedAt];
        }
    });
}

/// Upload or discard the report of a hang the main thread recovered from. Called on the hang queue.
- (void)handleRecoveredHangWithFilename:(NSString *)filename detectedAt:(CFAbsoluteTime)detectedAt
{
    if ([self.currentHangFilename isEqualToString:filename]) {
        self.currentHangFilename = nil;
    }

    if ([self shouldReportRecoveredHang]) {
        [self reportNonFatalHangWithFilename:filename detectedAt:detectedAt];
        return;
    }

    [self cleanupCrashReportWithFilename:filename];
    NSLog(@"BugSplat: Main thread recovered from hang; removed persisted report %@", filename);
}

#pragma mark - Non-Fatal Hang Reporting

/// Whether a hang the main thread recovered from should be uploaded rather than discarded.
/// Called on the hang queue.
- (BOOL)shouldReportRecoveredHang
{
    if (!self.enableNonFatalHangReporting) {
        return NO;
    }

    if (self.nonFatalHangReportCount >= kBugSplatMaxNonFatalHangReportsPerSession) {
        NSLog(@"BugSplat: Recovered hang not reported - session cap of %lu non-fatal hang report(s) reached",
              (unsigned long)kBugSplatMaxNonFatalHangReportsPerSession);
        return NO;
    }

    CFAbsoluteTime last = self.lastNonFatalHangReportTime;
    if (last > 0 && (CFAbsoluteTimeGetCurrent() - last) < kBugSplatMinNonFatalHangReportIntervalSeconds) {
        NSLog(@"BugSplat: Recovered hang not reported - less than %.0fs since the last non-fatal hang report",
              kBugSplatMinNonFatalHangReportIntervalSeconds);
        return NO;
    }

    return YES;
}

/**
 * Turn the report persisted at detection time into a non-fatal report and upload it,
 * leaving the app running. Called on the hang queue.
 */
- (void)reportNonFatalHangWithFilename:(NSString *)filename detectedAt:(CFAbsoluteTime)detectedAt
{
    NSDictionary *metadata = [self markHangReportNonFatalWithFilename:filename detectedAt:detectedAt];
    if (!metadata) {
        [self cleanupCrashReportWithFilename:filename];
        return;
    }

    // Count the report against the session budget as soon as it is committed to disk, so a
    // failing network can't let repeated hangs retry past the cap.
    self.nonFatalHangReportCount = self.nonFatalHangReportCount + 1;
    self.lastNonFatalHangReportTime = CFAbsoluteTimeGetCurrent();

    NSUUID *reportSessionID = nil;
    NSString *reportSessionIDString = metadata[kBugSplatMetaKeySessionID];
    if ([reportSessionIDString isKindOfClass:[NSString class]]) {
        reportSessionID = [[NSUUID alloc] initWithUUIDString:reportSessionIDString];
    }

    // The main thread has recovered, so the delegate can safely be asked for this session's
    // attachments and application log, and told the report is about to be sent - all on the
    // main thread, exactly as crash reports do at launch. The hop is async: the app keeps
    // running and nothing blocks on the upload.
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            return;
        }

        // The delegate has to be asked on main, but the resulting file I/O does not belong
        // there: the tracker is still armed and a large session log written back to disk
        // could wedge the very thread that just recovered. The hang queue is serial, so the
        // write it is handed here is ordered ahead of the upload dispatched below.
        [strongSelf enrichHangReportWithFilename:filename persistOnHangQueue:YES];

        // Let the delegate veto this report, exactly as the launch-time path does. Without
        // this, an in-session non-fatal hang would be the one report an app cannot suppress:
        // it bypasses processPendingCrashReports, so the hook there never sees it, and only
        // a failed upload would hand it to the next launch's scanner to be asked about.
        //
        // Consulted after enrichment, matching the crash path, where attachments and the
        // application log are gathered at ingestion before the hook is asked. The metadata
        // in hand is used rather than re-reading it, because the enrichment write above is
        // queued on the hang queue and may not have landed yet.
        if (![strongSelf shouldSendPersistedReportWithFilename:filename metadata:metadata]) {
            NSLog(@"BugSplat: Delegate declined non-fatal hang report %@ - discarding without uploading", filename);
            dispatch_async(strongSelf.hangQueue, ^{
                [strongSelf cleanupCrashReportWithFilename:filename];
            });
            return;
        }

        // Nothing to send through, so leave the report - already rewritten as non-fatal
        // with hangReportOnNextLaunch=YES - for the next launch's scanner. willSend is not
        // fired for a send that will not happen: a delegate that allocates per-send state
        // there would never get the didFinish/didFail that releases it.
        if (!strongSelf.uploadService) {
            NSLog(@"BugSplat: No upload service; non-fatal hang report %@ will be sent on the next launch", filename);
            return;
        }

        @try {
            if ([strongSelf.delegate respondsToSelector:@selector(bugSplatWillSendCrashReport:sessionID:)]) {
                [strongSelf.delegate bugSplatWillSendCrashReport:strongSelf sessionID:reportSessionID];
            } else if ([strongSelf.delegate respondsToSelector:@selector(bugSplatWillSendCrashReport:)]) {
                [strongSelf.delegate bugSplatWillSendCrashReport:strongSelf];
            }
        } @catch (NSException *exception) {
            NSLog(@"BugSplat: Exception in bugSplatWillSendCrashReport delegate (non-fatal hang): %@ - %@",
                  exception.name, exception.reason);
        }

        dispatch_async(strongSelf.hangQueue, ^{
            [strongSelf uploadNonFatalHangReportWithFilename:filename sessionID:reportSessionID];
        });
    });
}

/**
 * Rewrite a persisted hang report in place so it reads as non-fatal: swap the exception
 * name in the report text and add the non-fatal attributes to the metadata. Returns the
 * metadata that was written, or nil if the report is unusable - in which case the caller
 * discards it. Called on the hang queue.
 */
- (nullable NSDictionary *)markHangReportNonFatalWithFilename:(NSString *)filename detectedAt:(CFAbsoluteTime)detectedAt
{
    NSString *crashesDir = [self crashesDirectoryPath];
    if (!crashesDir) {
        return nil;
    }

    NSString *crashFilePath = [[crashesDir stringByAppendingPathComponent:filename]
                               stringByAppendingPathExtension:kBugSplatCrashFileExtension];
    NSString *metaFilePath = [[crashesDir stringByAppendingPathComponent:filename]
                              stringByAppendingPathExtension:kBugSplatMetaFileExtension];

    NSString *reportText = [NSString stringWithContentsOfFile:crashFilePath
                                                     encoding:NSUTF8StringEncoding
                                                        error:NULL];
    NSMutableDictionary *metadata = [[NSDictionary dictionaryWithContentsOfFile:metaFilePath] mutableCopy];
    if (reportText.length == 0 || !metadata) {
        NSLog(@"BugSplat: Recovered hang report %@ is incomplete on disk; discarding", filename);
        return nil;
    }

    // The exception name is the only thing the backend uses to tell a hang from a crash, so
    // swapping it is what moves this report into its own group. The reason string and the
    // captured stacks are left untouched so the same hang site groups consistently.
    //
    // The swap has to be confirmed, not assumed: stringByReplacingOccurrencesOfString:
    // returns the input unchanged when the name is absent, which would upload a report
    // still reading "App Hang (Fatal)" while its metadata claims bugsplat-hang-fatal=false.
    // That report would group with real fatal hangs, so discard it instead.
    BOOL hasFatalName = [reportText rangeOfString:kBugSplatHangExceptionNameFatal].location != NSNotFound;
    BOOL alreadyNonFatal = [reportText rangeOfString:kBugSplatHangExceptionNameNonFatal].location != NSNotFound;
    if (!hasFatalName && !alreadyNonFatal) {
        NSLog(@"BugSplat: Recovered hang report %@ carries neither hang exception name; discarding", filename);
        return nil;
    }

    if (hasFatalName) {
        NSString *nonFatalText = [reportText stringByReplacingOccurrencesOfString:kBugSplatHangExceptionNameFatal
                                                                      withString:kBugSplatHangExceptionNameNonFatal];
        NSData *nonFatalData = [nonFatalText dataUsingEncoding:NSUTF8StringEncoding];
        if (!nonFatalData || ![nonFatalData writeToFile:crashFilePath atomically:YES]) {
            NSLog(@"BugSplat: Failed to rewrite recovered hang report %@ as non-fatal; discarding", filename);
            return nil;
        }
    }

    NSMutableDictionary<NSString *, NSString *> *attributes =
        [metadata[kBugSplatMetaKeyAttributes] isKindOfClass:[NSDictionary class]]
            ? [metadata[kBugSplatMetaKeyAttributes] mutableCopy]
            : [NSMutableDictionary dictionary];
    attributes[kBugSplatHangAttrFatal] = @"false";
    if (detectedAt > 0) {
        attributes[kBugSplatHangAttrRecoveredAfterMs] =
            [NSString stringWithFormat:@"%.0f", (CFAbsoluteTimeGetCurrent() - detectedAt) * 1000.0];
    }
    metadata[kBugSplatMetaKeyAttributes] = attributes;

    // Now that the report is non-fatal it is uploadable whatever enableHangDetection says,
    // so a failed in-session upload still retries at the next launch.
    metadata[kBugSplatMetaKeyHangReportOnNextLaunch] = @YES;
    // It was uploaded in-session without a dialog, so a retry at the next launch is silent
    // too, even when autoSubmitFatalHangReport left the flag unset at capture.
    metadata[kBugSplatMetaKeyUserSubmitted] = @YES;

    if (![metadata writeToFile:metaFilePath atomically:YES]) {
        NSLog(@"BugSplat: Failed to rewrite recovered hang metadata for %@; discarding", filename);
        return nil;
    }

    return metadata;
}

/**
 * Upload a recovered hang report in the background. Called on the hang queue.
 *
 * Deliberately does not go through processPendingCrashReports: that path owns the
 * launch-time state machine (sendingInProgress, the crash dialog, clearing the session's
 * custom attributes, chaining to the next pending report) and running it mid-session would
 * disturb a live app. On failure the report is left on disk with userSubmitted=YES, so the
 * ordinary next-launch scanner retries it silently.
 */
- (void)uploadNonFatalHangReportWithFilename:(NSString *)filename sessionID:(nullable NSUUID *)reportSessionID
{
    NSString *crashesDir = [self crashesDirectoryPath];
    if (!crashesDir) {
        [self finishNonFatalHangUploadWithSuccess:NO
                                            error:[self nonFatalHangUploadErrorWithDescription:@"Crashes directory is unavailable"]
                                        sessionID:reportSessionID];
        return;
    }

    BugSplatUploadService *uploadService = self.uploadService;
    if (!uploadService) {
        NSLog(@"BugSplat: No upload service; non-fatal hang report %@ will be sent on the next launch", filename);
        [self finishNonFatalHangUploadWithSuccess:NO
                                            error:[self nonFatalHangUploadErrorWithDescription:@"No upload service"]
                                        sessionID:reportSessionID];
        return;
    }

    NSString *crashFilePath = [[crashesDir stringByAppendingPathComponent:filename]
                               stringByAppendingPathExtension:kBugSplatCrashFileExtension];
    NSString *metaFilePath = [[crashesDir stringByAppendingPathComponent:filename]
                              stringByAppendingPathExtension:kBugSplatMetaFileExtension];

    NSData *reportData = [NSData dataWithContentsOfFile:crashFilePath];
    NSDictionary *persistedMetadata = [NSDictionary dictionaryWithContentsOfFile:metaFilePath];
    if (!reportData || reportData.length == 0 || !persistedMetadata) {
        NSLog(@"BugSplat: Non-fatal hang report %@ vanished before upload; discarding", filename);
        [self cleanupCrashReportWithFilename:filename];
        [self finishNonFatalHangUploadWithSuccess:NO
                                            error:[self nonFatalHangUploadErrorWithDescription:@"Report files vanished before upload"]
                                        sessionID:reportSessionID];
        return;
    }

    BugSplatCrashMetadata *uploadMetadata = [[BugSplatCrashMetadata alloc] init];
    uploadMetadata.database = persistedMetadata[kBugSplatMetaKeyDatabase];
    uploadMetadata.applicationName = persistedMetadata[kBugSplatMetaKeyApplicationName];
    uploadMetadata.applicationVersion = persistedMetadata[kBugSplatMetaKeyApplicationVersion];
    uploadMetadata.userName = persistedMetadata[kBugSplatMetaKeyUserName];
    uploadMetadata.userEmail = persistedMetadata[kBugSplatMetaKeyUserEmail];
    uploadMetadata.userDescription = persistedMetadata[kBugSplatMetaKeyComments];
    uploadMetadata.crashTime = persistedMetadata[kBugSplatMetaKeyTimestamp];
    uploadMetadata.attributes = persistedMetadata[kBugSplatMetaKeyAttributes];
    uploadMetadata.applicationLog = persistedMetadata[kBugSplatMetaKeyApplicationLog];
    uploadMetadata.notes = persistedMetadata[kBugSplatMetaKeyNotes];
    uploadMetadata.applicationKey = persistedMetadata[kBugSplatMetaKeyAppKey];

    NSArray<BugSplatAttachment *> *attachments = [self loadPersistedAttachmentsForCrashFilename:filename];

    NSLog(@"BugSplat: Uploading non-fatal hang report %@ (app: %@ %@, database: %@)...",
          filename, uploadMetadata.applicationName, uploadMetadata.applicationVersion, uploadMetadata.database);

    __weak typeof(self) weakSelf = self;
    [uploadService uploadCrashReport:reportData
                       crashFilename:@"crash.crashlog"
                         attachments:attachments
                            metadata:uploadMetadata
                          completion:^(BOOL success, NSError *error, NSString *infoUrl, NSNumber *crashId) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            return;
        }

        if (success) {
            NSLog(@"BugSplat: Non-fatal hang report %@ uploaded successfully", filename);
            // Remove the files before reporting success, so an app that exits on didFinish
            // does not leave the report behind to be sent again at the next launch.
            dispatch_async(strongSelf.hangQueue, ^{
                [strongSelf cleanupCrashReportWithFilename:filename];
                [strongSelf finishNonFatalHangUploadWithSuccess:YES error:nil sessionID:reportSessionID];
            });
            return;
        }

        // Leave the files in place - the next-launch scanner retries them silently.
        NSLog(@"BugSplat: Failed to upload non-fatal hang report %@: %@ (will retry on next launch)",
              filename, error);
        [strongSelf finishNonFatalHangUploadWithSuccess:NO error:error sessionID:reportSessionID];
    }];
}

/// An NSError for the non-fatal hang paths that fail before the upload service is reached,
/// so the delegate's didFail callback always carries a reason.
- (NSError *)nonFatalHangUploadErrorWithDescription:(NSString *)description
{
    return [NSError errorWithDomain:kBugSplatHangErrorDomain
                               code:kBugSplatHangErrorCodeUploadUnavailable
                           userInfo:@{NSLocalizedDescriptionKey: description}];
}

/**
 * Deliver the one terminal lifecycle callback for a non-fatal hang upload, on the main
 * thread.
 *
 * bugSplatWillSendCrashReport: has already fired by the time this report reaches the
 * upload, so every way out of it has to end in exactly one didFinish/didFail - a delegate
 * that allocates per-send state in willSend leaks it otherwise. The main-thread hop is
 * explicit because BugSplatUploadService only guarantees main for network outcomes: its
 * validation failures run the completion synchronously on the caller's thread, which here
 * is the hang queue.
 */
- (void)finishNonFatalHangUploadWithSuccess:(BOOL)success
                                      error:(nullable NSError *)error
                                  sessionID:(nullable NSUUID *)reportSessionID
{
    // bugSplat:didFailWithError: takes a nonnull NSError, which Swift delegates see as
    // non-optional, but the upload completion's error is nullable. No current failure path
    // leaves it nil; substitute one rather than rely on that staying true.
    NSError *reportedError = success
        ? nil
        : (error ?: [self nonFatalHangUploadErrorWithDescription:@"Non-fatal hang upload failed"]);

    dispatch_block_t notify = ^{
        @try {
            if (success) {
                if ([self.delegate respondsToSelector:@selector(bugSplatDidFinishSendingCrashReport:sessionID:)]) {
                    [self.delegate bugSplatDidFinishSendingCrashReport:self sessionID:reportSessionID];
                } else if ([self.delegate respondsToSelector:@selector(bugSplatDidFinishSendingCrashReport:)]) {
                    [self.delegate bugSplatDidFinishSendingCrashReport:self];
                }
            } else {
                if ([self.delegate respondsToSelector:@selector(bugSplat:didFailWithError:sessionID:)]) {
                    [self.delegate bugSplat:self didFailWithError:reportedError sessionID:reportSessionID];
                } else if ([self.delegate respondsToSelector:@selector(bugSplat:didFailWithError:)]) {
                    [self.delegate bugSplat:self didFailWithError:reportedError];
                }
            }
        } @catch (NSException *exception) {
            NSLog(@"BugSplat: Exception in upload lifecycle delegate (non-fatal hang): %@ - %@",
                  exception.name, exception.reason);
        }
    };

    if ([NSThread isMainThread]) {
        notify();
    } else {
        dispatch_async(dispatch_get_main_queue(), notify);
    }
}

/**
 * Capture a live report via PLCrashReporter with a synthetic "App Hang (Fatal)" exception,
 * text-format it, and persist it (plus metadata) to the crashes directory so the normal
 * next-launch scanner uploads it through the existing pipeline. Called on the hang queue.
 * Returns the report's basename, or nil if nothing was persisted.
 */
- (nullable NSString *)persistHangReportWithDuration:(NSTimeInterval)duration appState:(NSString *)appState
{
    NSString *reason = [NSString stringWithFormat:@"Main thread unresponsive for %.0f ms", duration * 1000.0];
    // Capture cannot know the outcome yet, so it always writes the fatal name;
    // markHangReportNonFatalWithFilename:detectedAt: rewrites it if the app recovers.
    NSException *hangException = [NSException exceptionWithName:kBugSplatHangExceptionNameFatal
                                                         reason:reason
                                                       userInfo:nil];

    NSError *error = nil;
    NSData *liveReportData = nil;
    PLCrashReporter *plCrashReporter = (PLCrashReporter *)self.crashReporterInternal;
    mach_port_t mainThreadPort = _mainThreadMachPort;
    @try {
        if (mainThreadPort != MACH_PORT_NULL) {
            // Mark main as the crashed thread so the dashboard's crashed-thread view
            // points at what's actually hung, rather than the hang-queue worker.
            liveReportData = [plCrashReporter generateLiveReportWithThread:mainThreadPort
                                                                 exception:hangException
                                                                     error:&error];
        } else {
            liveReportData = [plCrashReporter generateLiveReportWithException:hangException error:&error];
        }
    } @catch (NSException *exception) {
        NSLog(@"BugSplat: Exception generating live hang report: %@ - %@", exception.name, exception.reason);
        return nil;
    }

    if (!liveReportData || liveReportData.length == 0) {
        NSLog(@"BugSplat: Failed to generate live hang report: %@", error);
        return nil;
    }

    NSString *reportText = nil;
    @try {
        PLCrashReport *parsed = [[PLCrashReport alloc] initWithData:liveReportData error:&error];
        if (parsed) {
            reportText = [PLCrashReportTextFormatter stringValueForCrashReport:parsed
                                                                withTextFormat:PLCrashReportTextFormatiOS];
        }
    } @catch (NSException *exception) {
        NSLog(@"BugSplat: Exception formatting live hang report: %@ - %@", exception.name, exception.reason);
    }

    if (reportText.length == 0) {
        reportText = [NSString stringWithFormat:@"%@\n%@\n[Hang report text unavailable]\n",
                      kBugSplatHangExceptionNameFatal, reason];
    }

    NSString *crashesDir = [self crashesDirectoryPath];
    if (!crashesDir) {
        NSLog(@"BugSplat: Failed to get crashes directory for hang report");
        return nil;
    }

    // Use millisecond precision so a hang -> recover -> hang cycle inside the
    // same second can't generate two reports with the same filename. Keeps
    // monotonic sort order without introducing a separator that the existing
    // path parsing would have to learn about.
    NSString *hangFilename = [NSString stringWithFormat:@"%.0f%@",
                              [NSDate timeIntervalSinceReferenceDate] * 1000.0,
                              kBugSplatHangFilenameSuffix];

    NSData *textData = [reportText dataUsingEncoding:NSUTF8StringEncoding];
    NSString *crashFilePath = [[crashesDir stringByAppendingPathComponent:hangFilename]
                               stringByAppendingPathExtension:kBugSplatCrashFileExtension];
    if (![textData writeToFile:crashFilePath atomically:YES]) {
        NSLog(@"BugSplat: Failed to write hang report to disk");
        return nil;
    }

    // Build metadata. Unlike crashes there is no PLCrashReporter customData to extract from,
    // so we snapshot current values directly - this is safe because the main thread is hung
    // and nothing else is mutating these properties while this runs.
    NSMutableDictionary *metadata = [NSMutableDictionary dictionary];
    NSDate *now = [NSDate date];
    NSString *nowISO = BugSplatPersistedTimestampFromDate(now);

    metadata[kBugSplatMetaKeyTimestamp] = nowISO;
    metadata[kBugSplatMetaKeyDatabase] = self.bugSplatDatabase;
    metadata[kBugSplatMetaKeyApplicationName] = self.resolvedApplicationName;
    metadata[kBugSplatMetaKeyApplicationVersion] = self.resolvedApplicationVersion;
    // The hang happened in THIS session, so the current session ID is the right one
    metadata[kBugSplatMetaKeySessionID] = self.sessionID.UUIDString;
    // A report still on disk at the next launch is a hang the app never recovered from.
    // Only upload it then if fatal hang reporting was opted in to when it was captured.
    metadata[kBugSplatMetaKeyHangReportOnNextLaunch] = @(self.enableHangDetection);
    metadata[kBugSplatMetaKeyBundleIdentifier] = [self appStorageIdentifier];
    if (self.userName) metadata[kBugSplatMetaKeyUserName] = self.userName;
    if (self.userEmail) metadata[kBugSplatMetaKeyUserEmail] = self.userEmail;
    if (self.appKey) metadata[kBugSplatMetaKeyAppKey] = self.appKey;
    if (self.notes) metadata[kBugSplatMetaKeyNotes] = self.notes;

    NSMutableDictionary<NSString *, NSString *> *attributes = self.attributes
        ? [self.attributes mutableCopy]
        : [NSMutableDictionary dictionary];
    attributes[kBugSplatHangAttrDurationMs] = [NSString stringWithFormat:@"%.0f", duration * 1000.0];
    attributes[kBugSplatHangAttrDetectedAt] = nowISO;
    attributes[kBugSplatHangAttrAppState] = appState ?: @"unknown";
    if (self.launchId) {
        attributes[kBugSplatHangAttrLaunchId] = self.launchId;
    }
    metadata[kBugSplatMetaKeyAttributes] = attributes;

    // Leaving userSubmitted unset routes the report down the same submission path a crash report
    // takes. That is not the same as showing a dialog: whether one appears is then
    // autoSubmitCrashReport's call, which defaults to NO on macOS and YES on iOS.
    // autoSubmitFatalHangReport opts out of that path entirely - stamping the flag is precisely
    // what makes the next-launch scanner submit silently, since shouldSendCrashSilently: checks
    // it before it ever consults autoSubmitCrashReport.
    if (self.autoSubmitFatalHangReport) {
        metadata[kBugSplatMetaKeyUserSubmitted] = @YES;
    }

    NSString *metaFilePath = [[crashesDir stringByAppendingPathComponent:hangFilename]
                              stringByAppendingPathExtension:kBugSplatMetaFileExtension];
    if (![metadata writeToFile:metaFilePath atomically:YES]) {
        // Without the .meta file the next-launch scanner sees an orphan .crash that
        // lacks database and attributes - it would either fail to upload or surface a
        // dialog carrying none of the hang's context. Drop the .crash too so we don't
        // leak a half-formed report.
        NSLog(@"BugSplat: Failed to write hang metadata; removing orphan crash file");
        [[NSFileManager defaultManager] removeItemAtPath:crashFilePath error:nil];
        return nil;
    }

    self.currentHangFilename = hangFilename;
    NSLog(@"BugSplat: Persisted hang report %@ (duration %.0fms, state %@)",
          hangFilename, duration * 1000.0, appState);
    return hangFilename;
}

#pragma mark - Crash Report Handling

/**
 * Handle a new crash from PLCrashReporter.
 * This method copies the crash data to our crashes directory for offline retry support,
 * then purges the PLCrashReporter pending report.
 */
- (void)handleNewCrashFromPLCrashReporter
{
    NSLog(@"BugSplat: Processing new crash report from PLCrashReporter...");
    
    NSError *error = nil;
    NSData *crashData = nil;
    
    @try {
        crashData = [self.crashReporter loadPendingCrashReportDataAndReturnError:&error];
    } @catch (NSException *exception) {
        NSLog(@"BugSplat: Exception loading crash report: %@ - %@", exception.name, exception.reason);
        [self.crashReporter purgePendingCrashReport];
        return;
    }
    
    if (!crashData || crashData.length == 0) {
        NSLog(@"BugSplat: Failed to load crash report: %@", error);
        [self.crashReporter purgePendingCrashReport];
        return;
    }
    
    // Parse crash report to get text representation
    PLCrashReport *crashReport = nil;
    NSString *crashReportText = nil;
    
    @try {
        crashReport = [[PLCrashReport alloc] initWithData:crashData error:&error];
        if (crashReport) {
            crashReportText = [PLCrashReportTextFormatter stringValueForCrashReport:crashReport
                                                                     withTextFormat:PLCrashReportTextFormatiOS];
        }
    } @catch (NSException *exception) {
        NSLog(@"BugSplat: Exception parsing crash report: %@ - %@", exception.name, exception.reason);
    }
    
    // Ensure we have some crash report text
    if (!crashReportText || crashReportText.length == 0) {
        crashReportText = @"[Crash report text unavailable]";
    }
    
    // Generate a unique filename for this crash based on timestamp
    NSString *crashFilename = [NSString stringWithFormat:@"%.0f", [NSDate timeIntervalSinceReferenceDate]];
    self.currentCrashFilename = crashFilename;
    
    // Persist the crash report text to disk
    NSString *crashesDir = [self crashesDirectoryPath];
    if (!crashesDir) {
        NSLog(@"BugSplat: Failed to get crashes directory");
        [self.crashReporter purgePendingCrashReport];
        return;
    }
    
    NSData *textCrashData = [crashReportText dataUsingEncoding:NSUTF8StringEncoding];
    if (!textCrashData) {
        NSLog(@"BugSplat: Failed to encode crash report text");
        [self.crashReporter purgePendingCrashReport];
        return;
    }
    
    NSString *crashFilePath = [[crashesDir stringByAppendingPathComponent:crashFilename] 
                               stringByAppendingPathExtension:kBugSplatCrashFileExtension];
    BOOL writeSuccess = [textCrashData writeToFile:crashFilePath atomically:YES];
    if (!writeSuccess) {
        NSLog(@"BugSplat: Failed to write crash report to disk");
        [self.crashReporter purgePendingCrashReport];
        return;
    }
    
    NSLog(@"BugSplat: Persisted crash report to %@.%@", crashFilename, kBugSplatCrashFileExtension);
    
    // Extract crash-time properties from PLCrashReporter's customData BEFORE asking the
    // delegate for attachments, so the crashed session's ID can be passed along.
    // This data was set BEFORE the crash occurred and is bundled WITH the crash.
    NSDictionary *crashTimeProperties = nil;
    if (crashReport.customData) {
        @try {
            crashTimeProperties = [NSKeyedUnarchiver unarchivedObjectOfClass:[NSDictionary class]
                                                                    fromData:crashReport.customData
                                                                       error:nil];
        } @catch (NSException *exception) {
            NSLog(@"BugSplat: Exception deserializing customData: %@ - %@", exception.name, exception.reason);
        }
    }

    // The ID of the session that crashed. Nil for reports recorded by SDK versions
    // that predate session tracking.
    NSUUID *crashedSessionID = nil;
    NSString *crashedSessionIDString = crashTimeProperties[kBugSplatMetaKeySessionID];
    if ([crashedSessionIDString isKindOfClass:[NSString class]]) {
        crashedSessionID = [[NSUUID alloc] initWithUUIDString:crashedSessionIDString];
    }

    // IMMEDIATELY gather attachments from delegate and persist to disk
    // This captures attachment data early, before app state changes.
    // The sessionID-aware delegate methods are preferred so the delegate can return
    // attachments recorded for the session that crashed.
    NSMutableArray<BugSplatAttachment *> *attachments = [NSMutableArray array];

    @try {
        if ([self.delegate respondsToSelector:@selector(attachmentsForBugSplat:sessionID:)]) {
            NSArray *delegateAttachments = [self.delegate attachmentsForBugSplat:self sessionID:crashedSessionID];
            if (delegateAttachments) {
                [attachments addObjectsFromArray:delegateAttachments];
            }
        } else if ([self.delegate respondsToSelector:@selector(attachmentForBugSplat:sessionID:)]) {
            BugSplatAttachment *attachment = [self.delegate attachmentForBugSplat:self sessionID:crashedSessionID];
            if (attachment) {
                [attachments addObject:attachment];
            }
        } else if ([self.delegate respondsToSelector:@selector(attachmentsForBugSplat:)]) {
            NSArray *delegateAttachments = [self.delegate attachmentsForBugSplat:self];
            if (delegateAttachments) {
                [attachments addObjectsFromArray:delegateAttachments];
            }
        } else if ([self.delegate respondsToSelector:@selector(attachmentForBugSplat:)]) {
            BugSplatAttachment *attachment = [self.delegate attachmentForBugSplat:self];
            if (attachment) {
                [attachments addObject:attachment];
            }
        }
    } @catch (NSException *exception) {
        NSLog(@"BugSplat: Exception in delegate attachment method: %@ - %@", exception.name, exception.reason);
    }

    // Persist attachments to disk with crash filename prefix
    if (attachments.count > 0) {
        [self persistAttachments:attachments forCrashFilename:crashFilename];
    }
    
    // Build and persist metadata for THIS CRASH
    // The crash-time properties are embedded in the crash report via PLCrashReporter's customData
    NSMutableDictionary *metadata = [NSMutableDictionary dictionary];
    
    // Use the actual crash time from the crash report, fall back to current time if unavailable
    NSDate *crashTimestamp = crashReport.systemInfo.timestamp ?: [NSDate date];
    
    // Store as ISO 8601 string for reliable persistence and API compatibility
    NSString *crashTimeISO = BugSplatPersistedTimestampFromDate(crashTimestamp);
    metadata[kBugSplatMetaKeyTimestamp] = crashTimeISO;

    // Carry the crashed session's ID into the per-crash metadata so it survives offline
    // retries and can be passed to delegate callbacks when the report is finally sent
    if (crashedSessionID) {
        metadata[kBugSplatMetaKeySessionID] = crashedSessionID.UUIDString;
    }

    // PLCrashReporter keeps a separate pending report per app, so this crash is this app's.
    metadata[kBugSplatMetaKeyBundleIdentifier] = [self appStorageIdentifier];

    // crashTimeProperties was extracted from the crash report's customData above
    if (crashTimeProperties) {
        // Use the properties that were set when the crash occurred
        if (crashTimeProperties[kBugSplatMetaKeyDatabase]) {
            metadata[kBugSplatMetaKeyDatabase] = crashTimeProperties[kBugSplatMetaKeyDatabase];
        }
        if (crashTimeProperties[kBugSplatMetaKeyApplicationName]) {
            metadata[kBugSplatMetaKeyApplicationName] = crashTimeProperties[kBugSplatMetaKeyApplicationName];
        }
        if (crashTimeProperties[kBugSplatMetaKeyApplicationVersion]) {
            metadata[kBugSplatMetaKeyApplicationVersion] = crashTimeProperties[kBugSplatMetaKeyApplicationVersion];
        }
        if (crashTimeProperties[kBugSplatMetaKeyUserName]) {
            metadata[kBugSplatMetaKeyUserName] = crashTimeProperties[kBugSplatMetaKeyUserName];
        }
        if (crashTimeProperties[kBugSplatMetaKeyUserEmail]) {
            metadata[kBugSplatMetaKeyUserEmail] = crashTimeProperties[kBugSplatMetaKeyUserEmail];
        }
        if (crashTimeProperties[kBugSplatMetaKeyAppKey]) {
            metadata[kBugSplatMetaKeyAppKey] = crashTimeProperties[kBugSplatMetaKeyAppKey];
        }
        if (crashTimeProperties[kBugSplatMetaKeyNotes]) {
            metadata[kBugSplatMetaKeyNotes] = crashTimeProperties[kBugSplatMetaKeyNotes];
        }
        if (crashTimeProperties[kBugSplatMetaKeyAttributes]) {
            metadata[kBugSplatMetaKeyAttributes] = crashTimeProperties[kBugSplatMetaKeyAttributes];
        }
        
        NSLog(@"BugSplat: Extracted crash-time metadata from crash report - database: %@, app: %@ %@",
              metadata[kBugSplatMetaKeyDatabase],
              metadata[kBugSplatMetaKeyApplicationName],
              metadata[kBugSplatMetaKeyApplicationVersion]);
    } else {
        // No customData in crash report - this is an old crash or customData wasn't set
        // Fall back to current values
        NSLog(@"BugSplat: No crash-time metadata in crash report, using current values");
        metadata[kBugSplatMetaKeyDatabase] = self.bugSplatDatabase;
        metadata[kBugSplatMetaKeyApplicationName] = self.resolvedApplicationName;
        metadata[kBugSplatMetaKeyApplicationVersion] = self.resolvedApplicationVersion;
        if (self.userName) metadata[kBugSplatMetaKeyUserName] = self.userName;
        if (self.userEmail) metadata[kBugSplatMetaKeyUserEmail] = self.userEmail;
        if (self.appKey) metadata[kBugSplatMetaKeyAppKey] = self.appKey;
        if (self.notes) metadata[kBugSplatMetaKeyNotes] = self.notes;
        if (self.attributes) metadata[kBugSplatMetaKeyAttributes] = self.attributes;
    }
    
    // Get application log from delegate, preferring the sessionID-aware variant
    @try {
        if ([self.delegate respondsToSelector:@selector(applicationLogForBugSplat:sessionID:)]) {
            NSString *appLog = [self.delegate applicationLogForBugSplat:self sessionID:crashedSessionID];
            if (appLog) metadata[kBugSplatMetaKeyApplicationLog] = appLog;
        } else if ([self.delegate respondsToSelector:@selector(applicationLogForBugSplat:)]) {
            NSString *appLog = [self.delegate applicationLogForBugSplat:self];
            if (appLog) metadata[kBugSplatMetaKeyApplicationLog] = appLog;
        }
    } @catch (NSException *exception) {
        NSLog(@"BugSplat: Exception in applicationLogForBugSplat delegate: %@ - %@", exception.name, exception.reason);
    }
    
    // Persist metadata
    NSString *metaFilePath = [[crashesDir stringByAppendingPathComponent:crashFilename] 
                              stringByAppendingPathExtension:kBugSplatMetaFileExtension];
    [metadata writeToFile:metaFilePath atomically:YES];
    
    // IMPORTANT: Purge PLCrashReporter's pending report now that we've saved a copy
    // This ensures we don't process the same crash twice
    [self.crashReporter purgePendingCrashReport];
    NSLog(@"BugSplat: Purged PLCrashReporter pending report (copy saved for retry)");
}

/**
 * Gather delegate attachments and application log for any persisted hang reports.
 *
 * A hang report is written by persistHangReportWithDuration:appState: while the main
 * thread is unresponsive, so — unlike a crash — it cannot ask the delegate for
 * attachments at capture time without risking a deadlock against the wedged main
 * thread. Instead the report sits on disk and is enriched here, at the next launch,
 * on the same thread crashes are enriched (the start path). Each report is enriched
 * at most once; the result is persisted next to the report so the existing upload
 * pipeline picks it up just like a crash's attachments.
 */
- (void)enrichPendingHangReports
{
    for (NSString *baseName in [self getPendingCrashFiles]) {
        if ([baseName hasSuffix:kBugSplatHangFilenameSuffix]) {
            [self enrichHangReportWithFilename:baseName];
        }
    }
}

/**
 * Enrich a single persisted hang report. Called at the next launch for a hang the app
 * never recovered from, and - once the main thread is running again - just before a
 * recovered hang is uploaded in-session. Reads its session ID from the .meta file,
 * asks the delegate (preferring the sessionID-aware variants) for attachments and an
 * application log for that session, persists the attachments alongside the report and
 * the application log into the .meta, then marks the report enriched so offline-retry
 * launches don't invoke the delegate again.
 */
- (void)enrichHangReportWithFilename:(NSString *)hangFilename
{
    [self enrichHangReportWithFilename:hangFilename persistOnHangQueue:NO];
}

/**
 * As above. When persistOnHangQueue is YES the delegate is still queried on the calling
 * (main) thread, but writing the attachments and the updated metadata back to disk is
 * handed to the serial hang queue instead of running inline - see the in-session caller.
 */
- (void)enrichHangReportWithFilename:(NSString *)hangFilename persistOnHangQueue:(BOOL)persistOnHangQueue
{
    NSString *crashesDir = [self crashesDirectoryPath];
    if (!crashesDir) {
        return;
    }

    NSString *metaFilePath = [[crashesDir stringByAppendingPathComponent:hangFilename]
                              stringByAppendingPathExtension:kBugSplatMetaFileExtension];
    NSMutableDictionary *metadata = [[NSDictionary dictionaryWithContentsOfFile:metaFilePath] mutableCopy];
    if (!metadata) {
        // No (or unreadable) metadata: leave the report for processPendingCrashReports,
        // which handles malformed reports.
        return;
    }

    // This report survived to a new launch, so the hang was fatal. If it was captured with
    // only non-fatal reporting enabled, uploading it now would deliver a fatal hang report
    // the integrator never asked for - discard it instead. Reports already rewritten as
    // non-fatal set this to YES, so an in-session upload that failed is still retried.
    if (BugSplatHangReportBarredFromLaterLaunch(metadata)) {
        NSLog(@"BugSplat: Discarding hang report %@ - fatal hang reporting was not enabled when it was captured",
              hangFilename);
        [self cleanupCrashReportWithFilename:hangFilename];
        return;
    }

    // Enrich at most once. On retry launches the already-persisted attachments and
    // application log are reused as-is; re-running the delegate could duplicate work
    // or fail outright (the app may have deleted its per-session log by now).
    if ([metadata[kBugSplatMetaKeyHangEnriched] boolValue]) {
        return;
    }

    // The ID of the session that hung, recovered from metadata. The delegate uses it to
    // look up session-scoped data (e.g. that session's log file) exactly as for a crash.
    // Nil for hang reports recorded by SDK versions that predate session tracking.
    NSUUID *hangSessionID = nil;
    NSString *hangSessionIDString = metadata[kBugSplatMetaKeySessionID];
    if ([hangSessionIDString isKindOfClass:[NSString class]]) {
        hangSessionID = [[NSUUID alloc] initWithUUIDString:hangSessionIDString];
    }

    // Gather attachments, preferring the sessionID-aware variants, mirroring
    // handleNewCrashFromPLCrashReporter.
    NSMutableArray<BugSplatAttachment *> *attachments = [NSMutableArray array];
    @try {
        if ([self.delegate respondsToSelector:@selector(attachmentsForBugSplat:sessionID:)]) {
            NSArray *delegateAttachments = [self.delegate attachmentsForBugSplat:self sessionID:hangSessionID];
            if (delegateAttachments) {
                [attachments addObjectsFromArray:delegateAttachments];
            }
        } else if ([self.delegate respondsToSelector:@selector(attachmentForBugSplat:sessionID:)]) {
            BugSplatAttachment *attachment = [self.delegate attachmentForBugSplat:self sessionID:hangSessionID];
            if (attachment) {
                [attachments addObject:attachment];
            }
        } else if ([self.delegate respondsToSelector:@selector(attachmentsForBugSplat:)]) {
            NSArray *delegateAttachments = [self.delegate attachmentsForBugSplat:self];
            if (delegateAttachments) {
                [attachments addObjectsFromArray:delegateAttachments];
            }
        } else if ([self.delegate respondsToSelector:@selector(attachmentForBugSplat:)]) {
            BugSplatAttachment *attachment = [self.delegate attachmentForBugSplat:self];
            if (attachment) {
                [attachments addObject:attachment];
            }
        }
    } @catch (NSException *exception) {
        NSLog(@"BugSplat: Exception in delegate attachment method (hang): %@ - %@", exception.name, exception.reason);
    }

    // Application log, preferring the sessionID-aware variant.
    @try {
        if ([self.delegate respondsToSelector:@selector(applicationLogForBugSplat:sessionID:)]) {
            NSString *appLog = [self.delegate applicationLogForBugSplat:self sessionID:hangSessionID];
            if (appLog) metadata[kBugSplatMetaKeyApplicationLog] = appLog;
        } else if ([self.delegate respondsToSelector:@selector(applicationLogForBugSplat:)]) {
            NSString *appLog = [self.delegate applicationLogForBugSplat:self];
            if (appLog) metadata[kBugSplatMetaKeyApplicationLog] = appLog;
        }
    } @catch (NSException *exception) {
        NSLog(@"BugSplat: Exception in applicationLogForBugSplat delegate (hang): %@ - %@", exception.name, exception.reason);
    }

    // Mark enriched (even when nothing was gathered) so we don't re-scan the delegate
    // on every subsequent launch, matching the once-at-ingestion model used for crashes.
    metadata[kBugSplatMetaKeyHangEnriched] = @YES;

    dispatch_block_t persist = ^{
        if (attachments.count > 0) {
            [self persistAttachments:attachments forCrashFilename:hangFilename];
        }

        if ([metadata writeToFile:metaFilePath atomically:YES]) {
            NSLog(@"BugSplat: Enriched hang report %@ (%lu attachment(s), session %@)",
                  hangFilename, (unsigned long)attachments.count, hangSessionID.UUIDString ?: @"none");
        } else {
            NSLog(@"BugSplat: Failed to rewrite hang metadata after enrichment for %@", hangFilename);
        }
    };

    if (persistOnHangQueue && self.hangQueue) {
        dispatch_async(self.hangQueue, persist);
    } else {
        persist();
    }
}

/**
 * Process any pending crash reports from our crashes directory.
 * This handles both new crashes and previously failed uploads (offline retry).
 *
 * Processes newest-first so:
 * - The most recent crash (likely needing a dialog) is shown to the user first
 * - Older crashes (already submitted, retrying) are sent silently after
 */
- (void)processPendingCrashReports
{
    if (self.sendingInProgress) {
        NSLog(@"BugSplat: Sending already in progress, skipping");
        return;
    }
    
    NSArray<NSString *> *pendingCrashFiles = [self pendingCrashFilesForCrashPipeline];
    if (pendingCrashFiles.count == 0) {
        NSLog(@"BugSplat: No pending crash reports found");
        return;
    }
    
    NSLog(@"BugSplat: Found %lu pending crash report(s)", (unsigned long)pendingCrashFiles.count);
    self.sendingInProgress = YES;
    
    // Process the newest crash first (last in the sorted array)
    // When crashes stack up we want to show the dialog for the newest crash immediately instead of waiting for older crashes to be processed.
    NSString *crashFilename = pendingCrashFiles.lastObject;
    self.currentCrashFilename = crashFilename;
    
    NSString *crashesDir = [self crashesDirectoryPath];
    NSString *crashFilePath = [[crashesDir stringByAppendingPathComponent:crashFilename] 
                               stringByAppendingPathExtension:kBugSplatCrashFileExtension];
    
    // Load crash report text
    NSData *crashData = [NSData dataWithContentsOfFile:crashFilePath];
    if (!crashData || crashData.length == 0) {
        NSLog(@"BugSplat: Failed to load crash report from %@, cleaning up", crashFilename);
        [self cleanupCrashReportWithFilename:crashFilename];
        self.sendingInProgress = NO;
        [self processPendingCrashReports];
        return;
    }
    
    NSString *crashReportText = [[NSString alloc] initWithData:crashData encoding:NSUTF8StringEncoding];
    if (!crashReportText) {
        NSLog(@"BugSplat: Failed to decode crash report text, cleaning up");
        [self cleanupCrashReportWithFilename:crashFilename];
        self.sendingInProgress = NO;
        [self processPendingCrashReports];
        return;
    }
    
    // Load metadata
    NSString *metaFilePath = [[crashesDir stringByAppendingPathComponent:crashFilename] 
                              stringByAppendingPathExtension:kBugSplatMetaFileExtension];
    NSDictionary *metadata = [NSDictionary dictionaryWithContentsOfFile:metaFilePath];
    
    // Let the delegate veto this report before anything is uploaded or shown. This sits
    // ahead of the silent/dialog fork so a NO suppresses both, and it runs on every delivery
    // attempt - a report kept on disk by a failed upload is asked about again next launch.
    if (![self shouldSendPersistedReportWithFilename:crashFilename metadata:metadata]) {
        NSLog(@"BugSplat: Delegate declined crash report %@ - discarding without uploading", crashFilename);
        [self cleanupCrashReportWithFilename:crashFilename];
        self.sendingInProgress = NO;
        // Drain the rest of the queue the same way the load-failure paths above do,
        // otherwise declined reports would block the reports behind them.
        [self processPendingCrashReports];
        return;
    }

    // Determine if we should send silently or show a dialog
    BOOL sendSilently = [self shouldSendCrashSilently:metadata];
    
    if (sendSilently) {
        NSLog(@"BugSplat: Sending crash %@ silently", crashFilename);
        [self submitCrashSilentlyWithFilename:crashFilename
                              crashReportText:crashReportText
                                     metadata:metadata];
    } else {
#if TARGET_OS_OSX
        [self showCrashReportDialogForFilename:crashFilename 
                               crashReportText:crashReportText 
                                      metadata:metadata];
#else
        [self showCrashReportAlertForFilename:crashFilename 
                              crashReportText:crashReportText 
                                     metadata:metadata];
#endif
    }
}

/**
 * Ask the delegate whether a persisted report should be sent at all.
 *
 * Returns YES when the delegate does not implement the hook, so apps that never adopt it
 * keep today's behaviour exactly. A delegate that raises is treated as having no opinion
 * for the same reason - an exception is indistinguishable from an unimplemented method,
 * and the established behaviour is to send.
 */
- (BOOL)shouldSendPersistedReportWithFilename:(NSString *)crashFilename
                                     metadata:(NSDictionary *)metadata
{
    id<BugSplatDelegate> delegate = self.delegate;
    if (![delegate respondsToSelector:@selector(bugSplat:shouldSendCrashReport:)]) {
        return YES;
    }

    BugSplatCrashInfo *crashInfo = [self crashInfoForFilename:crashFilename metadata:metadata];

    BOOL shouldSend = YES;
    @try {
        shouldSend = [delegate bugSplat:self shouldSendCrashReport:crashInfo];
    } @catch (NSException *exception) {
        NSLog(@"BugSplat: Exception in bugSplat:shouldSendCrashReport: delegate: %@ - %@ (sending the report)",
              exception.name, exception.reason);
    }

    return shouldSend;
}

/**
 * Build the BugSplatCrashInfo handed to the delegate, entirely from the metadata recorded
 * alongside the report, so it describes the session that crashed rather than this one.
 *
 * Hang reports are identified by their filename suffix, which is how the rest of the
 * pipeline tells them apart from crashes.
 */
- (BugSplatCrashInfo *)crashInfoForFilename:(NSString *)crashFilename
                                   metadata:(NSDictionary *)metadata
{
    // The filename suffix only says "this is a hang" - a recovered hang is rewritten in place
    // by -markHangReportNonFatalWithFilename: and keeps the same name, so fatal vs non-fatal
    // has to come from the attribute that rewrite stamps.
    BugSplatCrashInfoType type = BugSplatCrashInfoTypeCrash;
    if ([crashFilename hasSuffix:kBugSplatHangFilenameSuffix]) {
        id attributes = metadata[kBugSplatMetaKeyAttributes];
        id fatal = [attributes isKindOfClass:[NSDictionary class]] ? attributes[kBugSplatHangAttrFatal] : nil;
        type = [fatal isEqual:@"false"] ? BugSplatCrashInfoTypeNonFatalHang
                                        : BugSplatCrashInfoTypeFatalHang;
    }

    NSUUID *sessionID = nil;
    id sessionIDValue = metadata[kBugSplatMetaKeySessionID];
    if ([sessionIDValue isKindOfClass:[NSString class]]) {
        sessionID = [[NSUUID alloc] initWithUUIDString:sessionIDValue];
    }

    id applicationName = metadata[kBugSplatMetaKeyApplicationName];
    if (![applicationName isKindOfClass:[NSString class]]) {
        applicationName = nil;
    }

    id applicationVersion = metadata[kBugSplatMetaKeyApplicationVersion];
    if (![applicationVersion isKindOfClass:[NSString class]]) {
        applicationVersion = nil;
    }

    return [[BugSplatCrashInfo alloc] initWithType:type
                                         sessionID:sessionID
                                         crashDate:BugSplatDateFromPersistedTimestamp(metadata[kBugSplatMetaKeyTimestamp])
                                   applicationName:applicationName
                                applicationVersion:applicationVersion
                                     userSubmitted:[metadata[kBugSplatMetaKeyUserSubmitted] boolValue]];
}

/**
 * Determine if a crash should be sent silently (without showing a dialog).
 */
- (BOOL)shouldSendCrashSilently:(NSDictionary *)metadata
{
    // User already submitted this crash (retrying after failed upload)
    if ([metadata[kBugSplatMetaKeyUserSubmitted] boolValue]) {
        return YES;
    }
    
    // Auto-submit is enabled
    if (self.autoSubmitCrashReport) {
        return YES;
    }
    
#if TARGET_OS_OSX
    // Crash report has expired. An unparseable timestamp is unknown, not expired - skip the check
    // and let the method return NO, which shows the dialog rather than silently sending a report
    // the user was never shown. autoSubmitCrashReport was already ruled out above.
    if (self.expirationTimeInterval > 0) {
        NSDate *reportDate = BugSplatDateFromPersistedTimestamp(metadata[kBugSplatMetaKeyTimestamp]);
        if (reportDate) {
            NSTimeInterval timeSinceCrash = -[reportDate timeIntervalSinceNow];
            if (timeSinceCrash > self.expirationTimeInterval) {
                NSLog(@"BugSplat: Crash report expired (%.0f seconds old)", timeSinceCrash);
                return YES;
            }
        } else if (metadata[kBugSplatMetaKeyTimestamp]) {
            NSLog(@"BugSplat: Could not read crash report timestamp; skipping the expiration check");
        }
    }
#else
    // iOS: User chose "Always Send"
    if ([self.userDefaultsInternal boolForKey:kBugSplatUserDefaultsAlwaysSend]) {
        return YES;
    }
#endif
    
    return NO;
}

/**
 * Submit a crash report silently (without user interaction).
 */
- (void)submitCrashSilentlyWithFilename:(NSString *)crashFilename
                        crashReportText:(NSString *)crashReportText
                               metadata:(NSDictionary *)metadata
{
    // Use ONLY values from the per-crash metadata - no fallbacks to current values
    [self submitPersistedCrashReportWithFilename:crashFilename 
                                 crashReportText:crashReportText 
                                        metadata:metadata 
                                        userName:metadata[kBugSplatMetaKeyUserName]
                                       userEmail:metadata[kBugSplatMetaKeyUserEmail]
                                        comments:metadata[kBugSplatMetaKeyComments]
                                   isInteractive:NO];
}

/**
 * Get list of pending crash report filenames (without extension), sorted oldest first.
 */
- (NSArray<NSString *> *)getPendingCrashFiles
{
    NSString *crashesDir = [self crashesDirectoryPath];
    if (!crashesDir) {
        return @[];
    }
    
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSError *error = nil;
    NSArray *files = [fileManager contentsOfDirectoryAtPath:crashesDir error:&error];
    if (error || !files) {
        return @[];
    }
    
    NSMutableArray<NSString *> *crashFilenames = [NSMutableArray array];
    NSString *crashExtension = [NSString stringWithFormat:@".%@", kBugSplatCrashFileExtension];
    NSString *appIdentifier = [self appStorageIdentifier];

    for (NSString *filename in files) {
        if ([filename hasSuffix:crashExtension]) {
            // Extract base filename without extension
            NSString *baseName = [filename stringByDeletingPathExtension];

            // Defense in depth: the directory is already per app, but a report whose .meta
            // names another app is never this app's to show, send or delete. Leave it alone.
            NSString *metaFilePath = [[crashesDir stringByAppendingPathComponent:baseName]
                                      stringByAppendingPathExtension:kBugSplatMetaFileExtension];
            NSDictionary *metadata = [NSDictionary dictionaryWithContentsOfFile:metaFilePath];
            id owner = metadata[kBugSplatMetaKeyBundleIdentifier];
            if ([owner isKindOfClass:[NSString class]] && ![owner isEqualToString:appIdentifier]) {
                NSLog(@"BugSplat: Skipping crash report %@, which belongs to %@", baseName, owner);
                continue;
            }

            [crashFilenames addObject:baseName];
        }
    }
    
    // Sort by filename (which is timestamp-based) to process oldest first
    [crashFilenames sortUsingSelector:@selector(compare:)];
    
    return crashFilenames;
}

/// The .meta sidecar for a pending report, or nil when it is missing or unreadable.
- (nullable NSDictionary *)persistedMetadataForCrashFilename:(NSString *)baseName
{
    NSString *crashesDir = [self crashesDirectoryPath];
    if (!crashesDir) {
        return nil;
    }

    NSString *metaFilePath = [[crashesDir stringByAppendingPathComponent:baseName]
                              stringByAppendingPathExtension:kBugSplatMetaFileExtension];
    return [NSDictionary dictionaryWithContentsOfFile:metaFilePath];
}

/**
 * YES when a pending report is a hang captured by the session that is running right now.
 *
 * The in-session non-fatal path owns such a report and uploads it outside the crash state
 * machine. Letting that machine claim it would submit it as a crash - clearing the live
 * session's custom attributes on success, including bugsplat-hang-launch-id - and the
 * Don't Send path would delete it out from under an upload that has already fired
 * bugSplatWillSendCrashReport:. A failed in-session upload is still retried at the next
 * launch, where the session ID no longer matches.
 */
- (BOOL)isCurrentSessionHangReportWithFilename:(NSString *)baseName
{
    if (![baseName hasSuffix:kBugSplatHangFilenameSuffix]) {
        return NO;
    }

    NSString *reportSessionID = [self persistedMetadataForCrashFilename:baseName][kBugSplatMetaKeySessionID];
    return [reportSessionID isKindOfClass:[NSString class]]
        && [reportSessionID isEqualToString:self.sessionID.UUIDString];
}

/**
 * The pending reports processPendingCrashReports may upload, with the hang reports it must
 * not touch removed: this session's own recovered hangs, and hangs captured without
 * fatal-hang opt-in, which are discarded here rather than sent.
 *
 * enrichHangReportWithFilename: applies the same opt-in rule, but only at launch;
 * processPendingCrashReports also runs mid-session, a second after each successful upload.
 */
- (NSArray<NSString *> *)pendingCrashFilesForCrashPipeline
{
    NSMutableArray<NSString *> *uploadable = [NSMutableArray array];

    for (NSString *baseName in [self getPendingCrashFiles]) {
        if ([self isCurrentSessionHangReportWithFilename:baseName]) {
            continue;
        }

        // A hang report without its .meta (the process died between the two writes) no longer
        // says whether fatal hang reporting was on, so this launch's setting decides.
        NSDictionary *hangMetadata = [baseName hasSuffix:kBugSplatHangFilenameSuffix]
            ? [self persistedMetadataForCrashFilename:baseName]
            : nil;
        if ([baseName hasSuffix:kBugSplatHangFilenameSuffix] &&
            (hangMetadata ? BugSplatHangReportBarredFromLaterLaunch(hangMetadata) : !self.enableHangDetection)) {
            NSLog(@"BugSplat: Discarding hang report %@ - fatal hang reporting was not enabled when it was captured",
                  baseName);
            [self cleanupCrashReportWithFilename:baseName];
            continue;
        }

        [uploadable addObject:baseName];
    }

    return uploadable;
}

#if TARGET_OS_OSX
- (void)showCrashReportDialogForFilename:(NSString *)crashFilename
                         crashReportText:(NSString *)crashReportText
                                metadata:(NSDictionary *)metadata
{
    // Notify delegate (wrapped to prevent crashes in crash handler)
    @try {
        if ([self.delegate respondsToSelector:@selector(bugSplatWillShowSubmitCrashReportAlert:)]) {
            [self.delegate bugSplatWillShowSubmitCrashReportAlert:self];
        }
    } @catch (NSException *exception) {
        NSLog(@"BugSplat: Exception in bugSplatWillShowSubmitCrashReportAlert delegate: %@ - %@", exception.name, exception.reason);
    }
    
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            self.crashReportWindow = [[BugSplatCrashReportWindow alloc] init];
            self.crashReportWindow.applicationName = self.resolvedApplicationName;
            self.crashReportWindow.bannerImage = self.bannerImage;
            self.crashReportWindow.crashReportText = crashReportText;
            self.crashReportWindow.askUserDetails = self.askUserDetails;
            
            if (self.persistUserDetails) {
                self.crashReportWindow.prefillUserName = self.userName;
                self.crashReportWindow.prefillUserEmail = self.userEmail;
            }
            
            void (^completionHandler)(BugSplatUserAction, NSString *, NSString *, NSString *) = ^(BugSplatUserAction action, NSString *userName, NSString *userEmail, NSString *comments) {
                @try {
                    if (action == BugSplatUserActionSend) {
                        // Persist user details if enabled
                        if (self.persistUserDetails) {
                            if (userName.length > 0) self.userName = userName;
                            if (userEmail.length > 0) self.userEmail = userEmail;
                        }
                        
                        // The user's approval covers every pending report, not just the one the
                        // dialog described. Mark the others before this upload starts so they are
                        // sent silently after it, and retried silently on the next launch if the
                        // batch is interrupted, instead of each getting its own dialog.
                        [self markAllPendingCrashesAsSubmittedWithUserName:userName
                                                                 userEmail:userEmail
                                                            exceptFilename:crashFilename];
                        
                        // Submit this crash with user-provided details
                        // Note: After this completes, remaining crashes will be sent SILENTLY
                        [self submitPersistedCrashReportWithFilename:crashFilename
                                                     crashReportText:crashReportText
                                                            metadata:metadata
                                                            userName:userName
                                                           userEmail:userEmail
                                                            comments:comments
                                                       isInteractive:YES];
                    } else {
                        // User cancelled - cleanup ALL pending crash reports (following HockeyApp behavior)
                        @try {
                            if ([self.delegate respondsToSelector:@selector(bugSplatWillCancelSendingCrashReport:)]) {
                                [self.delegate bugSplatWillCancelSendingCrashReport:self];
                            }
                        } @catch (NSException *exception) {
                            NSLog(@"BugSplat: Exception in bugSplatWillCancelSendingCrashReport delegate: %@ - %@", exception.name, exception.reason);
                        }
                        
                        // Cleanup ALL pending crash reports since user declined
                        [self cleanupAllPendingCrashReports];
                        self.attributes = nil;
                        self.sendingInProgress = NO;
                    }
                } @catch (NSException *exception) {
                    NSLog(@"BugSplat: Exception in crash report completion handler: %@ - %@", exception.name, exception.reason);
                    [self cleanupCrashReportWithFilename:crashFilename];
                    self.sendingInProgress = NO;
                }
                
                self.crashReportWindow = nil;
            };
            
            if (self.presentModally) {
                [self.crashReportWindow showModalWithCompletion:completionHandler];
            } else {
                [self.crashReportWindow showWithCompletion:completionHandler];
            }
        } @catch (NSException *exception) {
            NSLog(@"BugSplat: Exception showing crash report dialog: %@ - %@", exception.name, exception.reason);
            // Fall back to auto-submit if dialog fails - use metadata values only
            [self submitPersistedCrashReportWithFilename:crashFilename
                                         crashReportText:crashReportText
                                                metadata:metadata
                                                userName:metadata[kBugSplatMetaKeyUserName]
                                               userEmail:metadata[kBugSplatMetaKeyUserEmail]
                                                comments:metadata[kBugSplatMetaKeyComments]
                                           isInteractive:NO];
        }
    });
}
#else
// iOS crash report alert implementation
- (void)showCrashReportAlertForFilename:(NSString *)crashFilename
                        crashReportText:(NSString *)crashReportText
                               metadata:(NSDictionary *)metadata
{
    // Notify delegate (wrapped to prevent crashes in crash handler)
    @try {
        if ([self.delegate respondsToSelector:@selector(bugSplatWillShowSubmitCrashReportAlert:)]) {
            [self.delegate bugSplatWillShowSubmitCrashReportAlert:self];
        }
    } @catch (NSException *exception) {
        NSLog(@"BugSplat: Exception in bugSplatWillShowSubmitCrashReportAlert delegate: %@ - %@", exception.name, exception.reason);
    }
    
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            NSString *appName = self.resolvedApplicationName;
            NSString *title = [NSString stringWithFormat:@"%@ Quit Unexpectedly", appName];
            NSString *message = @"Would you like to send a crash report so we can fix the problem?";
            
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                           message:message
                                                                    preferredStyle:UIAlertControllerStyleAlert];
            
            // "Don't Send" action
            UIAlertAction *dontSendAction = [UIAlertAction actionWithTitle:@"Don't Send"
                                                                     style:UIAlertActionStyleCancel
                                                                   handler:^(UIAlertAction *action) {
                @try {
                    if ([self.delegate respondsToSelector:@selector(bugSplatWillCancelSendingCrashReport:)]) {
                        [self.delegate bugSplatWillCancelSendingCrashReport:self];
                    }
                } @catch (NSException *exception) {
                    NSLog(@"BugSplat: Exception in bugSplatWillCancelSendingCrashReport delegate: %@ - %@", exception.name, exception.reason);
                }
                
                // Cleanup ALL pending crash reports since user declined
                [self cleanupAllPendingCrashReports];
                self.attributes = nil;
                self.sendingInProgress = NO;
            }];
            [alert addAction:dontSendAction];
            
            // "Send" action
            UIAlertAction *sendAction = [UIAlertAction actionWithTitle:@"Send"
                                                                 style:UIAlertActionStyleDefault
                                                               handler:^(UIAlertAction *action) {
                // The user's approval covers every pending report, not just the one the alert
                // described. The alert collects no name or email, so nil leaves each report's
                // own persisted values in place.
                [self markAllPendingCrashesAsSubmittedWithUserName:nil
                                                         userEmail:nil
                                                    exceptFilename:crashFilename];
                
                [self submitPersistedCrashReportWithFilename:crashFilename
                                             crashReportText:crashReportText
                                                    metadata:metadata
                                                    userName:metadata[kBugSplatMetaKeyUserName]
                                                   userEmail:metadata[kBugSplatMetaKeyUserEmail]
                                                    comments:metadata[kBugSplatMetaKeyComments]
                                               isInteractive:YES];
            }];
            [alert addAction:sendAction];
            
            // "Always Send" action
            UIAlertAction *alwaysSendAction = [UIAlertAction actionWithTitle:@"Always Send"
                                                                       style:UIAlertActionStyleDefault
                                                                     handler:^(UIAlertAction *action) {
                // Save the "always send" preference
                [self.userDefaultsInternal setBool:YES forKey:kBugSplatUserDefaultsAlwaysSend];
                
                // Notify delegate
                @try {
                    if ([self.delegate respondsToSelector:@selector(bugSplatWillSendCrashReportsAlways:)]) {
                        [self.delegate bugSplatWillSendCrashReportsAlways:self];
                    }
                } @catch (NSException *exception) {
                    NSLog(@"BugSplat: Exception in bugSplatWillSendCrashReportsAlways delegate: %@ - %@", exception.name, exception.reason);
                }
                
                // Same as "Send": this approval covers every pending report.
                [self markAllPendingCrashesAsSubmittedWithUserName:nil
                                                         userEmail:nil
                                                    exceptFilename:crashFilename];
                
                [self submitPersistedCrashReportWithFilename:crashFilename
                                             crashReportText:crashReportText
                                                    metadata:metadata
                                                    userName:metadata[kBugSplatMetaKeyUserName]
                                                   userEmail:metadata[kBugSplatMetaKeyUserEmail]
                                                    comments:metadata[kBugSplatMetaKeyComments]
                                               isInteractive:YES];
            }];
            [alert addAction:alwaysSendAction];
            
            // Find the top-most view controller to present the alert
            UIViewController *presentingViewController = [self topMostViewController];
            if (presentingViewController) {
                [presentingViewController presentViewController:alert animated:YES completion:nil];
            } else {
                NSLog(@"BugSplat: Could not find view controller to present crash report alert, auto-submitting...");
                // Fall back to auto-submit if no view controller available - use metadata values only
                [self submitPersistedCrashReportWithFilename:crashFilename
                                             crashReportText:crashReportText
                                                    metadata:metadata
                                                    userName:metadata[kBugSplatMetaKeyUserName]
                                                   userEmail:metadata[kBugSplatMetaKeyUserEmail]
                                                    comments:metadata[kBugSplatMetaKeyComments]
                                               isInteractive:NO];
            }
        } @catch (NSException *exception) {
            NSLog(@"BugSplat: Exception showing crash report alert: %@ - %@", exception.name, exception.reason);
            // Fall back to auto-submit if alert fails - use metadata values only
            [self submitPersistedCrashReportWithFilename:crashFilename
                                         crashReportText:crashReportText
                                                metadata:metadata
                                                userName:metadata[kBugSplatMetaKeyUserName]
                                               userEmail:metadata[kBugSplatMetaKeyUserEmail]
                                                comments:metadata[kBugSplatMetaKeyComments]
                                           isInteractive:NO];
        }
    });
}

/**
 * Find the top-most view controller in the app to present the alert.
 */
- (UIViewController *)topMostViewController
{
    UIWindowScene *activeScene = nil;
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (scene.activationState == UISceneActivationStateForegroundActive && [scene isKindOfClass:[UIWindowScene class]]) {
            activeScene = (UIWindowScene *)scene;
            break;
        }
    }
    
    if (!activeScene) {
        // Fall back to any foreground inactive scene
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (scene.activationState == UISceneActivationStateForegroundInactive && [scene isKindOfClass:[UIWindowScene class]]) {
                activeScene = (UIWindowScene *)scene;
                break;
            }
        }
    }
    
    if (!activeScene) {
        return nil;
    }
    
    UIWindow *keyWindow = nil;
    for (UIWindow *window in activeScene.windows) {
        if (window.isKeyWindow) {
            keyWindow = window;
            break;
        }
    }
    
    if (!keyWindow) {
        keyWindow = activeScene.windows.firstObject;
    }
    
    if (!keyWindow) {
        return nil;
    }
    
    UIViewController *rootViewController = keyWindow.rootViewController;
    return [self topViewControllerWithRootViewController:rootViewController];
}

- (UIViewController *)topViewControllerWithRootViewController:(UIViewController *)rootViewController
{
    if (!rootViewController) {
        return nil;
    }
    
    if (rootViewController.presentedViewController) {
        return [self topViewControllerWithRootViewController:rootViewController.presentedViewController];
    }
    
    if ([rootViewController isKindOfClass:[UINavigationController class]]) {
        UINavigationController *navigationController = (UINavigationController *)rootViewController;
        return [self topViewControllerWithRootViewController:navigationController.visibleViewController];
    }
    
    if ([rootViewController isKindOfClass:[UITabBarController class]]) {
        UITabBarController *tabBarController = (UITabBarController *)rootViewController;
        return [self topViewControllerWithRootViewController:tabBarController.selectedViewController];
    }
    
    return rootViewController;
}
#endif

/**
 * Submit a persisted crash report.
 * On success, the crash files are deleted and remaining crashes are sent SILENTLY (no dialog).
 * On failure, the crash files are kept for retry on next app launch.
 *
 * @param isInteractive YES if this crash was submitted via user interaction (dialog),
 *                      NO if sent silently. On macOS, interactive submissions will open
 *                      the infoUrl in the browser if one is returned.
 */
- (void)submitPersistedCrashReportWithFilename:(NSString *)crashFilename
                               crashReportText:(NSString *)crashReportText
                                      metadata:(NSDictionary *)persistedMetadata
                                      userName:(NSString *)userName
                                     userEmail:(NSString *)userEmail
                                      comments:(NSString *)comments
                                 isInteractive:(BOOL)isInteractive
{
    // Mark this crash as user-submitted and persist any comments
    // This ensures: 1) comments survive failed uploads, 2) we know to retry silently
    [self markCrashAsSubmittedWithComments:comments userName:userName userEmail:userEmail forCrashFilename:crashFilename];

    // The ID of the session this report was recorded in, recovered from the per-crash
    // metadata. Nil for reports recorded by SDK versions that predate session tracking.
    NSUUID *reportSessionID = nil;
    NSString *reportSessionIDString = persistedMetadata[kBugSplatMetaKeySessionID];
    if ([reportSessionIDString isKindOfClass:[NSString class]]) {
        reportSessionID = [[NSUUID alloc] initWithUUIDString:reportSessionIDString];
    }

    // Notify delegate (wrapped to prevent crashes), preferring the sessionID-aware variant
    @try {
        if ([self.delegate respondsToSelector:@selector(bugSplatWillSendCrashReport:sessionID:)]) {
            [self.delegate bugSplatWillSendCrashReport:self sessionID:reportSessionID];
        } else if ([self.delegate respondsToSelector:@selector(bugSplatWillSendCrashReport:)]) {
            [self.delegate bugSplatWillSendCrashReport:self];
        }
    } @catch (NSException *exception) {
        NSLog(@"BugSplat: Exception in bugSplatWillSendCrashReport delegate: %@ - %@", exception.name, exception.reason);
    }
    
    // Load attachments from disk for this crash
    NSArray<BugSplatAttachment *> *attachments = [self loadPersistedAttachmentsForCrashFilename:crashFilename];
    
    // Build upload metadata from the per-crash metadata ONLY
    // The metadata is bundled with this crash and contains all values from when the crash occurred
    // Do NOT fall back to current BugSplat values - this crash may be uploaded many launches later
    BugSplatCrashMetadata *uploadMetadata = [[BugSplatCrashMetadata alloc] init];
    
    // All values come from the per-crash metadata
    uploadMetadata.database = persistedMetadata[kBugSplatMetaKeyDatabase];
    uploadMetadata.applicationName = persistedMetadata[kBugSplatMetaKeyApplicationName];
    uploadMetadata.applicationVersion = persistedMetadata[kBugSplatMetaKeyApplicationVersion];
    uploadMetadata.userName = userName;
    uploadMetadata.userEmail = userEmail;
    uploadMetadata.userDescription = comments;
    uploadMetadata.crashTime = persistedMetadata[kBugSplatMetaKeyTimestamp];
    uploadMetadata.attributes = persistedMetadata[kBugSplatMetaKeyAttributes];
    uploadMetadata.applicationLog = persistedMetadata[kBugSplatMetaKeyApplicationLog];
    uploadMetadata.notes = persistedMetadata[kBugSplatMetaKeyNotes];
    uploadMetadata.applicationKey = persistedMetadata[kBugSplatMetaKeyAppKey];
    
    // Convert text report to data for upload
    NSData *textCrashData = [crashReportText dataUsingEncoding:NSUTF8StringEncoding];
    if (!textCrashData) {
        NSLog(@"BugSplat: Failed to encode crash report text");
        self.sendingInProgress = NO;
        return;
    }
    
    NSLog(@"BugSplat: Uploading crash report %@ (app: %@ %@, database: %@)...", 
          crashFilename, 
          uploadMetadata.applicationName, 
          uploadMetadata.applicationVersion, 
          uploadMetadata.database);
    
    // Upload (NSURLSession handles this on a background thread)
    // Use weak/strong self pattern to avoid retain cycles
    __weak typeof(self) weakSelf = self;
    [self.uploadService uploadCrashReport:textCrashData
                            crashFilename:@"crash.crashlog"
                              attachments:attachments
                                 metadata:uploadMetadata
                               completion:^(BOOL success, NSError *error, NSString *infoUrl, NSNumber *crashId) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        
        // Completion is called on main queue
        if (success) {
            NSLog(@"BugSplat: Crash report %@ uploaded successfully", crashFilename);
            
            // Only cleanup crash files after SUCCESSFUL upload
            strongSelf.attributes = nil;
            [strongSelf cleanupCrashReportWithFilename:crashFilename];
            
#if TARGET_OS_OSX
            // Open infoUrl in browser for interactive submissions on macOS
            if (isInteractive && infoUrl.length > 0) {
                NSURL *url = [NSURL URLWithString:infoUrl];
                if (url) {
                    NSLog(@"BugSplat: Opening crash report URL in browser: %@", infoUrl);
                    [[NSWorkspace sharedWorkspace] openURL:url];
                }
            }
#endif
            
            // Notify delegate, preferring the sessionID-aware variant
            @try {
                if ([strongSelf.delegate respondsToSelector:@selector(bugSplatDidFinishSendingCrashReport:sessionID:)]) {
                    [strongSelf.delegate bugSplatDidFinishSendingCrashReport:strongSelf sessionID:reportSessionID];
                } else if ([strongSelf.delegate respondsToSelector:@selector(bugSplatDidFinishSendingCrashReport:)]) {
                    [strongSelf.delegate bugSplatDidFinishSendingCrashReport:strongSelf];
                }
            } @catch (NSException *exception) {
                NSLog(@"BugSplat: Exception in bugSplatDidFinishSendingCrashReport delegate: %@ - %@", exception.name, exception.reason);
            }
            
            strongSelf.sendingInProgress = NO;
            
            // Process any remaining pending crash reports.
            // Wait 1 second between uploads to avoid throttling by the server.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [strongSelf processPendingCrashReports];
            });
            
        } else {
            // IMPORTANT: On failure, DO NOT delete crash files - they will be retried on next app launch
            NSLog(@"BugSplat: Failed to upload crash report %@: %@ (will retry on next launch)", crashFilename, error);
            
            // Notify delegate, preferring the sessionID-aware variant
            @try {
                if ([strongSelf.delegate respondsToSelector:@selector(bugSplat:didFailWithError:sessionID:)]) {
                    [strongSelf.delegate bugSplat:strongSelf didFailWithError:error sessionID:reportSessionID];
                } else if ([strongSelf.delegate respondsToSelector:@selector(bugSplat:didFailWithError:)]) {
                    [strongSelf.delegate bugSplat:strongSelf didFailWithError:error];
                }
            } @catch (NSException *exception) {
                NSLog(@"BugSplat: Exception in bugSplat:didFailWithError: delegate: %@ - %@", exception.name, exception.reason);
            }
            
            strongSelf.sendingInProgress = NO;
            
            // Note: We do NOT process remaining crash reports on failure
            // They will all be retried on next app launch when network may be available
        }
    }];
}

#pragma mark - User Feedback

- (void)postFeedback:(NSString *)group
         description:(NSString *)description
            userName:(NSString *)userName
           userEmail:(NSString *)userEmail
              appKey:(NSString *)appKey
         attachments:(NSArray<BugSplatAttachment *> *)attachments
          completion:(void (^)(NSError * _Nullable error))completion
{
    // Backward-compatible shim: delegate to the attributes/result variant and adapt
    // the result-carrying completion down to the historical error-only signature.
    [self postFeedback:group
           description:description
              userName:userName
             userEmail:userEmail
                appKey:appKey
            attributes:nil
           attachments:attachments
            completion:^(BugSplatFeedbackResult * _Nullable result, NSError * _Nullable error) {
        if (completion)
        {
            completion(error);
        }
    }];
}

- (void)postFeedback:(NSString *)group
         description:(NSString *)description
            userName:(NSString *)userName
           userEmail:(NSString *)userEmail
              appKey:(NSString *)appKey
          attributes:(NSDictionary<NSString *, NSString *> *)attributes
         attachments:(NSArray<BugSplatAttachment *> *)attachments
          completion:(void (^)(BugSplatFeedbackResult * _Nullable result, NSError * _Nullable error))completion
{
    BugSplatCrashMetadata *metadata = [[BugSplatCrashMetadata alloc] init];
    metadata.database = self.bugSplatDatabase;
    metadata.applicationName = self.resolvedApplicationName;
    metadata.applicationVersion = self.resolvedApplicationVersion;
    metadata.userName = userName ?: self.userName;
    metadata.userEmail = userEmail ?: self.userEmail;
    metadata.userDescription = description ?: @"";
    metadata.applicationKey = appKey ?: self.appKey;
    metadata.notes = self.notes;
    metadata.crashTypeId = @"36";
    metadata.attributes = attributes;

    [self.uploadService uploadFeedback:group description:description attachments:attachments metadata:metadata completion:completion];
}

#pragma mark - Non-Fatal Error Reporting

- (void)postException:(NSException *)exception
           completion:(void (^)(BugSplatReportResult * _Nullable, NSError * _Nullable))completion
{
    [self postException:exception attributes:nil attachments:nil completion:completion];
}

- (void)postException:(NSException *)exception
           attributes:(NSDictionary<NSString *, NSString *> *)attributes
          attachments:(NSArray<BugSplatAttachment *> *)attachments
           completion:(void (^)(BugSplatReportResult * _Nullable, NSError * _Nullable))completion
{
    if (!exception) {
        [self deliverNonFatalFailure:BugSplatNonFatalErrorCodeInvalidArgument
                             message:@"postException requires a non-nil exception"
                          completion:completion];
        return;
    }

    // Hand PLCrashReporter the real exception: if it was actually raised it carries
    // callStackReturnAddresses from the throw site, which lands in the report as the last
    // exception backtrace alongside the live thread stacks.
    [self postNonFatalReportWithException:exception
                                     name:exception.name
                                   reason:exception.reason
                       reservedAttributes:nil
                               attributes:attributes
                              attachments:attachments
                               completion:completion];
}

- (void)postError:(NSError *)error
       completion:(void (^)(BugSplatReportResult * _Nullable, NSError * _Nullable))completion
{
    [self postError:error attributes:nil attachments:nil completion:completion];
}

- (void)postError:(NSError *)error
       attributes:(NSDictionary<NSString *, NSString *> *)attributes
      attachments:(NSArray<BugSplatAttachment *> *)attachments
       completion:(void (^)(BugSplatReportResult * _Nullable, NSError * _Nullable))completion
{
    if (!error) {
        [self deliverNonFatalFailure:BugSplatNonFatalErrorCodeInvalidArgument
                             message:@"postError requires a non-nil error"
                          completion:completion];
        return;
    }

    // Group by domain, not by domain+code: the stack is what distinguishes one failure from
    // another, and folding the code into the name would split a single call site across as
    // many groups as it has failure codes. The code travels as a searchable attribute instead.
    // The domain attribute reuses `name` rather than error.domain so the two always agree.
    // An NSError with an empty domain would otherwise be filed under the name "NSError" while
    // carrying an empty domain attribute - a value that identifies nothing and that a search
    // for the name it was filed under would never match.
    NSString *name = error.domain.length > 0 ? error.domain : @"NSError";
    NSDictionary<NSString *, NSString *> *reserved = @{
        kBugSplatNonFatalAttrErrorDomain: name,
        kBugSplatNonFatalAttrErrorCode: [@(error.code) stringValue]
    };

    // A synthesized exception has no callStackReturnAddresses, so the report's stacks come
    // from the live thread snapshot - with the calling thread marked as the faulting one.
    NSException *exception = [NSException exceptionWithName:name
                                                     reason:error.localizedDescription
                                                   userInfo:nil];

    [self postNonFatalReportWithException:exception
                                     name:name
                                   reason:error.localizedDescription
                       reservedAttributes:reserved
                               attributes:attributes
                              attachments:attachments
                               completion:completion];
}

- (void)postExceptionWithName:(NSString *)name
                       reason:(NSString *)reason
                   attributes:(NSDictionary<NSString *, NSString *> *)attributes
                  attachments:(NSArray<BugSplatAttachment *> *)attachments
                   completion:(void (^)(BugSplatReportResult * _Nullable, NSError * _Nullable))completion
{
    if (name.length == 0) {
        [self deliverNonFatalFailure:BugSplatNonFatalErrorCodeInvalidArgument
                             message:@"postExceptionWithName requires a non-empty name"
                          completion:completion];
        return;
    }

    NSException *exception = [NSException exceptionWithName:name reason:reason userInfo:nil];

    [self postNonFatalReportWithException:exception
                                     name:name
                                   reason:reason
                       reservedAttributes:nil
                               attributes:attributes
                              attachments:attachments
                               completion:completion];
}

/**
 * Shared body of the non-fatal posting APIs, and the Apple counterpart to the Windows SDK's
 * BugSplat::CreateXmlReport: snapshot the process, upload, keep running.
 *
 * The snapshot is taken synchronously on the calling thread, which is the whole point - it is
 * the caller's stack that explains the caught error, and hopping queues first would replace it
 * with the stack of a worker. Only the upload is asynchronous.
 *
 * @param exception The exception PLCrashReporter records as the report's uncaught exception.
 * @param name Report name, used for the bugsplat-nonfatal-name attribute.
 * @param reason Detail for this occurrence; becomes the report description.
 * @param reservedAttributes SDK-derived attributes that outrank caller-supplied ones.
 * @param attributes Caller-supplied attributes for this report only.
 * @param attachments Files to include. The delegate is deliberately not consulted: it exists
 *        to gather state about a crash that already happened, and calling it here would fire
 *        it on an arbitrary thread on an ordinary code path.
 * @param completion Delivered on the main queue.
 */
- (void)postNonFatalReportWithException:(NSException *)exception
                                   name:(NSString *)name
                                 reason:(NSString *)reason
                     reservedAttributes:(NSDictionary<NSString *, NSString *> *)reservedAttributes
                             attributes:(NSDictionary<NSString *, NSString *> *)attributes
                            attachments:(NSArray<BugSplatAttachment *> *)attachments
                             completion:(void (^)(BugSplatReportResult * _Nullable, NSError * _Nullable))completion
{
    // The upload service is created by -start, so its absence is the reliable signal that the
    // caller has not started BugSplat yet (isStartInvoked is also NO while -start is midway
    // through processing pending crashes, when posting is in fact already fine).
    BugSplatUploadService *uploadService = self.uploadService;
    if (!uploadService) {
        [self deliverNonFatalFailure:BugSplatNonFatalErrorCodeNotStarted
                             message:@"BugSplat has not been started - call -start before posting a non-fatal report"
                          completion:completion];
        return;
    }

    id<BugSplatCrashReporterProtocol> crashReporter = self.crashReporterInternal;
    if (![crashReporter respondsToSelector:@selector(generateLiveReportWithException:error:)]) {
        [self deliverNonFatalFailure:BugSplatNonFatalErrorCodeCaptureFailed
                             message:@"The configured crash reporter cannot capture live reports"
                          completion:completion];
        return;
    }

    NSDate *capturedAt = [NSDate date];

    NSError *captureError = nil;
    NSData *liveReportData = nil;
    @try {
        liveReportData = [crashReporter generateLiveReportWithException:exception error:&captureError];
    } @catch (NSException *thrown) {
        NSLog(@"BugSplat: Exception generating non-fatal report: %@ - %@", thrown.name, thrown.reason);
        [self deliverNonFatalFailure:BugSplatNonFatalErrorCodeCaptureFailed
                             message:[NSString stringWithFormat:@"Exception capturing non-fatal report: %@", thrown.reason ?: thrown.name]
                          completion:completion];
        return;
    }

    if (liveReportData.length == 0) {
        NSLog(@"BugSplat: Failed to generate non-fatal report: %@", captureError);
        [self deliverNonFatalFailure:BugSplatNonFatalErrorCodeCaptureFailed
                             message:captureError.localizedDescription ?: @"Failed to capture a non-fatal report"
                          completion:completion];
        return;
    }

    NSString *reportText = nil;
    @try {
        NSError *parseError = nil;
        PLCrashReport *parsed = [[PLCrashReport alloc] initWithData:liveReportData error:&parseError];
        if (parsed) {
            reportText = [PLCrashReportTextFormatter stringValueForCrashReport:parsed
                                                                withTextFormat:PLCrashReportTextFormatiOS];
        } else {
            NSLog(@"BugSplat: Failed to parse non-fatal report: %@", parseError);
        }
    } @catch (NSException *thrown) {
        NSLog(@"BugSplat: Exception formatting non-fatal report: %@ - %@", thrown.name, thrown.reason);
    }

    NSData *reportData = [reportText dataUsingEncoding:NSUTF8StringEncoding];
    if (reportData.length == 0) {
        [self deliverNonFatalFailure:BugSplatNonFatalErrorCodeCaptureFailed
                             message:@"Failed to format the captured non-fatal report"
                          completion:completion];
        return;
    }

    // Session attributes first, then this call's attributes, then the SDK's own - so a caller
    // cannot overwrite bugsplat-nonfatal and hide the report from a dashboard filter.
    NSMutableDictionary<NSString *, NSString *> *mergedAttributes =
        self.attributes ? [self.attributes mutableCopy] : [NSMutableDictionary dictionary];
    [mergedAttributes addEntriesFromDictionary:attributes ?: @{}];
    [mergedAttributes addEntriesFromDictionary:reservedAttributes ?: @{}];
    mergedAttributes[kBugSplatNonFatalAttrMarker] = @"true";
    mergedAttributes[kBugSplatNonFatalAttrName] = name;
    mergedAttributes[kBugSplatNonFatalAttrCapturedAt] = BugSplatPersistedTimestampFromDate(capturedAt);

    BugSplatCrashMetadata *metadata = [[BugSplatCrashMetadata alloc] init];
    metadata.database = self.bugSplatDatabase;
    metadata.applicationName = self.resolvedApplicationName;
    metadata.applicationVersion = self.resolvedApplicationVersion;
    metadata.userName = self.userName;
    metadata.userEmail = self.userEmail;
    metadata.userDescription = reason;
    metadata.applicationKey = self.appKey;
    metadata.notes = self.notes;
    metadata.crashTime = BugSplatPersistedTimestampFromDate(capturedAt);
    metadata.attributes = mergedAttributes;
    // crashTypeId is deliberately left nil so the upload service stamps the platform's own
    // type (macOS/iOS) and the server symbolicates the report with the app's dSYMs.

    NSLog(@"BugSplat: Uploading non-fatal report '%@' (app: %@ %@, database: %@)...",
          name, metadata.applicationName, metadata.applicationVersion, metadata.database);

    [uploadService uploadCrashReport:reportData
                       crashFilename:@"crash.crashlog"
                         attachments:attachments
                            metadata:metadata
                          completion:^(BOOL success, NSError *error, NSString *infoUrl, NSNumber *crashId) {
        // Already delivered on the main queue by the upload service.
        if (!completion) {
            if (!success) {
                NSLog(@"BugSplat: Failed to upload non-fatal report '%@': %@", name, error);
            }
            return;
        }

        if (success) {
            completion([[BugSplatReportResult alloc] initWithCrashId:crashId infoUrl:infoUrl], nil);
        } else {
            NSLog(@"BugSplat: Failed to upload non-fatal report '%@': %@", name, error);
            completion(nil, error ?: [NSError errorWithDomain:kBugSplatNonFatalErrorDomain
                                                         code:BugSplatNonFatalErrorCodeCaptureFailed
                                                     userInfo:@{NSLocalizedDescriptionKey: @"Non-fatal report upload failed"}]);
        }
    }];
}

/// Reports a non-fatal posting failure that happened before any upload was attempted, on the
/// main queue so callers get the same delivery contract as a completed upload.
- (void)deliverNonFatalFailure:(BugSplatNonFatalErrorCode)code
                       message:(NSString *)message
                    completion:(void (^)(BugSplatReportResult * _Nullable, NSError * _Nullable))completion
{
    NSLog(@"BugSplat: %@", message);

    if (!completion) {
        return;
    }

    NSError *error = [NSError errorWithDomain:kBugSplatNonFatalErrorDomain
                                         code:code
                                     userInfo:@{NSLocalizedDescriptionKey: message}];
    dispatch_async(dispatch_get_main_queue(), ^{
        completion(nil, error);
    });
}

#pragma mark - Properties

- (NSBundle *)bundle
{
    if (self.bundleInternal && [self.bundleInternal isKindOfClass:[NSBundle class]]) {
        return (NSBundle *)self.bundleInternal;
    }
    return [NSBundle mainBundle];
}

- (id<BugSplatBundleProtocol>)bundleProtocol
{
    return self.bundleInternal ?: (id<BugSplatBundleProtocol>)[NSBundle mainBundle];
}

- (NSString *)bugSplatDatabase
{
    // Programmatic value takes precedence, then fall back to Info.plist
    if (_bugSplatDatabase) {
        return _bugSplatDatabase;
    }
    return (NSString *)[self.bundleProtocol objectForInfoDictionaryKey:kBugSplatDatabase];
}

- (void)setBugSplatDatabase:(NSString *)bugSplatDatabase
{
    _bugSplatDatabase = [bugSplatDatabase copy];
    [self updateCrashReporterCustomData];
}

- (NSString *)applicationName
{
    return _applicationName;
}

- (void)setApplicationName:(NSString *)applicationName
{
    _applicationName = [applicationName copy];
    [self updateCrashReporterCustomData];
}

- (NSString *)applicationVersion
{
    return _applicationVersion;
}

- (void)setApplicationVersion:(NSString *)applicationVersion
{
    _applicationVersion = [applicationVersion copy];
    [self updateCrashReporterCustomData];
}

- (NSString *)resolvedApplicationName
{
    if (_applicationName) {
        return _applicationName;
    }
    NSString *displayName = [self.bundleProtocol objectForInfoDictionaryKey:@"CFBundleDisplayName"];
    if (displayName) {
        return displayName;
    }
    NSString *bundleName = [self.bundleProtocol objectForInfoDictionaryKey:@"CFBundleName"];
    if (bundleName) {
        return bundleName;
    }
    return @"Unknown Application";
}

- (NSString *)resolvedApplicationVersion
{
    if (_applicationVersion) {
        return _applicationVersion;
    }
    NSString *shortVersion = [self.bundleProtocol objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    NSString *buildNumber = [self.bundleProtocol objectForInfoDictionaryKey:@"CFBundleVersion"];
    
    if (shortVersion && buildNumber) {
        return [NSString stringWithFormat:@"%@ (%@)", shortVersion, buildNumber];
    }
    if (shortVersion) {
        return shortVersion;
    }
    if (buildNumber) {
        return buildNumber;
    }
    return @"1.0";
}

- (NSString *)userName
{
    return [self.userDefaultsInternal stringForKey:kBugSplatUserDefaultsUserName];
}

- (void)setUserName:(NSString *)userName
{
    [self.userDefaultsInternal setObject:userName forKey:kBugSplatUserDefaultsUserName];
    [self updateCrashReporterCustomData];
}

- (NSString *)userEmail
{
    return [self.userDefaultsInternal stringForKey:kBugSplatUserDefaultsUserEmail];
}

- (void)setUserEmail:(NSString *)userEmail
{
    [self.userDefaultsInternal setObject:userEmail forKey:kBugSplatUserDefaultsUserEmail];
    [self updateCrashReporterCustomData];
}

// appKey and notes use synthesized ivars - setters call updateCrashReporterCustomData

- (void)setAppKey:(NSString *)appKey
{
    _appKey = [appKey copy];
    [self updateCrashReporterCustomData];
}

- (void)setNotes:(NSString *)notes
{
    _notes = [notes copy];
    [self updateCrashReporterCustomData];
}

#pragma mark - Attributes

- (BOOL)setValue:(nullable NSString *)value forAttribute:(NSString *)attribute
{
    if (!attribute || attribute.length == 0) {
        return NO;
    }
    
    if (self.attributes == nil && value == nil) {
        return NO;
    }
    
    NSMutableDictionary<NSString *, NSString *> *mutableAttributes;
    if (self.attributes) {
        mutableAttributes = [[NSMutableDictionary alloc] initWithDictionary:self.attributes];
    } else {
        mutableAttributes = [NSMutableDictionary dictionary];
    }

    NSLog(@"BugSplat [setValue:%@ forKey:%@]", value, attribute);

    if (value) {
        [mutableAttributes setValue:value forKey:attribute];
    } else {
        [mutableAttributes removeObjectForKey:attribute];
    }
    
    self.attributes = mutableAttributes;
    [self updateCrashReporterCustomData];
    
    return YES;
}

#pragma mark - PLCrashReporter Custom Data

/**
 * Update PLCrashReporter's customData with current BugSplat properties.
 * This data is saved WITH the crash report when a crash occurs.
 * When we process the crash, we extract this data to get the crash-time properties.
 *
 * Call this method:
 * - In start(), before enabling the crash reporter
 * - Whenever a property changes that should be associated with crashes
 */
- (void)updateCrashReporterCustomData
{
    NSMutableDictionary *crashMetadata = [NSMutableDictionary dictionary];
    
    // Required properties (always have values - Info.plist or fallbacks)
    crashMetadata[kBugSplatMetaKeyDatabase] = self.bugSplatDatabase;
    crashMetadata[kBugSplatMetaKeyApplicationName] = self.resolvedApplicationName;
    crashMetadata[kBugSplatMetaKeyApplicationVersion] = self.resolvedApplicationVersion;
    
    // Optional properties
    if (self.userName) crashMetadata[kBugSplatMetaKeyUserName] = self.userName;
    if (self.userEmail) crashMetadata[kBugSplatMetaKeyUserEmail] = self.userEmail;
    if (self.appKey) crashMetadata[kBugSplatMetaKeyAppKey] = self.appKey;
    if (self.notes) crashMetadata[kBugSplatMetaKeyNotes] = self.notes;
    
    // Attributes
    if (self.attributes) crashMetadata[kBugSplatMetaKeyAttributes] = self.attributes;

    // Session ID - identifies this session so a crash captured during it can be
    // associated with session-scoped data (e.g. per-session log files) at next launch
    crashMetadata[kBugSplatMetaKeySessionID] = self.sessionID.UUIDString;

    // Serialize and set on PLCrashReporter
    NSError *error = nil;
    NSData *customData = [NSKeyedArchiver archivedDataWithRootObject:crashMetadata
                                               requiringSecureCoding:NO
                                                               error:&error];
    if (customData && !error) {
        self.crashReporter.customData = customData;
        NSLog(@"BugSplat: Set crash-time metadata on PLCrashReporter - database: %@, app: %@ %@",
              crashMetadata[kBugSplatMetaKeyDatabase],
              crashMetadata[kBugSplatMetaKeyApplicationName],
              crashMetadata[kBugSplatMetaKeyApplicationVersion]);
    } else {
        NSLog(@"BugSplat: Failed to serialize crash metadata: %@", error);
    }
}

#pragma mark - Crash Report Persistence

/**
 * Mark a crash as submitted by the user and persist any comments/user info.
 * This ensures:
 * 1. User-entered comments survive failed uploads and app restarts
 * 2. The crash will be retried silently (no dialog) on future launches
 */
- (void)markCrashAsSubmittedWithComments:(NSString *)comments
                                userName:(NSString *)userName
                               userEmail:(NSString *)userEmail
                        forCrashFilename:(NSString *)crashFilename
{
    if (!crashFilename) {
        return;
    }
    
    NSString *crashesDir = [self crashesDirectoryPath];
    if (!crashesDir) {
        return;
    }
    
    NSString *metaFilePath = [[crashesDir stringByAppendingPathComponent:crashFilename] 
                              stringByAppendingPathExtension:kBugSplatMetaFileExtension];
    
    // Load existing metadata or create new dictionary
    NSMutableDictionary *metadata = nil;
    NSDictionary *existingMetadata = [NSDictionary dictionaryWithContentsOfFile:metaFilePath];
    if (existingMetadata) {
        metadata = [existingMetadata mutableCopy];
    } else {
        metadata = [NSMutableDictionary dictionary];
    }
    if (!metadata[kBugSplatMetaKeyBundleIdentifier]) {
        metadata[kBugSplatMetaKeyBundleIdentifier] = [self appStorageIdentifier];
    }

    // Mark as user-submitted so we retry silently on future launches
    metadata[kBugSplatMetaKeyUserSubmitted] = @YES;
    NSLog(@"BugSplat: Marked crash %@ as user-submitted", crashFilename);
    
    // Update with new values if provided
    if (comments.length > 0) {
        metadata[kBugSplatMetaKeyComments] = comments;
        NSLog(@"BugSplat: Persisted comments for crash %@", crashFilename);
    }
    if (userName.length > 0) {
        metadata[kBugSplatMetaKeyUserName] = userName;
    }
    if (userEmail.length > 0) {
        metadata[kBugSplatMetaKeyUserEmail] = userEmail;
    }
    
    // Write back to disk
    [metadata writeToFile:metaFilePath atomically:YES];
}

/**
 * Mark every pending crash report other than crashFilename as user-submitted.
 *
 * The dialog is shown once, for the newest report, and the user's approval covers
 * everything that is pending: older crashes, hang reports, and reports left over from
 * earlier launches. Stamping them all before the first upload starts means the chained
 * processPendingCrashReports pass sends them silently, and an interrupted batch
 * (offline, force-quit) retries them silently on the next launch instead of showing
 * another dialog.
 *
 * The name and email the user just entered are reused for the other reports (nil leaves
 * each report's persisted values alone). Comments are not, since they describe the
 * report the dialog was shown for.
 */
- (void)markAllPendingCrashesAsSubmittedWithUserName:(nullable NSString *)userName
                                           userEmail:(nullable NSString *)userEmail
                                      exceptFilename:(NSString *)crashFilename
{
    @try {
        for (NSString *pendingFilename in [self getPendingCrashFiles]) {
            if ([pendingFilename isEqualToString:crashFilename]) {
                continue;
            }
            [self markCrashAsSubmittedWithComments:nil
                                          userName:userName
                                         userEmail:userEmail
                                  forCrashFilename:pendingFilename];
        }
    } @catch (NSException *exception) {
        NSLog(@"BugSplat: Exception in markAllPendingCrashesAsSubmittedWithUserName: %@ - %@", exception.name, exception.reason);
    }
}

/**
 * The identifier that scopes this app's crashes directory and is recorded in each .meta file.
 *
 * The main bundle identifier, or for a process without one (a command-line tool with no
 * embedded Info.plist) the process name. That is the same fallback PLCrashReporter uses to
 * keep its own pending report per app, and unlike a pid or path it stays the same across
 * launches and moves of the executable.
 */
- (NSString *)appStorageIdentifier
{
    NSString *identifier = [self.bundleProtocol objectForInfoDictionaryKey:@"CFBundleIdentifier"];
    if (![identifier isKindOfClass:[NSString class]] || identifier.length == 0) {
        const char *progname = getprogname();
        identifier = progname ? [NSString stringWithUTF8String:progname] : nil;
    }
    if (identifier.length == 0) {
        identifier = @"Unknown";
    }
    // It becomes a path component, so it must not contain a separator
    return [identifier stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
}

/**
 * Application Support/BugSplat/<appStorageIdentifier>/Crashes. Does not create the directory.
 *
 * Non-sandboxed macOS apps share one Application Support folder, so the directory has to name
 * the app: a shared one let every app show and upload every other app's reports.
 */
- (NSString *)defaultCrashesDirectoryPath
{
    NSArray *paths = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES);
    NSString *bugSplatDir = [paths.firstObject stringByAppendingPathComponent:@"BugSplat"];
    return [[bugSplatDir stringByAppendingPathComponent:[self appStorageIdentifier]]
            stringByAppendingPathComponent:@"Crashes"];
}

/**
 * The shared Application Support/BugSplat/Crashes folder that earlier SDK versions wrote every
 * app's reports to, or nil when there is none to look at. Never created.
 */
- (nullable NSString *)legacyCrashesDirectoryPath
{
    if (self.legacyCrashesDirectoryPathOverride) {
        return self.legacyCrashesDirectoryPathOverride;
    }
    // A redirected crashes directory (tests) must not reach into the real Application Support
    if (self.crashesDirectoryPathOverride) {
        return nil;
    }
    NSArray *paths = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES);
    return [paths.firstObject stringByAppendingPathComponent:@"BugSplat/Crashes"];
}

/**
 * Move this app's reports out of the legacy shared folder into its own crashes directory.
 *
 * A legacy .meta records no bundle identifier, so a report is adopted only when its .meta names
 * this app's database and application name. Everything else - other apps' reports, .meta files
 * too sparse to attribute, orphaned .meta and .data files - is left exactly where it is for its
 * owner to collect, never moved or deleted.
 */
- (void)migrateLegacyCrashReports
{
    int lockFD = -1;
    @try {
        NSFileManager *fileManager = [NSFileManager defaultManager];
        NSString *legacyDir = [self legacyCrashesDirectoryPath];
        BOOL isDirectory = NO;
        if (!legacyDir || ![fileManager fileExistsAtPath:legacyDir isDirectory:&isDirectory] || !isDirectory) {
            return;
        }

        NSArray<NSString *> *files = [fileManager contentsOfDirectoryAtPath:legacyDir error:nil];
        if (files.count == 0) {
            return;
        }

        NSString *crashesDir = [self crashesDirectoryPath];
        if (!crashesDir || [crashesDir.stringByStandardizingPath isEqualToString:legacyDir.stringByStandardizingPath]) {
            return;
        }

        // Two launches of this app can migrate at once, and one would delete the attachment the other
        // had just moved, taking it for a leftover. Only one migrates at a time, and the second then
        // lists the legacy folder after the first has finished. Other apps never migrate these reports.
        lockFD = open([crashesDir stringByAppendingPathComponent:@".migration.lock"].fileSystemRepresentation,
                      O_CREAT | O_RDWR | O_CLOEXEC, 0644);
        if (lockFD < 0 || flock(lockFD, LOCK_EX) != 0) {
            NSLog(@"BugSplat: Could not lock the crashes directory for migration (errno %d), migrating next launch", errno);
            return;
        }
        files = [fileManager contentsOfDirectoryAtPath:legacyDir error:nil];

        NSString *database = self.bugSplatDatabase;
        NSString *applicationName = self.resolvedApplicationName;
        NSString *appIdentifier = [self appStorageIdentifier];
        NSString *crashExtension = [NSString stringWithFormat:@".%@", kBugSplatCrashFileExtension];

        for (NSString *filename in files) {
            if (![filename hasSuffix:crashExtension]) {
                continue;
            }

            NSString *baseName = [filename stringByDeletingPathExtension];
            NSString *metaFilename = [baseName stringByAppendingPathExtension:kBugSplatMetaFileExtension];
            NSDictionary *metadata = [NSDictionary dictionaryWithContentsOfFile:
                                      [legacyDir stringByAppendingPathComponent:metaFilename]];
            id reportDatabase = metadata[kBugSplatMetaKeyDatabase];
            id reportApplicationName = metadata[kBugSplatMetaKeyApplicationName];
            id reportOwner = metadata[kBugSplatMetaKeyBundleIdentifier];
            if (![reportDatabase isKindOfClass:[NSString class]] || ![reportDatabase isEqualToString:database] ||
                ![reportApplicationName isKindOfClass:[NSString class]] || ![reportApplicationName isEqualToString:applicationName] ||
                (reportOwner && ![reportOwner isEqual:appIdentifier])) {
                continue;
            }

            // Only a .crash makes a report pending, so it's the one name that can collide. A .meta or
            // .data without one is left from a migration that stopped part way, and is replaced.
            NSString *crashPath = [crashesDir stringByAppendingPathComponent:filename];
            if ([fileManager fileExistsAtPath:crashPath]) {
                NSLog(@"BugSplat: Not migrating legacy crash report %@, a report with that name already exists", baseName);
                continue;
            }

            // The stamped .meta and the attachments go first and the .crash last, so the report is
            // never pending without its metadata. If a step fails, the legacy .crash and .meta stay
            // put and the next launch starts this report over.
            NSMutableDictionary *ownedMetadata = [metadata mutableCopy];
            ownedMetadata[kBugSplatMetaKeyBundleIdentifier] = appIdentifier;
            if (![ownedMetadata writeToFile:[crashesDir stringByAppendingPathComponent:metaFilename] atomically:YES]) {
                NSLog(@"BugSplat: Failed to write metadata for legacy crash report %@", baseName);
                continue;
            }

            BOOL moved = YES;
            for (NSString *candidate in files) {
                if (!BugSplatIsAttachmentOfCrash(candidate, baseName)) {
                    continue;
                }
                NSString *destination = [crashesDir stringByAppendingPathComponent:candidate];
                [fileManager removeItemAtPath:destination error:nil];
                NSError *error = nil;
                if (![fileManager moveItemAtPath:[legacyDir stringByAppendingPathComponent:candidate] toPath:destination error:&error]) {
                    NSLog(@"BugSplat: Failed to migrate %@ from the legacy crashes directory: %@", candidate, error);
                    moved = NO;
                    break;
                }
            }
            NSError *error = nil;
            if (!moved || ![fileManager moveItemAtPath:[legacyDir stringByAppendingPathComponent:filename] toPath:crashPath error:&error]) {
                if (error) {
                    NSLog(@"BugSplat: Failed to migrate %@ from the legacy crashes directory: %@", filename, error);
                }
                continue;
            }

            [fileManager removeItemAtPath:[legacyDir stringByAppendingPathComponent:metaFilename] error:nil];
            NSLog(@"BugSplat: Migrated crash report %@ from the legacy shared crashes directory", baseName);
        }
    } @catch (NSException *exception) {
        NSLog(@"BugSplat: Exception in migrateLegacyCrashReports: %@ - %@", exception.name, exception.reason);
    } @finally {
        if (lockFD >= 0) {
            close(lockFD);
        }
    }
}

- (NSString *)crashesDirectoryPath
{
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSString *crashesDir = self.crashesDirectoryPathOverride ?: [self defaultCrashesDirectoryPath];

    if (![fileManager fileExistsAtPath:crashesDir]) {
        NSError *error = nil;
        [fileManager createDirectoryAtPath:crashesDir withIntermediateDirectories:YES attributes:nil error:&error];
        if (error) {
            NSLog(@"BugSplat: Failed to create crashes directory: %@", error);
            return nil;
        }
    }
    
    return crashesDir;
}

/**
 * Persist attachments to disk with a prefix that associates them with a specific crash.
 */
- (void)persistAttachments:(NSArray<BugSplatAttachment *> *)attachments forCrashFilename:(NSString *)crashFilename
{
    if (!attachments || attachments.count == 0 || !crashFilename) {
        return;
    }
    
    NSString *crashesDir = [self crashesDirectoryPath];
    if (!crashesDir) {
        return;
    }
    
    for (NSUInteger i = 0; i < attachments.count; i++) {
        @autoreleasepool {
            BugSplatAttachment *attachment = attachments[i];
            @try {
                if (!attachment) {
                    continue;
                }
                
                // Use crash filename as prefix so attachments are associated with their crash
                NSString *filename = [NSString stringWithFormat:@"%@-%lu.%@", 
                                      crashFilename,
                                      (unsigned long)i,
                                      kBugSplatAttachmentFileExtension];
                NSString *filePath = [crashesDir stringByAppendingPathComponent:filename];
                
                NSError *error = nil;
                NSData *archiveData = [NSKeyedArchiver archivedDataWithRootObject:attachment 
                                                            requiringSecureCoding:YES 
                                                                            error:&error];
                if (archiveData && !error) {
                    [archiveData writeToFile:filePath atomically:YES];
                    NSLog(@"BugSplat: Persisted attachment to %@", filename);
                } else {
                    NSLog(@"BugSplat: Failed to archive attachment: %@", error);
                }
            } @catch (NSException *exception) {
                NSLog(@"BugSplat: Exception persisting attachment: %@ - %@", exception.name, exception.reason);
            }
        }
    }
}

/**
 * Load persisted attachments for a specific crash.
 */
- (NSArray<BugSplatAttachment *> *)loadPersistedAttachmentsForCrashFilename:(NSString *)crashFilename
{
    if (!crashFilename) {
        return @[];
    }
    
    NSString *crashesDir = [self crashesDirectoryPath];
    if (!crashesDir) {
        return @[];
    }
    
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSError *error = nil;
    NSArray *files = nil;
    
    @try {
        files = [fileManager contentsOfDirectoryAtPath:crashesDir error:&error];
    } @catch (NSException *exception) {
        NSLog(@"BugSplat: Exception listing crashes directory: %@ - %@", exception.name, exception.reason);
        return @[];
    }
    
    if (error || !files) {
        return @[];
    }
    
    NSMutableArray<BugSplatAttachment *> *attachments = [NSMutableArray array];

    for (NSString *filename in files) {
        @autoreleasepool {
            @try {
                // Only load attachments that belong to this crash
                if (!BugSplatIsAttachmentOfCrash(filename, crashFilename)) {
                    continue;
                }
                
                NSString *filePath = [crashesDir stringByAppendingPathComponent:filename];
                NSData *data = [NSData dataWithContentsOfFile:filePath];
                if (!data) {
                    continue;
                }
                
                NSError *unarchiveError = nil;
                BugSplatAttachment *attachment = [NSKeyedUnarchiver unarchivedObjectOfClass:[BugSplatAttachment class]
                                                                                   fromData:data
                                                                                      error:&unarchiveError];
                if (attachment && !unarchiveError) {
                    [attachments addObject:attachment];
                    NSLog(@"BugSplat: Loaded persisted attachment from %@", filename);
                } else {
                    NSLog(@"BugSplat: Failed to unarchive attachment: %@", unarchiveError);
                }
            } @catch (NSException *exception) {
                NSLog(@"BugSplat: Exception loading persisted attachment %@: %@ - %@", filename, exception.name, exception.reason);
            }
        }
    }
    
    return attachments;
}

/**
 * Cleanup all files associated with a specific crash report.
 * This includes the .crash file, .meta file, and all .data attachment files.
 */
- (void)cleanupCrashReportWithFilename:(NSString *)crashFilename
{
    if (!crashFilename) {
        return;
    }
    
    @try {
        NSString *crashesDir = [self crashesDirectoryPath];
        if (!crashesDir) {
            return;
        }
        
        NSFileManager *fileManager = [NSFileManager defaultManager];
        NSError *error = nil;
        
        // Delete crash file
        NSString *crashFilePath = [[crashesDir stringByAppendingPathComponent:crashFilename] 
                                   stringByAppendingPathExtension:kBugSplatCrashFileExtension];
        if ([fileManager fileExistsAtPath:crashFilePath]) {
            [fileManager removeItemAtPath:crashFilePath error:&error];
            NSLog(@"BugSplat: Cleaned up crash file %@.%@", crashFilename, kBugSplatCrashFileExtension);
        }
        
        // Delete meta file
        NSString *metaFilePath = [[crashesDir stringByAppendingPathComponent:crashFilename] 
                                  stringByAppendingPathExtension:kBugSplatMetaFileExtension];
        if ([fileManager fileExistsAtPath:metaFilePath]) {
            [fileManager removeItemAtPath:metaFilePath error:nil];
            NSLog(@"BugSplat: Cleaned up meta file %@.%@", crashFilename, kBugSplatMetaFileExtension);
        }
        
        // Delete all attachment files for this crash
        NSArray *files = [fileManager contentsOfDirectoryAtPath:crashesDir error:nil];

        for (NSString *filename in files) {
            if (BugSplatIsAttachmentOfCrash(filename, crashFilename)) {
                NSString *filePath = [crashesDir stringByAppendingPathComponent:filename];
                [fileManager removeItemAtPath:filePath error:nil];
                NSLog(@"BugSplat: Cleaned up attachment file %@", filename);
            }
        }
        
        NSLog(@"BugSplat: Cleaned up crash report %@", crashFilename);
        
    } @catch (NSException *exception) {
        NSLog(@"BugSplat: Exception in cleanupCrashReportWithFilename: %@ - %@", exception.name, exception.reason);
    }
}

/**
 * Cleanup ALL pending crash reports.
 * Called when user cancels the crash report dialog - discards all pending crashes.
 */
- (void)cleanupAllPendingCrashReports
{
    @try {
        NSArray<NSString *> *pendingCrashFiles = [self getPendingCrashFiles];
        NSLog(@"BugSplat: Cleaning up all %lu pending crash report(s)", (unsigned long)pendingCrashFiles.count);
        
        NSUInteger skipped = 0;
        for (NSString *crashFilename in pendingCrashFiles) {
            // Declining a crash says nothing about a hang this session already recovered
            // from and may be uploading right now; deleting it would race that upload.
            if ([self isCurrentSessionHangReportWithFilename:crashFilename]) {
                skipped++;
                continue;
            }
            [self cleanupCrashReportWithFilename:crashFilename];
        }
        
        NSLog(@"BugSplat: All pending crash reports cleaned up (%lu in-session hang report(s) left in place)",
              (unsigned long)skipped);
        
    } @catch (NSException *exception) {
        NSLog(@"BugSplat: Exception in cleanupAllPendingCrashReports: %@ - %@", exception.name, exception.reason);
    }
}

@end

#pragma mark - Testing Category

@implementation BugSplat (Testing)

+ (instancetype)testInstanceWithCrashReporter:(id<BugSplatCrashReporterProtocol>)crashReporter
                                 crashStorage:(id<BugSplatCrashStorageProtocol>)crashStorage
                                 userDefaults:(id<BugSplatUserDefaultsProtocol>)userDefaults
                                       bundle:(id<BugSplatBundleProtocol>)bundle
{
    return [[BugSplat alloc] initForTestingWithCrashReporter:crashReporter
                                                crashStorage:crashStorage
                                                userDefaults:userDefaults
                                                      bundle:bundle];
}

- (void)setUploadServiceForTesting:(BugSplatUploadService *)uploadService
{
    self.uploadService = uploadService;
}

- (BOOL)isStartInvoked
{
    return _isStartInvoked;
}

- (BOOL)isSendingInProgress
{
    return self.sendingInProgress;
}

- (NSString *)currentCrashFilename
{
    return _currentCrashFilename;
}

- (id<BugSplatCrashReporterProtocol>)crashReporter
{
    return self.crashReporterInternal;
}

- (id<BugSplatCrashStorageProtocol>)crashStorage
{
    return self.crashStorageInternal;
}

- (void)setDebuggerAttachedOverride:(NSNumber *)value
{
    _debuggerAttachedOverride = value;
}

- (void)setupHangInfrastructureForTesting
{
    if (!self.hangQueue) {
        self.hangQueue = dispatch_queue_create("com.bugsplat.hang-handler.test", DISPATCH_QUEUE_SERIAL);
    }
    if (!self.launchId) {
        self.launchId = self.sessionID.UUIDString;
    }
    // XCTest invokes setUp on the main thread, so capturing here yields the same port
    // as the production path. Required by persistHangReportWithDuration:.
    if (_mainThreadMachPort == MACH_PORT_NULL) {
        _mainThreadMachPort = pthread_mach_thread_np(pthread_self());
    }
}

- (dispatch_queue_t)hangQueueForTesting
{
    return self.hangQueue;
}

- (NSUInteger)nonFatalHangReportCountForTesting
{
    return self.nonFatalHangReportCount;
}

- (void)setNonFatalHangReportCountForTesting:(NSUInteger)count
{
    self.nonFatalHangReportCount = count;
}

- (void)setLastNonFatalHangReportTimeForTesting:(CFAbsoluteTime)time
{
    self.lastNonFatalHangReportTime = time;
}

+ (NSUInteger)maxNonFatalHangReportsPerSessionForTesting
{
    return kBugSplatMaxNonFatalHangReportsPerSession;
}

+ (NSTimeInterval)minNonFatalHangReportIntervalForTesting
{
    return kBugSplatMinNonFatalHangReportIntervalSeconds;
}

- (BugSplatHangTracker *)hangTrackerForTesting
{
    return self.hangTracker;
}

@end
