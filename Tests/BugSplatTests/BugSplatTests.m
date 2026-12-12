//
//  BugSplatTests.m
//  BugSplatTests
//
//  Tests for the main BugSplat class core logic.
//
//  Copyright © BugSplat, LLC. All rights reserved.
//

#import <TargetConditionals.h>
#import <XCTest/XCTest.h>

#import <BugSplat/BugSplat.h>

#import "BugSplat+Testing.h"
#import "BugSplatTestSupport.h"
#import "BugSplatUtilities.h"
#import "BugSplatTestCrashDirectory.h"
#import "MockCrashReporter.h"
#import "MockCrashStorage.h"
#import "MockUserDefaults.h"
#import "MockBundle.h"
#import "MockURLSession.h"
#import "BugSplatUploadService.h"

/// Records what -postFeedback: hands to the upload service, without uploading anything.
@interface BugSplatTestsFeedbackRecorder : BugSplatUploadService

@property (nonatomic, copy, nullable) NSString *group;
@property (nonatomic, copy, nullable) NSString *feedbackDescription;
@property (nonatomic, copy, nullable) NSArray<BugSplatAttachment *> *attachments;
@property (nonatomic, strong, nullable) BugSplatCrashMetadata *metadata;

@end

@implementation BugSplatTestsFeedbackRecorder

- (void)uploadFeedback:(NSString *)group
           description:(NSString *)description
           attachments:(NSArray<BugSplatAttachment *> *)attachments
              metadata:(BugSplatCrashMetadata *)metadata
            completion:(BugSplatFeedbackUploadCompletion)completion
{
    self.group = group;
    self.feedbackDescription = description;
    self.attachments = attachments;
    self.metadata = metadata;
    if (completion) {
        completion([[BugSplatFeedbackResult alloc] initWithCrashId:@42 infoUrl:nil], nil);
    }
}

@end

@interface BugSplatTests : XCTestCase

@property (nonatomic, strong) BugSplat *bugSplat;
@property (nonatomic, strong) MockCrashReporter *mockCrashReporter;
@property (nonatomic, strong) MockCrashStorage *mockCrashStorage;
@property (nonatomic, strong) MockUserDefaults *mockUserDefaults;
@property (nonatomic, strong) MockBundle *mockBundle;
@property (nonatomic, copy) NSString *isolatedCrashesDirectory;

@end

@implementation BugSplatTests

- (void)setUp
{
    [super setUp];
    
    self.mockCrashReporter = [[MockCrashReporter alloc] init];
    self.mockCrashStorage = [[MockCrashStorage alloc] init];
    self.mockUserDefaults = [[MockUserDefaults alloc] init];
    self.mockBundle = [[MockBundle alloc] init];
    
    // Set default Info.plist values
    [self.mockBundle setObject:@"TestApp" forInfoDictionaryKey:@"CFBundleName"];
    [self.mockBundle setObject:@"1.0.0" forInfoDictionaryKey:@"CFBundleShortVersionString"];
    [self.mockBundle setObject:@"testdb" forInfoDictionaryKey:@"BugSplatDatabase"];
    
    self.bugSplat = [BugSplat testInstanceWithCrashReporter:self.mockCrashReporter
                                               crashStorage:self.mockCrashStorage
                                               userDefaults:self.mockUserDefaults
                                                     bundle:self.mockBundle];

    self.isolatedCrashesDirectory = BugSplatTestsMakeIsolatedCrashesDirectory();
    [self.bugSplat setCrashesDirectoryPathOverride:self.isolatedCrashesDirectory];
}

- (void)tearDown
{
    // The whole directory belongs to this test, so removing it takes every planted report
    // with it - no per-file bookkeeping needed.
    [[NSFileManager defaultManager] removeItemAtPath:self.isolatedCrashesDirectory error:nil];
    self.isolatedCrashesDirectory = nil;

    [self.mockCrashReporter reset];
    [self.mockCrashStorage reset];
    [self.mockUserDefaults reset];
    self.bugSplat = nil;
    
    [super tearDown];
}

