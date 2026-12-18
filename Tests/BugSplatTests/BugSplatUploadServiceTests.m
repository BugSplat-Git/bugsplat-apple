//
//  BugSplatUploadServiceTests.m
//  BugSplatTests
//
//  Copyright © BugSplat, LLC. All rights reserved.
//

#import <XCTest/XCTest.h>
#import <compression.h>
#import "BugSplatUploadService.h"
#import "BugSplatUploadService+Testing.h"
#import "MockURLSession.h"

/// Inflates the first entry of a ZIP archive written by BugSplatZipHelper.
static NSData *BugSplatTestsFirstZipEntryData(NSData *zipData)
{
    const NSUInteger headerLength = 30;
    if (zipData.length < headerLength) {
        return nil;
    }

    const uint8_t *bytes = zipData.bytes;
    uint32_t compressedSize = 0;
    uint32_t uncompressedSize = 0;
    uint16_t nameLength = 0;
    uint16_t extraLength = 0;
    memcpy(&compressedSize, bytes + 18, sizeof(compressedSize));
    memcpy(&uncompressedSize, bytes + 22, sizeof(uncompressedSize));
    memcpy(&nameLength, bytes + 26, sizeof(nameLength));
    memcpy(&extraLength, bytes + 28, sizeof(extraLength));

    NSUInteger dataOffset = headerLength + nameLength + extraLength;
    if (zipData.length < dataOffset + compressedSize) {
        return nil;
    }

    NSMutableData *inflated = [NSMutableData dataWithLength:uncompressedSize];
    size_t written = compression_decode_buffer(inflated.mutableBytes, inflated.length,
                                               bytes + dataOffset, compressedSize,
                                               NULL, COMPRESSION_ZLIB);
    return written == uncompressedSize ? inflated : nil;
}

@interface BugSplatUploadServiceTests : XCTestCase

@property (nonatomic, strong) MockURLSession *mockSession;
@property (nonatomic, strong) BugSplatUploadService *uploadService;

@end

@implementation BugSplatUploadServiceTests

- (void)setUp
{
    [super setUp];
    self.mockSession = [[MockURLSession alloc] init];
    self.uploadService = [[BugSplatUploadService alloc] initWithDatabase:@"testdb"
                                                         applicationName:@"TestApp"
                                                      applicationVersion:@"1.0.0"
                                                              urlSession:self.mockSession];
    // Deliver completions synchronously so the multi-step upload flow runs to
    // completion without depending on the run loop draining queued main-queue
    // blocks (which flakes under heavy CI/simulator load). Production keeps the
    // default async-on-main dispatcher. Still delivers on the main thread (the
    // production invariant) even if a future mock completes off-main; guarded
    // against the dispatch_sync-to-main deadlock when already on main.
    [self.uploadService setCompletionDispatcher:^(dispatch_block_t block) {
        if ([NSThread isMainThread]) {
            block();
        } else {
            dispatch_sync(dispatch_get_main_queue(), block);
        }
    }];
}

- (void)tearDown
{
    [self.uploadService cancelUpload];
    [self.mockSession reset];
    self.uploadService = nil;
    [super tearDown];
}

#pragma mark - Initialization Tests

- (void)testInit_SetsProperties
{
    BugSplatUploadService *service = [[BugSplatUploadService alloc] initWithDatabase:@"mydb"
                                                                     applicationName:@"MyApp"
                                                                  applicationVersion:@"2.0.0"
                                                                          urlSession:self.mockSession];
    XCTAssertNotNil(service);
}

#pragma mark - Upload Flow Tests

- (void)testUploadCrashReport_CallsGetPresignedURL
{
    // Setup mock responses for the 3-step flow
    // Step 1: Get presigned URL
    NSDictionary *presignedResponse = @{@"url": @"https://s3.amazonaws.com/bucket/key?signature=abc"};
    NSData *presignedData = [NSJSONSerialization dataWithJSONObject:presignedResponse options:0 error:nil];
    [self.mockSession queueResponseWithData:presignedData
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];
    
    // Step 2: S3 upload
    [self.mockSession queueResponseWithData:nil
                                   response:[MockURLSession responseWithStatusCode:200]
                                      error:nil];
    
    // Step 3: Commit
    NSDictionary *commitResponse = @{@"status": @"success", @"infoUrl": @"https://bugsplat.com/crash/123"};
    NSData *commitData = [NSJSONSerialization dataWithJSONObject:commitResponse options:0 error:nil];
    [self.mockSession queueResponseWithData:commitData
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];
    
    XCTestExpectation *expectation = [self expectationWithDescription:@"Upload completes"];
    
    NSData *crashData = [@"Crash report content" dataUsingEncoding:NSUTF8StringEncoding];
    [self.uploadService uploadCrashReport:crashData
                            crashFilename:@"crash.crashlog"
                              attachments:nil
                                 metadata:nil
                               completion:^(BOOL success, NSError *error, NSString *infoUrl, NSNumber *crashId) {
        XCTAssertTrue(success);
        XCTAssertNil(error);
        XCTAssertEqualObjects(infoUrl, @"https://bugsplat.com/crash/123");
        [expectation fulfill];
    }];
    
    [self waitForExpectationsWithTimeout:5.0 handler:nil];
    
    // Verify requests were made
    XCTAssertEqual(self.mockSession.requestCount, 3);
}

- (void)testUploadCrashReport_FirstRequestContainsCorrectURL
{
    // Setup minimal response
    NSDictionary *presignedResponse = @{@"url": @"https://s3.example.com/test"};
    NSData *presignedData = [NSJSONSerialization dataWithJSONObject:presignedResponse options:0 error:nil];
    [self.mockSession queueResponseWithData:presignedData
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];
    [self.mockSession queueResponseWithData:nil
                                   response:[MockURLSession responseWithStatusCode:200]
                                      error:nil];
    [self.mockSession queueResponseWithData:[@"{}" dataUsingEncoding:NSUTF8StringEncoding]
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];
    
    XCTestExpectation *expectation = [self expectationWithDescription:@"Upload completes"];
    
    NSData *crashData = [@"test" dataUsingEncoding:NSUTF8StringEncoding];
    [self.uploadService uploadCrashReport:crashData
                            crashFilename:@"crash.crashlog"
                              attachments:nil
                                 metadata:nil
                               completion:^(BOOL success, NSError *error, NSString *infoUrl, NSNumber *crashId) {
        [expectation fulfill];
    }];
    
    [self waitForExpectationsWithTimeout:5.0 handler:nil];
    
    // Verify first request URL contains expected components
    NSURLRequest *firstRequest = self.mockSession.recordedRequests[0].request;
    NSString *urlString = firstRequest.URL.absoluteString;
    
    XCTAssertTrue([urlString containsString:@"testdb.bugsplat.com"]);
    XCTAssertTrue([urlString containsString:@"getCrashUploadUrl"]);
    XCTAssertTrue([urlString containsString:@"database=testdb"]);
    XCTAssertTrue([urlString containsString:@"appName=TestApp"]);
    XCTAssertTrue([urlString containsString:@"appVersion=1.0.0"]);
}

