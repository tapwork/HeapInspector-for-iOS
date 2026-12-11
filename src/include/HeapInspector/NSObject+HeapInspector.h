//
//  NSObject+HeapInspector.h
//
//  Created by Christian Menschel on 06.08.14.
//  Copyright (c) 2014 tapwork. All rights reserved.
//

#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif
extern bool canRecordObject(id obj);
#ifdef __cplusplus
}
#endif

@interface NSObject (HeapInspector)

+ (void)addClassPrefixesToRecord:(NSArray *)prefixes;
+ (void)removeAllClassPrefixesToRecord;

+ (void)beginSnapshot;
+ (void)endSnapshot;
+ (BOOL)isSnapshotRecording;
+ (void)resumeSnapshot;
/// Only the address of the object is used, it is not retained.
+ (NSArray *)referenceHistoryForObject:(__unsafe_unretained id)obj;
+ (NSString *)symbolForPointerValue:(NSValue *)pointerValue;
+ (void)startSwizzle;

// Default is NO, because it is a large performance impact recording the backtrace for each retain/release
+ (void)setRecordBacktrace:(BOOL)recordBacktrace;

@end