#pragma mark - Initialization Tests

- (void)testShared_ReturnsSameInstance
{
    BugSplat *instance1 = [BugSplat shared];
    BugSplat *instance2 = [BugSplat shared];
    
    XCTAssertEqual(instance1, instance2);
    XCTAssertNotNil(instance1);
}

- (void)testTestInstance_IsSeparateFromShared
{
    BugSplat *testInstance = [BugSplat testInstanceWithCrashReporter:self.mockCrashReporter
                                                        crashStorage:self.mockCrashStorage
                                                        userDefaults:self.mockUserDefaults
                                                              bundle:self.mockBundle];
    
    XCTAssertNotEqual(testInstance, [BugSplat shared]);
}

#pragma mark - Database Property Tests

- (void)testBugSplatDatabase_ReturnsInfoPlistValue
{
    [self.mockBundle setObject:@"mydb" forInfoDictionaryKey:@"BugSplatDatabase"];
    
    BugSplat *instance = [BugSplat testInstanceWithCrashReporter:self.mockCrashReporter
                                                    crashStorage:self.mockCrashStorage
                                                    userDefaults:self.mockUserDefaults
                                                          bundle:self.mockBundle];
    
    XCTAssertEqualObjects(instance.bugSplatDatabase, @"mydb");
}

- (void)testBugSplatDatabase_ProgrammaticValueOverridesInfoPlist
{
    [self.mockBundle setObject:@"plist-db" forInfoDictionaryKey:@"BugSplatDatabase"];
    
    BugSplat *instance = [BugSplat testInstanceWithCrashReporter:self.mockCrashReporter
                                                    crashStorage:self.mockCrashStorage
                                                    userDefaults:self.mockUserDefaults
                                                          bundle:self.mockBundle];
    
    instance.bugSplatDatabase = @"programmatic-db";
    
    XCTAssertEqualObjects(instance.bugSplatDatabase, @"programmatic-db");
}

- (void)testBugSplatDatabase_ReturnsNilWhenNotSet
{
    [self.mockBundle setObject:nil forInfoDictionaryKey:@"BugSplatDatabase"];
    
    BugSplat *instance = [BugSplat testInstanceWithCrashReporter:self.mockCrashReporter
                                                    crashStorage:self.mockCrashStorage
                                                    userDefaults:self.mockUserDefaults
                                                          bundle:self.mockBundle];
    
    XCTAssertNil(instance.bugSplatDatabase);
}

#pragma mark - Application Name Tests

- (void)testResolvedApplicationName_ReturnsProgrammaticValue
{
    self.bugSplat.applicationName = @"CustomAppName";
    
    XCTAssertEqualObjects([self.bugSplat resolvedApplicationName], @"CustomAppName");
}

- (void)testResolvedApplicationName_ReturnsDisplayNameFromInfoPlist
{
    [self.mockBundle setObject:@"Display Name" forInfoDictionaryKey:@"CFBundleDisplayName"];
    [self.mockBundle setObject:@"Bundle Name" forInfoDictionaryKey:@"CFBundleName"];
    
    BugSplat *instance = [BugSplat testInstanceWithCrashReporter:self.mockCrashReporter
                                                    crashStorage:self.mockCrashStorage
                                                    userDefaults:self.mockUserDefaults
                                                          bundle:self.mockBundle];
    
    XCTAssertEqualObjects([instance resolvedApplicationName], @"Display Name");
}

- (void)testResolvedApplicationName_FallsBackToBundleName
{
    [self.mockBundle setObject:nil forInfoDictionaryKey:@"CFBundleDisplayName"];
    [self.mockBundle setObject:@"Bundle Name" forInfoDictionaryKey:@"CFBundleName"];
    
    BugSplat *instance = [BugSplat testInstanceWithCrashReporter:self.mockCrashReporter
                                                    crashStorage:self.mockCrashStorage
                                                    userDefaults:self.mockUserDefaults
                                                          bundle:self.mockBundle];
    
    XCTAssertEqualObjects([instance resolvedApplicationName], @"Bundle Name");
}