- (void)testUploadCrashReport_SecondRequestIsPUTToS3
{
    NSDictionary *presignedResponse = @{@"url": @"https://s3.example.com/bucket/key"};
    NSData *presignedData = [NSJSONSerialization dataWithJSONObject:presignedResponse options:0 error:nil];
    [self.mockSession queueResponseWithData:presignedData
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];
    [self.mockSession queueResponseWithData:nil
                                   response:[MockURLSession responseWithStatusCode:200]
                                      error:nil];
    [self.mockSession queueResponseWithData:[@"{}" dataUsingEncoding:NSUTF8StringEncoding]
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];
    
    XCTestExpectation *expectation = [self expectationWithDescription:@"Upload completes"];
    
    NSData *crashData = [@"test" dataUsingEncoding:NSUTF8StringEncoding];
    [self.uploadService uploadCrashReport:crashData
                            crashFilename:@"crash.crashlog"
                              attachments:nil
                                 metadata:nil
                               completion:^(BOOL success, NSError *error, NSString *infoUrl, NSNumber *crashId) {
        [expectation fulfill];
    }];
    
    [self waitForExpectationsWithTimeout:5.0 handler:nil];
    
    // Second request should be PUT to S3
    MockURLSessionRequest *s3Request = self.mockSession.recordedRequests[1];
    XCTAssertTrue(s3Request.isUploadTask);
    XCTAssertEqualObjects(s3Request.request.HTTPMethod, @"PUT");
    XCTAssertTrue([s3Request.request.URL.absoluteString containsString:@"s3.example.com"]);
}

- (void)testUploadCrashReport_ThirdRequestIsCommit
{
    NSDictionary *presignedResponse = @{@"url": @"https://s3.example.com/bucket/key"};
    NSData *presignedData = [NSJSONSerialization dataWithJSONObject:presignedResponse options:0 error:nil];
    [self.mockSession queueResponseWithData:presignedData
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];
    [self.mockSession queueResponseWithData:nil
                                   response:[MockURLSession responseWithStatusCode:200]
                                      error:nil];
    [self.mockSession queueResponseWithData:[@"{}" dataUsingEncoding:NSUTF8StringEncoding]
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];
    
    XCTestExpectation *expectation = [self expectationWithDescription:@"Upload completes"];
    
    NSData *crashData = [@"test" dataUsingEncoding:NSUTF8StringEncoding];
    [self.uploadService uploadCrashReport:crashData
                            crashFilename:@"crash.crashlog"
                              attachments:nil
                                 metadata:nil
                               completion:^(BOOL success, NSError *error, NSString *infoUrl, NSNumber *crashId) {
        [expectation fulfill];
    }];
    
    [self waitForExpectationsWithTimeout:5.0 handler:nil];
    
    // Third request should be POST to commit endpoint
    NSURLRequest *commitRequest = self.mockSession.recordedRequests[2].request;
    XCTAssertEqualObjects(commitRequest.HTTPMethod, @"POST");
    XCTAssertTrue([commitRequest.URL.absoluteString containsString:@"commitS3CrashUpload"]);
}

#pragma mark - Error Handling Tests

- (void)testUploadCrashReport_FailsWithEmptyData
{
    XCTestExpectation *expectation = [self expectationWithDescription:@"Upload fails"];
    
    [self.uploadService uploadCrashReport:[NSData data]
                            crashFilename:@"crash.crashlog"
                              attachments:nil
                                 metadata:nil
                               completion:^(BOOL success, NSError *error, NSString *infoUrl, NSNumber *crashId) {
        XCTAssertFalse(success);
        XCTAssertNotNil(error);
        [expectation fulfill];
    }];
    
    [self waitForExpectationsWithTimeout:5.0 handler:nil];
}

- (void)testUploadCrashReport_FailsWithNilData
{
    XCTestExpectation *expectation = [self expectationWithDescription:@"Upload fails"];
    
    [self.uploadService uploadCrashReport:nil
                            crashFilename:@"crash.crashlog"
                              attachments:nil
                                 metadata:nil
                               completion:^(BOOL success, NSError *error, NSString *infoUrl, NSNumber *crashId) {
        XCTAssertFalse(success);
        XCTAssertNotNil(error);
        [expectation fulfill];
    }];
    
    [self waitForExpectationsWithTimeout:5.0 handler:nil];
}

- (void)testUploadCrashReport_FailsOnNetworkError
{
    NSError *networkError = [NSError errorWithDomain:NSURLErrorDomain
                                                code:NSURLErrorNotConnectedToInternet
                                            userInfo:nil];
    [self.mockSession queueResponseWithData:nil response:nil error:networkError];
    
    XCTestExpectation *expectation = [self expectationWithDescription:@"Upload fails"];
    
    NSData *crashData = [@"test" dataUsingEncoding:NSUTF8StringEncoding];
    [self.uploadService uploadCrashReport:crashData
                            crashFilename:@"crash.crashlog"
                              attachments:nil
                                 metadata:nil
                               completion:^(BOOL success, NSError *error, NSString *infoUrl, NSNumber *crashId) {
        XCTAssertFalse(success);
        XCTAssertNotNil(error);
        XCTAssertEqual(error.code, NSURLErrorNotConnectedToInternet);
        [expectation fulfill];
    }];
    
    [self waitForExpectationsWithTimeout:5.0 handler:nil];
}

- (void)testUploadCrashReport_FailsOn429RateLimit
{
    [self.mockSession queueResponseWithData:nil
                                   response:[MockURLSession responseWithStatusCode:429]
                                      error:nil];
    
    XCTestExpectation *expectation = [self expectationWithDescription:@"Upload fails"];
    
    NSData *crashData = [@"test" dataUsingEncoding:NSUTF8StringEncoding];
    [self.uploadService uploadCrashReport:crashData
                            crashFilename:@"crash.crashlog"
                              attachments:nil
                                 metadata:nil
                               completion:^(BOOL success, NSError *error, NSString *infoUrl, NSNumber *crashId) {
        XCTAssertFalse(success);
        XCTAssertNotNil(error);
        // Rate limit error code is 4
        [expectation fulfill];
    }];
    
    [self waitForExpectationsWithTimeout:5.0 handler:nil];
}

- (void)testUploadCrashReport_FailsOnServerError
{
    [self.mockSession queueResponseWithData:nil
                                   response:[MockURLSession responseWithStatusCode:500]
                                      error:nil];
    
    XCTestExpectation *expectation = [self expectationWithDescription:@"Upload fails"];
    
    NSData *crashData = [@"test" dataUsingEncoding:NSUTF8StringEncoding];
    [self.uploadService uploadCrashReport:crashData
                            crashFilename:@"crash.crashlog"
                              attachments:nil
                                 metadata:nil
                               completion:^(BOOL success, NSError *error, NSString *infoUrl, NSNumber *crashId) {
        XCTAssertFalse(success);
        XCTAssertNotNil(error);
        [expectation fulfill];
    }];
    
    [self waitForExpectationsWithTimeout:5.0 handler:nil];
}

