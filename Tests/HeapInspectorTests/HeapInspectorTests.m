//
//  HeapInspectorExampleTests.m
//  HeapInspectorExampleTests
//
//  Created by Christian Menschel on 20.08.14.
//  Copyright (c) 2014 tapwork. All rights reserved.
//

#import <XCTest/XCTest.h>
#import <objc/runtime.h>
#import <HeapInspector/HINSPDebug.h>
#import <HeapInspector/HINSPHeapStackInspector.h>
#import <HeapInspector/NSObject+HeapInspector.h>
#import <UIKit/UIKit.h>

@interface HINSPDebug (TestOverridden)
- (void)beginRecord;
@end

@interface HINSPTestProbe : NSObject
@end

@implementation HINSPTestProbe
@end

// Stands for a class of the app, found by its prefix
@interface RMTestViewController : UIViewController
@end

@implementation RMTestViewController
@end

@interface HeapInspectorTests : XCTestCase

@property (nonatomic) UITableView *tableView;
@property (nonatomic) UIViewController *controller;
@property (nonatomic) HINSPTestProbe *probe;

@end

@implementation HeapInspectorTests

- (void)setUp {
    [super setUp];
    [HINSPDebug start];
    [HINSPDebug recordBacktraces:NO];
}

- (void)tearDown
{
    [HINSPDebug stop];
    [super tearDown];
}

- (void)testRecordAll
{
    [HINSPDebug addClassPrefixesToRecord:@[@"UI"]];
    [[HINSPDebug new] beginRecord];
    self.tableView = [[UITableView alloc] init];
    NSArray *recordedObjects = [[HINSPHeapStackInspector recordedHeap] allObjects];
    XCTAssertTrue(([recordedObjects count] > 1), @"Recorded objects must be greater than one");
}

- (void)testRecordBacktrace
{
    [HINSPDebug addClassPrefixesToRecord:@[@"UITableView"]];
    [[HINSPDebug new] beginRecord];
    [HINSPDebug recordBacktraces:YES];
    self.tableView = [[UITableView alloc] init];
    NSArray *refHistory = [NSObject referenceHistoryForObject:self.tableView];
    XCTAssertTrue(([refHistory count] > 1), @"Backtrace objects must be greater than one");
}

- (void)testRecordSpecificClass
{
    [HINSPDebug addClassPrefixesToRecord:@[@"RM"]];
    [[HINSPDebug new] beginRecord];
    self.controller = [[RMTestViewController alloc] init];
    NSArray *recordedObjects = [[HINSPHeapStackInspector recordedHeap] allObjects];
    XCTAssertTrue(([recordedObjects count] == 1), @"Recorded objects must be one");
}

- (void)testRecordMultiplePrefixes
{
    [HINSPDebug addClassPrefixesToRecord:@[@"HINSPTestProbe", @"RM"]];
    [[HINSPDebug new] beginRecord];
    self.controller = [[RMTestViewController alloc] init];
    self.probe = [[HINSPTestProbe alloc] init];
    NSArray *recordedObjects = [[HINSPHeapStackInspector recordedHeap] allObjects];
    XCTAssertTrue(([recordedObjects count] == 2), @"Recorded objects must be 2");
}

- (void)testAddRecordMultiplePrefixesAfter
{
    [HINSPDebug addClassPrefixesToRecord:@[@"RM"]];
    [[HINSPDebug new] beginRecord];
    [HINSPDebug addClassPrefixesToRecord:@[@"HINSPTestProbe"]];
    self.controller = [[RMTestViewController alloc] init];
    self.probe = [[HINSPTestProbe alloc] init];
    NSArray *recordedObjects = [[HINSPHeapStackInspector recordedHeap] allObjects];
    XCTAssertTrue(([recordedObjects count] == 2), @"Recorded objects must be 2");
}

- (void)testHistoryIsForgottenWhenTheObjectDies
{
    [HINSPDebug addClassPrefixesToRecord:@[@"HINSPTestProbe"]];
    [[HINSPDebug new] beginRecord];
    [HINSPDebug recordBacktraces:YES];
    __unsafe_unretained id deadProbe = nil;
    @autoreleasepool {
        HINSPTestProbe *probe = [[HINSPTestProbe alloc] init];
        deadProbe = probe;
        XCTAssertTrue([[NSObject referenceHistoryForObject:probe] count] > 0, @"A living object has a history");
    }
    // Only the address is looked up: the next object allocated there must not inherit the history
    XCTAssertNil([NSObject referenceHistoryForObject:deadProbe], @"A dead object must not leave a history behind");
}