- (void)testResolvedApplicationName_FallsBackToUnknown
{
    [self.mockBundle setObject:nil forInfoDictionaryKey:@"CFBundleDisplayName"];
    [self.mockBundle setObject:nil forInfoDictionaryKey:@"CFBundleName"];
    
    BugSplat *instance = [BugSplat testInstanceWithCrashReporter:self.mockCrashReporter
                                                    crashStorage:self.mockCrashStorage
                                                    userDefaults:self.mockUserDefaults
                                                          bundle:self.mockBundle];
    
    XCTAssertEqualObjects([instance resolvedApplicationName], @"Unknown Application");
}

#pragma mark - Application Version Tests

- (void)testResolvedApplicationVersion_ReturnsProgrammaticValue
{
    self.bugSplat.applicationVersion = @"2.0.0";
    
    XCTAssertEqualObjects([self.bugSplat resolvedApplicationVersion], @"2.0.0");
}

- (void)testResolvedApplicationVersion_ReturnsInfoPlistValue
{
    [self.mockBundle setObject:@"3.0.0" forInfoDictionaryKey:@"CFBundleShortVersionString"];
    
    BugSplat *instance = [BugSplat testInstanceWithCrashReporter:self.mockCrashReporter
                                                    crashStorage:self.mockCrashStorage
                                                    userDefaults:self.mockUserDefaults
                                                          bundle:self.mockBundle];
    
    XCTAssertEqualObjects([instance resolvedApplicationVersion], @"3.0.0");
}

- (void)testResolvedApplicationVersion_CombinesVersionAndBuildNumber
{
    [self.mockBundle setObject:@"2.5.0" forInfoDictionaryKey:@"CFBundleShortVersionString"];
    [self.mockBundle setObject:@"42" forInfoDictionaryKey:@"CFBundleVersion"];
    
    BugSplat *instance = [BugSplat testInstanceWithCrashReporter:self.mockCrashReporter
                                                    crashStorage:self.mockCrashStorage
                                                    userDefaults:self.mockUserDefaults
                                                          bundle:self.mockBundle];
    
    XCTAssertEqualObjects([instance resolvedApplicationVersion], @"2.5.0 (42)");
}

- (void)testResolvedApplicationVersion_FallsBackTo1_0
{
    [self.mockBundle setObject:nil forInfoDictionaryKey:@"CFBundleShortVersionString"];
    
    BugSplat *instance = [BugSplat testInstanceWithCrashReporter:self.mockCrashReporter
                                                    crashStorage:self.mockCrashStorage
                                                    userDefaults:self.mockUserDefaults
                                                          bundle:self.mockBundle];
    
    XCTAssertEqualObjects([instance resolvedApplicationVersion], @"1.0");
}

#pragma mark - User Details Tests

- (void)testUserName_PersistedInUserDefaults
{
    self.bugSplat.userName = @"Test User";
    
    XCTAssertEqualObjects([self.mockUserDefaults stringForKey:@"com.bugsplat.userName"], @"Test User");
}

- (void)testUserName_RetrievedFromUserDefaults
{
    [self.mockUserDefaults setObject:@"Stored User" forKey:@"com.bugsplat.userName"];
    
    XCTAssertEqualObjects(self.bugSplat.userName, @"Stored User");
}

- (void)testUserEmail_PersistedInUserDefaults
{
    self.bugSplat.userEmail = @"test@example.com";
    
    XCTAssertEqualObjects([self.mockUserDefaults stringForKey:@"com.bugsplat.userEmail"], @"test@example.com");
}

- (void)testUserEmail_RetrievedFromUserDefaults
{
    [self.mockUserDefaults setObject:@"stored@example.com" forKey:@"com.bugsplat.userEmail"];
    
    XCTAssertEqualObjects(self.bugSplat.userEmail, @"stored@example.com");
}