- (void)testUploadCrashReport_FailsOnInvalidJSON
{
    NSData *invalidJSON = [@"not valid json" dataUsingEncoding:NSUTF8StringEncoding];
    [self.mockSession queueResponseWithData:invalidJSON
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];
    
    XCTestExpectation *expectation = [self expectationWithDescription:@"Upload fails"];
    
    NSData *crashData = [@"test" dataUsingEncoding:NSUTF8StringEncoding];
    [self.uploadService uploadCrashReport:crashData
                            crashFilename:@"crash.crashlog"
                              attachments:nil
                                 metadata:nil
                               completion:^(BOOL success, NSError *error, NSString *infoUrl, NSNumber *crashId) {
        XCTAssertFalse(success);
        XCTAssertNotNil(error);
        [expectation fulfill];
    }];
    
    [self waitForExpectationsWithTimeout:5.0 handler:nil];
}

- (void)testUploadCrashReport_FailsOnMissingURLInResponse
{
    NSDictionary *responseWithoutURL = @{@"status": @"ok"};
    NSData *responseData = [NSJSONSerialization dataWithJSONObject:responseWithoutURL options:0 error:nil];
    [self.mockSession queueResponseWithData:responseData
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];
    
    XCTestExpectation *expectation = [self expectationWithDescription:@"Upload fails"];
    
    NSData *crashData = [@"test" dataUsingEncoding:NSUTF8StringEncoding];
    [self.uploadService uploadCrashReport:crashData
                            crashFilename:@"crash.crashlog"
                              attachments:nil
                                 metadata:nil
                               completion:^(BOOL success, NSError *error, NSString *infoUrl, NSNumber *crashId) {
        XCTAssertFalse(success);
        XCTAssertNotNil(error);
        [expectation fulfill];
    }];
    
    [self waitForExpectationsWithTimeout:5.0 handler:nil];
}

#pragma mark - Metadata Tests

- (void)testUploadCrashReport_IncludesMetadataInCommit
{
    NSDictionary *presignedResponse = @{@"url": @"https://s3.example.com/bucket/key"};
    NSData *presignedData = [NSJSONSerialization dataWithJSONObject:presignedResponse options:0 error:nil];
    [self.mockSession queueResponseWithData:presignedData
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];
    [self.mockSession queueResponseWithData:nil
                                   response:[MockURLSession responseWithStatusCode:200]
                                      error:nil];
    [self.mockSession queueResponseWithData:[@"{}" dataUsingEncoding:NSUTF8StringEncoding]
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];
    
    XCTestExpectation *expectation = [self expectationWithDescription:@"Upload completes"];
    
    BugSplatCrashMetadata *metadata = [[BugSplatCrashMetadata alloc] init];
    metadata.userName = @"Test User";
    metadata.userEmail = @"test@example.com";
    metadata.userDescription = @"This is what happened";
    metadata.applicationKey = @"license-123";
    metadata.notes = @"Debug build";
    
    NSData *crashData = [@"test" dataUsingEncoding:NSUTF8StringEncoding];
    [self.uploadService uploadCrashReport:crashData
                            crashFilename:@"crash.crashlog"
                              attachments:nil
                                 metadata:metadata
                               completion:^(BOOL success, NSError *error, NSString *infoUrl, NSNumber *crashId) {
        [expectation fulfill];
    }];
    
    [self waitForExpectationsWithTimeout:5.0 handler:nil];
    
    // Check that metadata was included in the commit request body
    // The body is multipart form data, so we check for field names
    MockURLSessionRequest *commitRequest = self.mockSession.recordedRequests[2];
    NSString *bodyString = [[NSString alloc] initWithData:commitRequest.request.HTTPBody encoding:NSUTF8StringEncoding];
    
    XCTAssertTrue([bodyString containsString:@"name=\"user\""]);
    XCTAssertTrue([bodyString containsString:@"Test User"]);
    XCTAssertTrue([bodyString containsString:@"name=\"email\""]);
    XCTAssertTrue([bodyString containsString:@"test@example.com"]);
    XCTAssertTrue([bodyString containsString:@"name=\"description\""]);
    XCTAssertTrue([bodyString containsString:@"This is what happened"]);
    XCTAssertTrue([bodyString containsString:@"name=\"appKey\""]);
    XCTAssertTrue([bodyString containsString:@"license-123"]);
    XCTAssertTrue([bodyString containsString:@"name=\"notes\""]);
    XCTAssertTrue([bodyString containsString:@"Debug build"]);
}

- (void)testUploadCrashReport_UsesCrashTimeMetadata
{
    // When metadata contains database/app info, it should be used instead of service defaults
    NSDictionary *presignedResponse = @{@"url": @"https://s3.example.com/bucket/key"};
    NSData *presignedData = [NSJSONSerialization dataWithJSONObject:presignedResponse options:0 error:nil];
    [self.mockSession queueResponseWithData:presignedData
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];
    [self.mockSession queueResponseWithData:nil
                                   response:[MockURLSession responseWithStatusCode:200]
                                      error:nil];
    [self.mockSession queueResponseWithData:[@"{}" dataUsingEncoding:NSUTF8StringEncoding]
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];
    
    XCTestExpectation *expectation = [self expectationWithDescription:@"Upload completes"];
    
    BugSplatCrashMetadata *metadata = [[BugSplatCrashMetadata alloc] init];
    metadata.database = @"crashTimeDb";
    metadata.applicationName = @"CrashTimeApp";
    metadata.applicationVersion = @"0.9.0";
    metadata.crashTime = @"2024-01-15T10:30:00Z";
    
    NSData *crashData = [@"test" dataUsingEncoding:NSUTF8StringEncoding];
    [self.uploadService uploadCrashReport:crashData
                            crashFilename:@"crash.crashlog"
                              attachments:nil
                                 metadata:metadata
                               completion:^(BOOL success, NSError *error, NSString *infoUrl, NSNumber *crashId) {
        [expectation fulfill];
    }];
    
    [self waitForExpectationsWithTimeout:5.0 handler:nil];
    
    // First request should use crash-time database
    NSURLRequest *firstRequest = self.mockSession.recordedRequests[0].request;
    NSString *urlString = firstRequest.URL.absoluteString;
    
    XCTAssertTrue([urlString containsString:@"crashTimeDb.bugsplat.com"]);
    XCTAssertTrue([urlString containsString:@"appName=CrashTimeApp"]);
    XCTAssertTrue([urlString containsString:@"appVersion=0.9.0"]);
    
    // Third request (commit) should include crashTime in the body
    MockURLSessionRequest *commitRequest = self.mockSession.recordedRequests[2];
    NSString *commitBody = [[NSString alloc] initWithData:commitRequest.request.HTTPBody encoding:NSUTF8StringEncoding];
    
    XCTAssertTrue([commitBody containsString:@"name=\"crashTime\""], @"Commit request should include crashTime field");
    XCTAssertTrue([commitBody containsString:@"2024-01-15T10:30:00Z"], @"Commit request should include the crashTime value");
}