- (void)testHistoryIsASnapshot
{
    [HINSPDebug addClassPrefixesToRecord:@[@"HINSPTestProbe"]];
    [[HINSPDebug new] beginRecord];
    [HINSPDebug recordBacktraces:YES];
    HINSPTestProbe *probe = [[HINSPTestProbe alloc] init];
    NSArray *before = [NSObject referenceHistoryForObject:probe];
    NSUInteger countBefore = [before count];
    NSArray *holders = @[probe, probe, probe];
    XCTAssertEqual([before count], countBefore, @"A returned history must not grow afterwards");
    XCTAssertTrue([[NSObject referenceHistoryForObject:probe] count] > countBefore, @"New retains are recorded");
    XCTAssertNotNil(holders);
}

- (void)testDeepStackIsRecordedWithoutOverflow
{
    [HINSPDebug addClassPrefixesToRecord:@[@"HINSPTestProbe"]];
    [[HINSPDebug new] beginRecord];
    [HINSPDebug recordBacktraces:YES];
    // Deeper than the 1024 frames the recorder keeps
    NSArray *history = [self historyOfProbeCreatedAtDepth:3000];
    NSArray *frames = [history firstObject][@"all_frames"];
    XCTAssertTrue([frames count] > 0);
    XCTAssertTrue([frames count] <= 1024, @"No more frames than the buffer holds");
}

- (NSArray *)historyOfProbeCreatedAtDepth:(NSUInteger)depth
{
    if (depth > 0) {
        NSArray *history = [self historyOfProbeCreatedAtDepth:depth - 1];
        return history ?: @[];
    }
    HINSPTestProbe *probe = [[HINSPTestProbe alloc] init];
    return [NSObject referenceHistoryForObject:probe];
}

- (void)testRecordingTwiceInARowWithoutPrefixes
{
    // No prefix: everything is recorded, also the recorder's own containers when they are released
    for (NSUInteger run = 0; run < 2; run++) {
        [NSObject beginSnapshot];
        [HINSPDebug recordBacktraces:YES];
        @autoreleasepool {
            for (NSUInteger i = 0; i < 50; i++) {
                HINSPTestProbe *probe = [[HINSPTestProbe alloc] init];
                XCTAssertTrue([[NSObject referenceHistoryForObject:probe] count] > 0);
            }
        }
        [NSObject endSnapshot];
    }
}

- (void)testLastFrameIsTheCaller
{
    [HINSPDebug addClassPrefixesToRecord:@[@"HINSPTestProbe"]];
    [[HINSPDebug new] beginRecord];
    [HINSPDebug recordBacktraces:YES];
    HINSPTestProbe *probe = [[HINSPTestProbe alloc] init];
    NSDictionary *entry = [[NSObject referenceHistoryForObject:probe] firstObject];
    XCTAssertEqualObjects(entry[@"type"], @"alloc");
    NSArray *types = [[NSObject referenceHistoryForObject:probe] valueForKey:@"type"];
    XCTAssertEqual([[types filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"SELF == 'alloc'"]] count], 1u,
                   @"One entry per allocation: %@", types);
    // Neither the recorder nor the Objective-C runtime, but the code that asked for the object
    // Compared by address: an optimized build has no symbol names for its methods
    uintptr_t frame = (uintptr_t)[entry[@"last_frame"] unsignedLongLongValue];
    uintptr_t thisMethod = (uintptr_t)class_getMethodImplementation([self class], _cmd);
    XCTAssertTrue(frame > thisMethod && frame < thisMethod + 4096,
                  @"%@", [NSObject symbolForPointerValue:entry[@"last_frame"]]);
}

- (void)testProxiesAreNotRecorded
{
    XCTAssertTrue(canRecordObject([[HINSPTestProbe alloc] init]));
    XCTAssertFalse(canRecordObject([NSProxy alloc]));
    XCTAssertFalse(canRecordObject(nil));
}

- (void)testSymbolOfAnUnknownAddressIsNil
{
    XCTAssertNil([NSObject symbolForPointerValue:@1]);
    XCTAssertNil([NSObject symbolForPointerValue:[NSValue valueWithPointer:(void *)1]]);
    XCTAssertNotNil([NSObject symbolForPointerValue:[NSValue valueWithPointer:(void *)&NSLog]]);
}

- (void)testDebugWindowBelongsToAScene
{
    if ([UIApplication sharedApplication].connectedScenes.count == 0) {
        XCTSkip(@"Needs a host app: the package's tests run without one");
    }
    HINSPDebug *debug = [HINSPDebug new];
    UIWindow *window = [debug valueForKey:@"window"];
    XCTAssertNotNil(window);
    XCTAssertNotNil(window.windowScene, @"Without a scene the window never shows in a scene based app");
    XCTAssertFalse(window.hidden);
}

@end