#pragma mark - Attribute Tests

- (void)testSetValue_ForAttribute_AddsAttribute
{
    BOOL result = [self.bugSplat setValue:@"value1" forAttribute:@"attr1"];
    
    XCTAssertTrue(result);
}

- (void)testSetValue_ForAttribute_ReturnsNOForEmptyAttribute
{
    BOOL result = [self.bugSplat setValue:@"value" forAttribute:@""];
    
    XCTAssertFalse(result);
}

- (void)testSetValue_ForAttribute_ReturnsNOForNilAttribute
{
    BOOL result = [self.bugSplat setValue:@"value" forAttribute:nil];
    
    XCTAssertFalse(result);
}

- (void)testSetValue_ForAttribute_RemovesAttributeWithNilValue
{
    [self.bugSplat setValue:@"value1" forAttribute:@"attr1"];
    BOOL result = [self.bugSplat setValue:nil forAttribute:@"attr1"];
    
    XCTAssertTrue(result);
}

- (void)testSetValue_ForAttribute_ReturnsNOWhenRemovingNonexistentAttribute
{
    BOOL result = [self.bugSplat setValue:nil forAttribute:@"nonexistent"];
    
    XCTAssertFalse(result);
}

#pragma mark - Should Send Silently Tests

- (void)testShouldSendCrashSilently_TrueWhenAutoSubmitEnabled
{
    self.bugSplat.autoSubmitCrashReport = YES;
    
    BOOL result = [self.bugSplat shouldSendCrashSilently:@{}];
    
    XCTAssertTrue(result);
}

- (void)testShouldSendCrashSilently_TrueWhenUserSubmitted
{
    self.bugSplat.autoSubmitCrashReport = NO;
    NSDictionary *metadata = @{@"userSubmitted": @YES};
    
    BOOL result = [self.bugSplat shouldSendCrashSilently:metadata];
    
    XCTAssertTrue(result);
}

- (void)testShouldSendCrashSilently_FalseWhenAutoSubmitDisabledAndNotUserSubmitted
{
    self.bugSplat.autoSubmitCrashReport = NO;
    NSDictionary *metadata = @{};
    
    BOOL result = [self.bugSplat shouldSendCrashSilently:metadata];
    
    XCTAssertFalse(result);
}

#if TARGET_OS_OSX

#pragma mark - Expiration Tests

- (void)testShouldSendCrashSilently_RecentReportIsNotExpired
{
    self.bugSplat.autoSubmitCrashReport = NO;
    self.bugSplat.expirationTimeInterval = 60 * 60;

    NSDictionary *metadata = @{ @"timestamp": BugSplatPersistedTimestampFromDate([NSDate date]) };

    XCTAssertFalse([self.bugSplat shouldSendCrashSilently:metadata],
                   @"A report written just now must not count as expired");
}

- (void)testShouldSendCrashSilently_OldReportIsExpired
{
    self.bugSplat.autoSubmitCrashReport = NO;
    self.bugSplat.expirationTimeInterval = 60 * 60;

    NSDate *twoHoursAgo = [NSDate dateWithTimeIntervalSinceNow:-(2 * 60 * 60)];
    NSDictionary *metadata = @{ @"timestamp": BugSplatPersistedTimestampFromDate(twoHoursAgo) };

    XCTAssertTrue([self.bugSplat shouldSendCrashSilently:metadata],
                  @"A report older than expirationTimeInterval must still expire");
}

- (void)testShouldSendCrashSilently_ExpirationIgnoredWhenNotConfigured
{
    self.bugSplat.autoSubmitCrashReport = NO;
    NSDate *longAgo = [NSDate dateWithTimeIntervalSinceNow:-(365 * 24 * 60 * 60)];
    NSDictionary *metadata = @{ @"timestamp": BugSplatPersistedTimestampFromDate(longAgo) };

    XCTAssertFalse([self.bugSplat shouldSendCrashSilently:metadata],
                   @"Without expirationTimeInterval set, age must not matter");
}