#pragma mark - Attachment Tests

- (void)testUploadCrashReport_IncludesAttachmentsInZip
{
    NSDictionary *presignedResponse = @{@"url": @"https://s3.example.com/bucket/key"};
    NSData *presignedData = [NSJSONSerialization dataWithJSONObject:presignedResponse options:0 error:nil];
    [self.mockSession queueResponseWithData:presignedData
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];
    [self.mockSession queueResponseWithData:nil
                                   response:[MockURLSession responseWithStatusCode:200]
                                      error:nil];
    [self.mockSession queueResponseWithData:[@"{}" dataUsingEncoding:NSUTF8StringEncoding]
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];
    
    XCTestExpectation *expectation = [self expectationWithDescription:@"Upload completes"];
    
    BugSplatAttachment *attachment = [[BugSplatAttachment alloc] initWithFilename:@"log.txt"
                                                                   attachmentData:[@"log content" dataUsingEncoding:NSUTF8StringEncoding]
                                                                      contentType:@"text/plain"];
    
    NSData *crashData = [@"crash content" dataUsingEncoding:NSUTF8StringEncoding];
    [self.uploadService uploadCrashReport:crashData
                            crashFilename:@"crash.crashlog"
                              attachments:@[attachment]
                                 metadata:nil
                               completion:^(BOOL success, NSError *error, NSString *infoUrl, NSNumber *crashId) {
        XCTAssertTrue(success);
        [expectation fulfill];
    }];
    
    [self waitForExpectationsWithTimeout:5.0 handler:nil];
    
    // The S3 upload should have body data (the ZIP)
    MockURLSessionRequest *s3Request = self.mockSession.recordedRequests[1];
    XCTAssertNotNil(s3Request.bodyData);
    XCTAssertGreaterThan(s3Request.bodyData.length, 0);
    
    // Verify it's a ZIP (check magic number)
    const uint8_t *bytes = s3Request.bodyData.bytes;
    XCTAssertEqual(bytes[0], 'P');
    XCTAssertEqual(bytes[1], 'K');
}

- (void)testUploadCrashReport_IncludesMultipleAttachmentsInZip
{
    // iOS and macOS alike carry every attachment in the uploaded ZIP - there is no
    // single-attachment limit (issue #69).
    NSDictionary *presignedResponse = @{@"url": @"https://s3.example.com/bucket/key"};
    NSData *presignedData = [NSJSONSerialization dataWithJSONObject:presignedResponse options:0 error:nil];
    [self.mockSession queueResponseWithData:presignedData
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];
    [self.mockSession queueResponseWithData:nil
                                   response:[MockURLSession responseWithStatusCode:200]
                                      error:nil];
    [self.mockSession queueResponseWithData:[@"{}" dataUsingEncoding:NSUTF8StringEncoding]
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];

    XCTestExpectation *expectation = [self expectationWithDescription:@"Upload completes"];

    BugSplatAttachment *playerLog = [[BugSplatAttachment alloc] initWithFilename:@"Player.log"
                                                                 attachmentData:[@"player log" dataUsingEncoding:NSUTF8StringEncoding]
                                                                    contentType:@"text/plain"];
    BugSplatAttachment *sessionLog = [[BugSplatAttachment alloc] initWithFilename:@"session.log"
                                                                  attachmentData:[@"session log" dataUsingEncoding:NSUTF8StringEncoding]
                                                                     contentType:@"text/plain"];

    NSData *crashData = [@"crash content" dataUsingEncoding:NSUTF8StringEncoding];
    [self.uploadService uploadCrashReport:crashData
                            crashFilename:@"crash.crashlog"
                              attachments:@[playerLog, sessionLog]
                                 metadata:nil
                               completion:^(BOOL success, NSError *error, NSString *infoUrl, NSNumber *crashId) {
        XCTAssertTrue(success);
        [expectation fulfill];
    }];

    [self waitForExpectationsWithTimeout:5.0 handler:nil];

    NSData *zipData = self.mockSession.recordedRequests[1].bodyData;
    XCTAssertNotNil(zipData);
    for (NSString *filename in @[@"crash.crashlog", @"Player.log", @"session.log"]) {
        NSRange range = [zipData rangeOfData:[filename dataUsingEncoding:NSUTF8StringEncoding]
                                     options:0
                                       range:NSMakeRange(0, zipData.length)];
        XCTAssertNotEqual(range.location, (NSUInteger)NSNotFound, @"ZIP should contain %@", filename);
    }
}

- (void)testUploadCrashReport_SendsAttributesInCommitRequest
{
    NSDictionary *presignedResponse = @{@"url": @"https://s3.example.com/bucket/key"};
    NSData *presignedData = [NSJSONSerialization dataWithJSONObject:presignedResponse options:0 error:nil];
    [self.mockSession queueResponseWithData:presignedData
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];
    [self.mockSession queueResponseWithData:nil
                                   response:[MockURLSession responseWithStatusCode:200]
                                      error:nil];
    [self.mockSession queueResponseWithData:[@"{}" dataUsingEncoding:NSUTF8StringEncoding]
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];

    XCTestExpectation *expectation = [self expectationWithDescription:@"Upload completes"];

    BugSplatCrashMetadata *metadata = [[BugSplatCrashMetadata alloc] init];
    metadata.attributes = @{@"level": @"boss-fight"};

    BugSplatAttachment *attachment = [[BugSplatAttachment alloc] initWithFilename:@"Player.log"
                                                                  attachmentData:[@"player log" dataUsingEncoding:NSUTF8StringEncoding]
                                                                     contentType:@"text/plain"];

    NSData *crashData = [@"crash content" dataUsingEncoding:NSUTF8StringEncoding];
    [self.uploadService uploadCrashReport:crashData
                            crashFilename:@"crash.crashlog"
                              attachments:@[attachment]
                                 metadata:metadata
                               completion:^(BOOL success, NSError *error, NSString *infoUrl, NSNumber *crashId) {
        XCTAssertTrue(success);
        [expectation fulfill];
    }];

    [self waitForExpectationsWithTimeout:5.0 handler:nil];

    // Attributes travel as a form field on the commit request (3rd request), so an
    // attachment supplied by the app never displaces them (issue #69).
    MockURLSessionRequest *commitRequest = self.mockSession.recordedRequests[2];
    NSString *bodyString = [[NSString alloc] initWithData:commitRequest.request.HTTPBody encoding:NSUTF8StringEncoding];
    XCTAssertTrue([bodyString containsString:@"name=\"attributes\""]);
    XCTAssertTrue([bodyString containsString:@"level"]);
    XCTAssertTrue([bodyString containsString:@"boss-fight"]);
}

- (void)testUploadCrashReport_DoesNotSendAttributesAsAttachment
{
    NSDictionary *presignedResponse = @{@"url": @"https://s3.example.com/bucket/key"};
    NSData *presignedData = [NSJSONSerialization dataWithJSONObject:presignedResponse options:0 error:nil];
    [self.mockSession queueResponseWithData:presignedData
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];
    [self.mockSession queueResponseWithData:nil
                                   response:[MockURLSession responseWithStatusCode:200]
                                      error:nil];
    [self.mockSession queueResponseWithData:[@"{}" dataUsingEncoding:NSUTF8StringEncoding]
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];

    XCTestExpectation *expectation = [self expectationWithDescription:@"Upload completes"];

    BugSplatCrashMetadata *metadata = [[BugSplatCrashMetadata alloc] init];
    metadata.attributes = @{@"level": @"boss-fight"};

    NSData *crashData = [@"crash content" dataUsingEncoding:NSUTF8StringEncoding];
    [self.uploadService uploadCrashReport:crashData
                            crashFilename:@"crash.crashlog"
                              attachments:nil
                                 metadata:metadata
                               completion:^(BOOL success, NSError *error, NSString *infoUrl, NSNumber *crashId) {
        XCTAssertTrue(success);
        [expectation fulfill];
    }];

    [self waitForExpectationsWithTimeout:5.0 handler:nil];

    // The uploaded ZIP carries only the crash report - attributes are not packaged
    // as a CrashContext.xml attachment.
    NSData *zipData = self.mockSession.recordedRequests[1].bodyData;
    XCTAssertNotNil(zipData);
    NSRange contextRange = [zipData rangeOfData:[@"CrashContext" dataUsingEncoding:NSUTF8StringEncoding]
                                        options:0
                                          range:NSMakeRange(0, zipData.length)];
    XCTAssertEqual(contextRange.location, (NSUInteger)NSNotFound,
                   @"Attributes must not be uploaded as a CrashContext.xml attachment");
}

#pragma mark - Cancel Tests

- (void)testCancelUpload_CancelsCurrentTask
{
    // This test verifies cancel is callable without crashing
    // The actual task cancellation behavior is mocked
    [self.uploadService cancelUpload];
    // Should not crash
    XCTAssertTrue(YES);
}

#pragma mark - BugSplatCrashMetadata Tests

- (void)testCrashMetadata_AllPropertiesSettable
{
    BugSplatCrashMetadata *metadata = [[BugSplatCrashMetadata alloc] init];
    
    metadata.database = @"testdb";
    metadata.applicationName = @"TestApp";
    metadata.applicationVersion = @"1.0.0";
    metadata.userName = @"User";
    metadata.userEmail = @"user@test.com";
    metadata.userDescription = @"Description";
    metadata.applicationLog = @"Log content";
    metadata.applicationKey = @"key123";
    metadata.notes = @"Notes";
    metadata.attributes = @{@"attr1": @"value1"};
    metadata.crashTime = @"2024-01-15T10:30:00Z";
    
    XCTAssertEqualObjects(metadata.database, @"testdb");
    XCTAssertEqualObjects(metadata.applicationName, @"TestApp");
    XCTAssertEqualObjects(metadata.applicationVersion, @"1.0.0");
    XCTAssertEqualObjects(metadata.userName, @"User");
    XCTAssertEqualObjects(metadata.userEmail, @"user@test.com");
    XCTAssertEqualObjects(metadata.userDescription, @"Description");
    XCTAssertEqualObjects(metadata.applicationLog, @"Log content");
    XCTAssertEqualObjects(metadata.applicationKey, @"key123");
    XCTAssertEqualObjects(metadata.notes, @"Notes");
    XCTAssertEqualObjects(metadata.attributes[@"attr1"], @"value1");
    XCTAssertEqualObjects(metadata.crashTime, @"2024-01-15T10:30:00Z");
}

#pragma mark - Feedback Upload Tests

- (void)testUploadFeedback_SuccessfulFlow
{
    // Queue responses for the 3-step flow
    NSDictionary *presignedResponse = @{@"url": @"https://s3.amazonaws.com/bucket/key?signature=abc"};
    NSData *presignedData = [NSJSONSerialization dataWithJSONObject:presignedResponse options:0 error:nil];
    [self.mockSession queueResponseWithData:presignedData
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];
    [self.mockSession queueResponseWithData:nil
                                   response:[MockURLSession responseWithStatusCode:200]
                                      error:nil];
    NSDictionary *commitResponse = @{@"status": @"success"};
    NSData *commitData = [NSJSONSerialization dataWithJSONObject:commitResponse options:0 error:nil];
    [self.mockSession queueResponseWithData:commitData
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];

    XCTestExpectation *expectation = [self expectationWithDescription:@"Feedback upload completes"];

    BugSplatCrashMetadata *metadata = [[BugSplatCrashMetadata alloc] init];
    metadata.database = @"testdb";
    metadata.applicationName = @"TestApp";
    metadata.applicationVersion = @"1.0.0";

    [self.uploadService uploadFeedback:@"Test Feedback"
                           description:@"A test description"
                           attachments:nil
                              metadata:metadata
                            completion:^(BugSplatFeedbackResult * _Nullable result, NSError * _Nullable error) {
        XCTAssertNil(error);
        XCTAssertNotNil(result);
        [expectation fulfill];
    }];

    [self waitForExpectationsWithTimeout:5.0 handler:nil];
    XCTAssertEqual(self.mockSession.requestCount, 3);
}

- (void)testUploadFeedback_SetsCrashTypeId36
{
    NSDictionary *presignedResponse = @{@"url": @"https://s3.example.com/test"};
    NSData *presignedData = [NSJSONSerialization dataWithJSONObject:presignedResponse options:0 error:nil];
    [self.mockSession queueResponseWithData:presignedData
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];
    [self.mockSession queueResponseWithData:nil
                                   response:[MockURLSession responseWithStatusCode:200]
                                      error:nil];
    [self.mockSession queueResponseWithData:[@"{}" dataUsingEncoding:NSUTF8StringEncoding]
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];

    XCTestExpectation *expectation = [self expectationWithDescription:@"Feedback upload completes"];

    BugSplatCrashMetadata *metadata = [[BugSplatCrashMetadata alloc] init];
    metadata.database = @"testdb";
    metadata.applicationName = @"TestApp";
    metadata.applicationVersion = @"1.0.0";

    [self.uploadService uploadFeedback:@"Bug"
                           description:@"Desc"
                           attachments:nil
                              metadata:metadata
                            completion:^(BugSplatFeedbackResult * _Nullable result, NSError * _Nullable error) {
        [expectation fulfill];
    }];

    [self waitForExpectationsWithTimeout:5.0 handler:nil];

    // Verify commit request contains crashTypeId=36 and crashType=User.Feedback
    MockURLSessionRequest *commitRequest = self.mockSession.recordedRequests[2];
    NSString *bodyString = [[NSString alloc] initWithData:commitRequest.request.HTTPBody encoding:NSUTF8StringEncoding];
    XCTAssertTrue([bodyString containsString:@"crashTypeId"]);
    XCTAssertTrue([bodyString containsString:@"36"]);
    XCTAssertTrue([bodyString containsString:@"User.Feedback"]);
}