- (void)testShouldSendCrashSilently_UnreadableTimestampIsNotTreatedAsExpired
{
    self.bugSplat.autoSubmitCrashReport = NO;
    self.bugSplat.expirationTimeInterval = 60 * 60;

    for (id value in @[ @"not a date", @0, [NSNull null], @[] ]) {
        XCTAssertFalse([self.bugSplat shouldSendCrashSilently:@{ @"timestamp": value }],
                       @"timestamp %@ should skip the expiration check, not expire the report", value);
    }
}

#endif

#if !TARGET_OS_OSX
- (void)testShouldSendCrashSilently_iOS_TrueWhenAlwaysSendEnabled
{
    self.bugSplat.autoSubmitCrashReport = NO;
    [self.mockUserDefaults setBool:YES forKey:@"com.bugsplat.alwaysSend"];
    
    BOOL result = [self.bugSplat shouldSendCrashSilently:@{}];
    
    XCTAssertTrue(result);
}
#endif

#pragma mark - Stacked Crash Report Tests

/// Plant a crash + meta pair in the real crashes directory as if persisted at an earlier launch.
- (void)plantPendingReportNamed:(NSString *)filename metadata:(NSDictionary *)metadata
{
    NSString *dir = [self.bugSplat crashesDirectoryPath];
    // Nil when the directory could not be created. Without this the nil path turns into a
    // writeToFile failure three lines down, which says nothing about the actual cause.
    XCTAssertNotNil(dir);
    if (dir == nil) { return; }

    NSString *crashPath = [[dir stringByAppendingPathComponent:filename] stringByAppendingPathExtension:@"crash"];
    NSString *metaPath = [[dir stringByAppendingPathComponent:filename] stringByAppendingPathExtension:@"meta"];
    XCTAssertTrue([[@"test crash report" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:crashPath atomically:YES]);
    XCTAssertTrue([metadata writeToFile:metaPath atomically:YES]);
}

- (NSDictionary *)metadataForPlantedReportNamed:(NSString *)filename
{
    NSString *dir = [self.bugSplat crashesDirectoryPath];
    XCTAssertNotNil(dir);
    if (dir == nil) { return nil; }

    NSString *metaPath = [[dir stringByAppendingPathComponent:filename] stringByAppendingPathExtension:@"meta"];
    return [NSDictionary dictionaryWithContentsOfFile:metaPath];
}

- (void)removePlantedReportsNamed:(NSArray<NSString *> *)filenames
{
    NSString *dir = [self.bugSplat crashesDirectoryPath];
    XCTAssertNotNil(dir);
    if (dir == nil) { return; }

    for (NSString *filename in filenames) {
        for (NSString *ext in @[@"crash", @"meta"]) {
            NSString *path = [[dir stringByAppendingPathComponent:filename] stringByAppendingPathExtension:ext];
            [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        }
    }
}

- (void)testMarkAllPendingCrashesAsSubmitted_MarksEveryOtherPendingReport
{
    // Two older reports (a crash and a hang) plus the newest crash the dialog would be
    // shown for. Names sort after any timestamp-based leftovers in the directory.
    NSString *olderCrash = @"99999999801";
    NSString *olderHang = @"99999999802-hang";
    NSString *newestCrash = @"99999999803";
    NSArray<NSString *> *all = @[olderCrash, olderHang, newestCrash];
    [self removePlantedReportsNamed:all];
    NSDictionary *baseMetadata = @{ @"database": @"testdb", @"applicationName": @"TestApp", @"applicationVersion": @"1.0.0" };
    for (NSString *filename in all) {
        [self plantPendingReportNamed:filename metadata:baseMetadata];
    }
    self.bugSplat.autoSubmitCrashReport = NO;

    [self.bugSplat markAllPendingCrashesAsSubmittedWithUserName:@"Jane Doe"
                                                      userEmail:@"jane@example.com"
                                                 exceptFilename:newestCrash];

    for (NSString *filename in @[olderCrash, olderHang]) {
        NSDictionary *metadata = [self metadataForPlantedReportNamed:filename];
        XCTAssertTrue([metadata[@"userSubmitted"] boolValue], @"%@ should be marked user-submitted", filename);
        XCTAssertEqualObjects(metadata[@"userName"], @"Jane Doe", @"%@ should reuse the entered name", filename);
        XCTAssertEqualObjects(metadata[@"userEmail"], @"jane@example.com", @"%@ should reuse the entered email", filename);
        XCTAssertNil(metadata[@"comments"], @"comments belong only to the report the dialog described");
        XCTAssertTrue([self.bugSplat shouldSendCrashSilently:metadata],
                      @"%@ should now be sent silently instead of getting its own dialog", filename);
    }

    NSDictionary *newestMetadata = [self metadataForPlantedReportNamed:newestCrash];
    XCTAssertNil(newestMetadata[@"userSubmitted"],
                 @"the excepted report is left for the submit path, which marks it together with the user's comments");
    XCTAssertNil(newestMetadata[@"userName"]);

    [self removePlantedReportsNamed:all];
}

- (void)testMarkAllPendingCrashesAsSubmitted_NilUserDetailsKeepPersistedValues
{
    // The iOS alert collects no name or email; each report must keep what it captured at crash time.
    NSString *older = @"99999999811";
    NSString *newest = @"99999999812";
    [self removePlantedReportsNamed:@[older, newest]];
    [self plantPendingReportNamed:older metadata:@{ @"userName": @"Persisted Name", @"userEmail": @"persisted@example.com" }];
    [self plantPendingReportNamed:newest metadata:@{}];

    [self.bugSplat markAllPendingCrashesAsSubmittedWithUserName:nil userEmail:nil exceptFilename:newest];

    NSDictionary *metadata = [self metadataForPlantedReportNamed:older];
    XCTAssertTrue([metadata[@"userSubmitted"] boolValue]);
    XCTAssertEqualObjects(metadata[@"userName"], @"Persisted Name");
    XCTAssertEqualObjects(metadata[@"userEmail"], @"persisted@example.com");

    [self removePlantedReportsNamed:@[older, newest]];
}

#pragma mark - App Key and Notes Tests

- (void)testAppKey_SetAndRetrieve
{
    self.bugSplat.appKey = @"license-key-123";
    
    XCTAssertEqualObjects(self.bugSplat.appKey, @"license-key-123");
}

- (void)testNotes_SetAndRetrieve
{
    self.bugSplat.notes = @"Debug build, feature X enabled";
    
    XCTAssertEqualObjects(self.bugSplat.notes, @"Debug build, feature X enabled");
}

#pragma mark - Auto Submit Tests

- (void)testAutoSubmitCrashReport_DefaultValue
{
    BugSplat *instance = [BugSplat testInstanceWithCrashReporter:self.mockCrashReporter
                                                    crashStorage:self.mockCrashStorage
                                                    userDefaults:self.mockUserDefaults
                                                          bundle:self.mockBundle];
    
#if TARGET_OS_OSX
    XCTAssertFalse(instance.autoSubmitCrashReport);
#else
    XCTAssertTrue(instance.autoSubmitCrashReport);
#endif
}

- (void)testAutoSubmitCrashReport_CanBeChanged
{
    self.bugSplat.autoSubmitCrashReport = !self.bugSplat.autoSubmitCrashReport;
    
    // Just verify it can be set without crashing
    XCTAssertTrue(YES);
}

#if TARGET_OS_OSX
#pragma mark - macOS Specific Tests

- (void)testAskUserDetails_DefaultValue
{
    XCTAssertTrue(self.bugSplat.askUserDetails);
}

- (void)testExpirationTimeInterval_DefaultValue
{
    XCTAssertEqual(self.bugSplat.expirationTimeInterval, -1);
}

- (void)testPresentModally_DefaultValue
{
    XCTAssertFalse(self.bugSplat.presentModally);
}

- (void)testPersistUserDetails_DefaultValue
{
    XCTAssertFalse(self.bugSplat.persistUserDetails);
}

#endif

#pragma mark - Delegate Tests

- (void)testDelegate_CanBeSet
{
    // Just verify delegate can be set without crashing
    self.bugSplat.delegate = nil;
    XCTAssertNil(self.bugSplat.delegate);
}

#pragma mark - Debugger Detection Tests

- (void)testStart_SkipsCrashReporterWhenDebuggerAttached
{
    [self.bugSplat setDebuggerAttachedOverride:@YES];
    [self.bugSplat start];

    XCTAssertTrue([self.bugSplat isStartInvoked]);
    XCTAssertFalse(self.mockCrashReporter.wasEnabled);
}

- (void)testStart_EnablesCrashReporterWhenNoDebugger
{
    [self.bugSplat setDebuggerAttachedOverride:@NO];
    [self.bugSplat start];

    XCTAssertTrue([self.bugSplat isStartInvoked]);
    XCTAssertTrue(self.mockCrashReporter.wasEnabled);
}

- (void)testStart_ProcessesPendingCrashesEvenWithDebugger
{
    // Set up a pending crash report
    NSData *fakeCrashData = [@"fake crash" dataUsingEncoding:NSUTF8StringEncoding];
    self.mockCrashReporter.hasPendingReport = YES;
    self.mockCrashReporter.pendingCrashReportData = fakeCrashData;

    [self.bugSplat setDebuggerAttachedOverride:@YES];
    [self.bugSplat start];

    // Pending report should still be purged (processed) even with debugger attached
    XCTAssertTrue(self.mockCrashReporter.wasPurged);
    XCTAssertFalse(self.mockCrashReporter.wasEnabled);
}

#pragma mark - Signal Handler Type Tests

// PLCrashReporterSignalHandlerType values, read through KVC from the reporter's private
// configuration because the tests do not see the PLCrashReporter headers.
static const NSUInteger kSignalHandlerTypeBSD = 0;
#if !TARGET_OS_TV
static const NSUInteger kSignalHandlerTypeMach = 1;
#endif

static NSUInteger BugSplatTestsSignalHandlerType(BugSplat *bugSplat)
{
    return [[(NSObject *)[bugSplat crashReporter] valueForKeyPath:@"config.signalHandlerType"] unsignedIntegerValue];
}

#if !TARGET_OS_TV
- (void)testUseBSDSignalHandlers_DefaultsToMach
{
    BugSplat *bugSplat = [[BugSplat alloc] init];

    XCTAssertFalse(bugSplat.useBSDSignalHandlers);
    XCTAssertEqual(BugSplatTestsSignalHandlerType(bugSplat), kSignalHandlerTypeMach);
}
#endif

- (void)testUseBSDSignalHandlers_CreatesCrashReporterWithBSDHandlers
{
    BugSplat *bugSplat = [[BugSplat alloc] init];
    id<BugSplatCrashReporterProtocol> original = [bugSplat crashReporter];

    bugSplat.useBSDSignalHandlers = YES;

    XCTAssertTrue(bugSplat.useBSDSignalHandlers);
    XCTAssertNotEqual([bugSplat crashReporter], original);
    XCTAssertEqual(BugSplatTestsSignalHandlerType(bugSplat), kSignalHandlerTypeBSD);
}

- (void)testUseBSDSignalHandlers_IgnoredAfterStart
{
    [self.bugSplat setDebuggerAttachedOverride:@NO];
    [self.bugSplat start];

    self.bugSplat.useBSDSignalHandlers = YES;

    XCTAssertFalse(self.bugSplat.useBSDSignalHandlers);
    XCTAssertEqual([self.bugSplat crashReporter], self.mockCrashReporter);
}

#pragma mark - User Feedback Tests

- (BugSplatTestsFeedbackRecorder *)installFeedbackRecorder
{
    BugSplatTestsFeedbackRecorder *recorder =
        [[BugSplatTestsFeedbackRecorder alloc] initWithDatabase:@"testdb"
                                                applicationName:@"TestApp"
                                             applicationVersion:@"1.0.0"
                                                     urlSession:[[MockURLSession alloc] init]];
    [self.bugSplat setUploadServiceForTesting:recorder];
    return recorder;
}

- (void)testPostFeedback_PassesGroupToUploadService
{
    BugSplatTestsFeedbackRecorder *recorder = [self installFeedbackRecorder];
    __block BugSplatFeedbackResult *received = nil;

    [self.bugSplat postFeedback:@"Friction"
                    description:@"Signing in takes three screens"
                       userName:@"Fred"
                      userEmail:nil
                         appKey:nil
                     attributes:@{@"area": @"onboarding"}
                    attachments:nil
                     completion:^(BugSplatFeedbackResult *result, NSError *error) {
        XCTAssertNil(error);
        received = result;
    }];

    XCTAssertEqualObjects(recorder.group, @"Friction");
    XCTAssertEqualObjects(recorder.feedbackDescription, @"Signing in takes three screens");
    XCTAssertEqualObjects(recorder.metadata.userName, @"Fred");
    XCTAssertEqualObjects(recorder.metadata.attributes, @{@"area": @"onboarding"});
    XCTAssertEqualObjects(received.crashId, @42);
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

- (void)testPostFeedbackWithTitle_ForwardsTitleAsGroup
{
    BugSplatTestsFeedbackRecorder *recorder = [self installFeedbackRecorder];
    __block BOOL completed = NO;

    [self.bugSplat postFeedbackWithTitle:@"Bug"
                             description:@"The login button does nothing"
                                userName:@"Fred"
                               userEmail:nil
                                  appKey:@"key"
                             attachments:nil
                              completion:^(NSError *error) {
        XCTAssertNil(error);
        completed = YES;
    }];

    XCTAssertTrue(completed);
    XCTAssertEqualObjects(recorder.group, @"Bug");
    XCTAssertEqualObjects(recorder.feedbackDescription, @"The login button does nothing");
    XCTAssertEqualObjects(recorder.metadata.userName, @"Fred");
    XCTAssertEqualObjects(recorder.metadata.applicationKey, @"key");
}

- (void)testPostFeedbackWithTitleAndAttributes_ForwardsTitleAsGroup
{
    BugSplatTestsFeedbackRecorder *recorder = [self installFeedbackRecorder];
    BugSplatAttachment *attachment =
        [[BugSplatAttachment alloc] initWithFilename:@"log.txt"
                                      attachmentData:[@"log" dataUsingEncoding:NSUTF8StringEncoding]
                                         contentType:@"text/plain"];
    __block BugSplatFeedbackResult *received = nil;

    [self.bugSplat postFeedbackWithTitle:@"Idea"
                             description:nil
                                userName:nil
                               userEmail:@"fred@example.com"
                                  appKey:nil
                              attributes:@{@"area": @"menus"}
                             attachments:@[attachment]
                              completion:^(BugSplatFeedbackResult *result, NSError *error) {
        XCTAssertNil(error);
        received = result;
    }];

    XCTAssertEqualObjects(recorder.group, @"Idea");
    XCTAssertNil(recorder.feedbackDescription);
    XCTAssertEqualObjects(recorder.metadata.userEmail, @"fred@example.com");
    XCTAssertEqualObjects(recorder.metadata.attributes, @{@"area": @"menus"});
    XCTAssertEqualObjects(recorder.attachments, @[attachment]);
    XCTAssertEqualObjects(received.crashId, @42);
}

#pragma clang diagnostic pop

@end