- (void)testUploadFeedback_S3UploadContainsZipData
{
    NSDictionary *presignedResponse = @{@"url": @"https://s3.example.com/test"};
    NSData *presignedData = [NSJSONSerialization dataWithJSONObject:presignedResponse options:0 error:nil];
    [self.mockSession queueResponseWithData:presignedData
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];
    [self.mockSession queueResponseWithData:nil
                                   response:[MockURLSession responseWithStatusCode:200]
                                      error:nil];
    [self.mockSession queueResponseWithData:[@"{}" dataUsingEncoding:NSUTF8StringEncoding]
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];

    XCTestExpectation *expectation = [self expectationWithDescription:@"Feedback upload completes"];

    BugSplatCrashMetadata *metadata = [[BugSplatCrashMetadata alloc] init];
    metadata.database = @"testdb";
    metadata.applicationName = @"TestApp";
    metadata.applicationVersion = @"1.0.0";

    [self.uploadService uploadFeedback:@"Bug"
                           description:@"Desc"
                           attachments:nil
                              metadata:metadata
                            completion:^(BugSplatFeedbackResult * _Nullable result, NSError * _Nullable error) {
        [expectation fulfill];
    }];

    [self waitForExpectationsWithTimeout:5.0 handler:nil];

    // Second request (S3 upload) should contain ZIP data (PK magic number)
    MockURLSessionRequest *s3Request = self.mockSession.recordedRequests[1];
    XCTAssertTrue(s3Request.isUploadTask);
    XCTAssertEqualObjects(s3Request.request.HTTPMethod, @"PUT");
    const uint8_t *bytes = s3Request.bodyData.bytes;
    XCTAssertEqual(bytes[0], 'P');
    XCTAssertEqual(bytes[1], 'K');
}

- (void)testUploadFeedback_WritesGroupInFeedbackJson
{
    NSDictionary *presignedResponse = @{@"url": @"https://s3.example.com/test"};
    NSData *presignedData = [NSJSONSerialization dataWithJSONObject:presignedResponse options:0 error:nil];
    [self.mockSession queueResponseWithData:presignedData
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];
    [self.mockSession queueResponseWithData:nil
                                   response:[MockURLSession responseWithStatusCode:200]
                                      error:nil];
    [self.mockSession queueResponseWithData:[@"{}" dataUsingEncoding:NSUTF8StringEncoding]
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];

    XCTestExpectation *expectation = [self expectationWithDescription:@"Feedback upload completes"];

    BugSplatCrashMetadata *metadata = [[BugSplatCrashMetadata alloc] init];
    metadata.database = @"testdb";
    metadata.applicationName = @"TestApp";
    metadata.applicationVersion = @"1.0.0";

    [self.uploadService uploadFeedback:@"UX (Menus)"
                           description:@"The back button is hidden"
                           attachments:nil
                              metadata:metadata
                            completion:^(BugSplatFeedbackResult * _Nullable result, NSError * _Nullable error) {
        [expectation fulfill];
    }];

    [self waitForExpectationsWithTimeout:5.0 handler:nil];

    MockURLSessionRequest *s3Request = self.mockSession.recordedRequests[1];
    NSData *jsonData = BugSplatTestsFirstZipEntryData(s3Request.bodyData);
    XCTAssertNotNil(jsonData);
    NSDictionary *feedback = [NSJSONSerialization JSONObjectWithData:jsonData ?: [NSData data] options:0 error:nil];
    NSDictionary *expected = @{@"group": @"UX (Menus)", @"description": @"The back button is hidden"};
    XCTAssertEqualObjects(feedback, expected);
}

- (void)testUploadFeedback_FailsWithEmptyGroup
{
    XCTestExpectation *expectation = [self expectationWithDescription:@"Feedback fails"];

    BugSplatCrashMetadata *metadata = [[BugSplatCrashMetadata alloc] init];
    metadata.database = @"testdb";

    [self.uploadService uploadFeedback:@""
                           description:@"Desc"
                           attachments:nil
                              metadata:metadata
                            completion:^(BugSplatFeedbackResult * _Nullable result, NSError * _Nullable error) {
        XCTAssertNotNil(error);
        XCTAssertTrue([error.localizedDescription containsString:@"group"]);
        [expectation fulfill];
    }];

    [self waitForExpectationsWithTimeout:5.0 handler:nil];
    XCTAssertEqual(self.mockSession.requestCount, 0);
}

- (void)testUploadFeedback_FailsWithNilGroup
{
    XCTestExpectation *expectation = [self expectationWithDescription:@"Feedback fails"];

    BugSplatCrashMetadata *metadata = [[BugSplatCrashMetadata alloc] init];
    metadata.database = @"testdb";

    [self.uploadService uploadFeedback:nil
                           description:@"Desc"
                           attachments:nil
                              metadata:metadata
                            completion:^(BugSplatFeedbackResult * _Nullable result, NSError * _Nullable error) {
        XCTAssertNotNil(error);
        [expectation fulfill];
    }];

    [self waitForExpectationsWithTimeout:5.0 handler:nil];
    XCTAssertEqual(self.mockSession.requestCount, 0);
}

- (void)testUploadFeedback_NilCompletionStillUploads
{
    NSDictionary *presignedResponse = @{@"url": @"https://s3.example.com/test"};
    NSData *presignedData = [NSJSONSerialization dataWithJSONObject:presignedResponse options:0 error:nil];
    [self.mockSession queueResponseWithData:presignedData
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];
    [self.mockSession queueResponseWithData:nil
                                   response:[MockURLSession responseWithStatusCode:200]
                                      error:nil];
    [self.mockSession queueResponseWithData:[@"{}" dataUsingEncoding:NSUTF8StringEncoding]
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];

    BugSplatCrashMetadata *metadata = [[BugSplatCrashMetadata alloc] init];
    metadata.database = @"testdb";
    metadata.applicationName = @"TestApp";
    metadata.applicationVersion = @"1.0.0";

    // Passing nil completion should not crash and should still upload
    [self.uploadService uploadFeedback:@"Bug"
                           description:@"Desc"
                           attachments:nil
                              metadata:metadata
                            completion:nil];

    // Give async work time to complete
    XCTestExpectation *expectation = [self expectationWithDescription:@"Wait for upload"];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [expectation fulfill];
    });
    [self waitForExpectationsWithTimeout:5.0 handler:nil];

    XCTAssertEqual(self.mockSession.requestCount, 3);
}

- (void)testUploadFeedback_PresignedURLFailure
{
    [self.mockSession queueResponseWithData:nil
                                   response:[MockURLSession responseWithStatusCode:500]
                                      error:nil];

    XCTestExpectation *expectation = [self expectationWithDescription:@"Feedback fails"];

    BugSplatCrashMetadata *metadata = [[BugSplatCrashMetadata alloc] init];
    metadata.database = @"testdb";
    metadata.applicationName = @"TestApp";
    metadata.applicationVersion = @"1.0.0";

    [self.uploadService uploadFeedback:@"Bug"
                           description:@"Desc"
                           attachments:nil
                              metadata:metadata
                            completion:^(BugSplatFeedbackResult * _Nullable result, NSError * _Nullable error) {
        XCTAssertNotNil(error);
        [expectation fulfill];
    }];

    [self waitForExpectationsWithTimeout:5.0 handler:nil];
}

- (void)testUploadFeedback_WithAttachments
{
    NSDictionary *presignedResponse = @{@"url": @"https://s3.example.com/test"};
    NSData *presignedData = [NSJSONSerialization dataWithJSONObject:presignedResponse options:0 error:nil];
    [self.mockSession queueResponseWithData:presignedData
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];
    [self.mockSession queueResponseWithData:nil
                                   response:[MockURLSession responseWithStatusCode:200]
                                      error:nil];
    [self.mockSession queueResponseWithData:[@"{}" dataUsingEncoding:NSUTF8StringEncoding]
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];

    XCTestExpectation *expectation = [self expectationWithDescription:@"Feedback upload completes"];

    BugSplatCrashMetadata *metadata = [[BugSplatCrashMetadata alloc] init];
    metadata.database = @"testdb";
    metadata.applicationName = @"TestApp";
    metadata.applicationVersion = @"1.0.0";

    NSData *attachmentData = [@"log file content" dataUsingEncoding:NSUTF8StringEncoding];
    BugSplatAttachment *attachment = [[BugSplatAttachment alloc] initWithFilename:@"log.txt"
                                                                   attachmentData:attachmentData
                                                                      contentType:@"text/plain"];

    [self.uploadService uploadFeedback:@"Bug"
                           description:@"Desc"
                           attachments:@[attachment]
                              metadata:metadata
                            completion:^(BugSplatFeedbackResult * _Nullable result, NSError * _Nullable error) {
        XCTAssertNil(error);
        [expectation fulfill];
    }];

    [self waitForExpectationsWithTimeout:5.0 handler:nil];

    // Verify ZIP was uploaded (should contain both feedback.json and log.txt)
    MockURLSessionRequest *s3Request = self.mockSession.recordedRequests[1];
    XCTAssertTrue(s3Request.bodyData.length > 0);
    const uint8_t *bytes = s3Request.bodyData.bytes;
    XCTAssertEqual(bytes[0], 'P');
    XCTAssertEqual(bytes[1], 'K');
}

- (void)testUploadFeedback_NilDescriptionIsAccepted
{
    NSDictionary *presignedResponse = @{@"url": @"https://s3.example.com/test"};
    NSData *presignedData = [NSJSONSerialization dataWithJSONObject:presignedResponse options:0 error:nil];
    [self.mockSession queueResponseWithData:presignedData
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];
    [self.mockSession queueResponseWithData:nil
                                   response:[MockURLSession responseWithStatusCode:200]
                                      error:nil];
    [self.mockSession queueResponseWithData:[@"{}" dataUsingEncoding:NSUTF8StringEncoding]
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];

    XCTestExpectation *expectation = [self expectationWithDescription:@"Feedback upload completes"];

    BugSplatCrashMetadata *metadata = [[BugSplatCrashMetadata alloc] init];
    metadata.database = @"testdb";
    metadata.applicationName = @"TestApp";
    metadata.applicationVersion = @"1.0.0";

    [self.uploadService uploadFeedback:@"Bug"
                           description:nil
                           attachments:nil
                              metadata:metadata
                            completion:^(BugSplatFeedbackResult * _Nullable result, NSError * _Nullable error) {
        XCTAssertNil(error);
        [expectation fulfill];
    }];

    [self waitForExpectationsWithTimeout:5.0 handler:nil];
    XCTAssertEqual(self.mockSession.requestCount, 3);
}

- (void)testUploadFeedback_SurfacesCrashIdAndInfoUrl
{
    NSDictionary *presignedResponse = @{@"url": @"https://s3.example.com/test"};
    NSData *presignedData = [NSJSONSerialization dataWithJSONObject:presignedResponse options:0 error:nil];
    [self.mockSession queueResponseWithData:presignedData
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];
    [self.mockSession queueResponseWithData:nil
                                   response:[MockURLSession responseWithStatusCode:200]
                                      error:nil];
    // commitS3CrashUpload returns crashId (integer) and infoUrl
    NSDictionary *commitResponse = @{@"status": @"success",
                                     @"crashId": @987654,
                                     @"infoUrl": @"https://app.bugsplat.com/v2/crash?id=987654"};
    NSData *commitData = [NSJSONSerialization dataWithJSONObject:commitResponse options:0 error:nil];
    [self.mockSession queueResponseWithData:commitData
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];

    XCTestExpectation *expectation = [self expectationWithDescription:@"Feedback upload completes"];

    BugSplatCrashMetadata *metadata = [[BugSplatCrashMetadata alloc] init];
    metadata.database = @"testdb";
    metadata.applicationName = @"TestApp";
    metadata.applicationVersion = @"1.0.0";

    [self.uploadService uploadFeedback:@"Bug"
                           description:@"Desc"
                           attachments:nil
                              metadata:metadata
                            completion:^(BugSplatFeedbackResult * _Nullable result, NSError * _Nullable error) {
        XCTAssertNil(error);
        XCTAssertNotNil(result);
        XCTAssertEqualObjects(result.crashId, @987654);
        XCTAssertEqualObjects(result.infoUrl, @"https://app.bugsplat.com/v2/crash?id=987654");
        [expectation fulfill];
    }];

    [self waitForExpectationsWithTimeout:5.0 handler:nil];
}

- (void)testUploadFeedback_SurfacesStringEncodedCrashId
{
    NSDictionary *presignedResponse = @{@"url": @"https://s3.example.com/test"};
    NSData *presignedData = [NSJSONSerialization dataWithJSONObject:presignedResponse options:0 error:nil];
    [self.mockSession queueResponseWithData:presignedData
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];
    [self.mockSession queueResponseWithData:nil
                                   response:[MockURLSession responseWithStatusCode:200]
                                      error:nil];
    // Tolerate a crashId delivered as a JSON string
    NSDictionary *commitResponse = @{@"status": @"success", @"crashId": @"42"};
    NSData *commitData = [NSJSONSerialization dataWithJSONObject:commitResponse options:0 error:nil];
    [self.mockSession queueResponseWithData:commitData
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];

    XCTestExpectation *expectation = [self expectationWithDescription:@"Feedback upload completes"];

    BugSplatCrashMetadata *metadata = [[BugSplatCrashMetadata alloc] init];
    metadata.database = @"testdb";
    metadata.applicationName = @"TestApp";
    metadata.applicationVersion = @"1.0.0";

    [self.uploadService uploadFeedback:@"Bug"
                           description:@"Desc"
                           attachments:nil
                              metadata:metadata
                            completion:^(BugSplatFeedbackResult * _Nullable result, NSError * _Nullable error) {
        XCTAssertNil(error);
        XCTAssertNotNil(result);
        XCTAssertEqualObjects(result.crashId, @42);
        [expectation fulfill];
    }];

    [self waitForExpectationsWithTimeout:5.0 handler:nil];
}

- (void)testUploadFeedback_IgnoresNonNumericStringCrashId
{
    NSDictionary *presignedResponse = @{@"url": @"https://s3.example.com/test"};
    NSData *presignedData = [NSJSONSerialization dataWithJSONObject:presignedResponse options:0 error:nil];
    [self.mockSession queueResponseWithData:presignedData
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];
    [self.mockSession queueResponseWithData:nil
                                   response:[MockURLSession responseWithStatusCode:200]
                                      error:nil];
    // A malformed (non-numeric) crashId must not be surfaced as a bogus @0.
    NSDictionary *commitResponse = @{@"status": @"success",
                                     @"crashId": @"not-a-number",
                                     @"infoUrl": @"https://app.bugsplat.com/v2/crash"};
    NSData *commitData = [NSJSONSerialization dataWithJSONObject:commitResponse options:0 error:nil];
    [self.mockSession queueResponseWithData:commitData
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];

    XCTestExpectation *expectation = [self expectationWithDescription:@"Feedback upload completes"];

    BugSplatCrashMetadata *metadata = [[BugSplatCrashMetadata alloc] init];
    metadata.database = @"testdb";
    metadata.applicationName = @"TestApp";
    metadata.applicationVersion = @"1.0.0";

    [self.uploadService uploadFeedback:@"Bug"
                           description:@"Desc"
                           attachments:nil
                              metadata:metadata
                            completion:^(BugSplatFeedbackResult * _Nullable result, NSError * _Nullable error) {
        XCTAssertNil(error);
        XCTAssertNotNil(result);
        XCTAssertNil(result.crashId, @"A non-numeric string crashId should be dropped, not parsed to @0");
        XCTAssertEqualObjects(result.infoUrl, @"https://app.bugsplat.com/v2/crash");
        [expectation fulfill];
    }];

    [self waitForExpectationsWithTimeout:5.0 handler:nil];
}

- (void)testUploadFeedback_SendsAttributesInCommitRequest
{
    NSDictionary *presignedResponse = @{@"url": @"https://s3.example.com/test"};
    NSData *presignedData = [NSJSONSerialization dataWithJSONObject:presignedResponse options:0 error:nil];
    [self.mockSession queueResponseWithData:presignedData
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];
    [self.mockSession queueResponseWithData:nil
                                   response:[MockURLSession responseWithStatusCode:200]
                                      error:nil];
    [self.mockSession queueResponseWithData:[@"{}" dataUsingEncoding:NSUTF8StringEncoding]
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];

    XCTestExpectation *expectation = [self expectationWithDescription:@"Feedback upload completes"];

    BugSplatCrashMetadata *metadata = [[BugSplatCrashMetadata alloc] init];
    metadata.database = @"testdb";
    metadata.applicationName = @"TestApp";
    metadata.applicationVersion = @"1.0.0";
    metadata.attributes = @{@"category": @"Bug"};

    [self.uploadService uploadFeedback:@"Bug"
                           description:@"Desc"
                           attachments:nil
                              metadata:metadata
                            completion:^(BugSplatFeedbackResult * _Nullable result, NSError * _Nullable error) {
        [expectation fulfill];
    }];

    [self waitForExpectationsWithTimeout:5.0 handler:nil];

    // The commit request (3rd request) should carry the attributes as a JSON form field
    MockURLSessionRequest *commitRequest = self.mockSession.recordedRequests[2];
    NSString *bodyString = [[NSString alloc] initWithData:commitRequest.request.HTTPBody encoding:NSUTF8StringEncoding];
    XCTAssertTrue([bodyString containsString:@"attributes"]);
    XCTAssertTrue([bodyString containsString:@"category"]);
    XCTAssertTrue([bodyString containsString:@"Bug"]);
}

#pragma mark - Environment

/// The commit request's body for a crash uploaded with the given environment.
- (NSString *)commitBodyForCrashWithEnvironment:(NSString *)environment
{
    [self.mockSession queueResponseWithData:[@"{\"url\": \"https://s3.example.com/test\"}" dataUsingEncoding:NSUTF8StringEncoding]
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];
    [self.mockSession queueResponseWithData:nil
                                   response:[MockURLSession responseWithStatusCode:200]
                                      error:nil];
    [self.mockSession queueResponseWithData:[@"{}" dataUsingEncoding:NSUTF8StringEncoding]
                                   response:[MockURLSession jsonResponseWithStatusCode:200]
                                      error:nil];

    BugSplatCrashMetadata *metadata = [[BugSplatCrashMetadata alloc] init];
    metadata.environment = environment;

    XCTestExpectation *expectation = [self expectationWithDescription:@"Upload completes"];
    [self.uploadService uploadCrashReport:[@"crash" dataUsingEncoding:NSUTF8StringEncoding]
                            crashFilename:@"crash.crashlog"
                              attachments:nil
                                 metadata:metadata
                               completion:^(BOOL success, NSError *error, NSString *infoUrl, NSNumber *crashId) {
        XCTAssertTrue(success);
        [expectation fulfill];
    }];
    [self waitForExpectationsWithTimeout:5.0 handler:nil];

    MockURLSessionRequest *commitRequest = self.mockSession.recordedRequests[2];
    return [[NSString alloc] initWithData:commitRequest.request.HTTPBody encoding:NSUTF8StringEncoding];
}

- (void)testUploadCrashReport_SendsEnvironmentInCommitRequest
{
    NSString *body = [self commitBodyForCrashWithEnvironment:@"iOS 1.2.3 (1A2) arm64"];
    XCTAssertTrue([body containsString:@"name=\"environment\"\r\n\r\niOS 1.2.3 (1A2) arm64\r\n"]);
}

- (void)testUploadCrashReport_OmitsEnvironmentWhenReportHasNone
{
    NSString *body = [self commitBodyForCrashWithEnvironment:nil];
    XCTAssertFalse([body containsString:@"name=\"environment\""]);
}

@end
