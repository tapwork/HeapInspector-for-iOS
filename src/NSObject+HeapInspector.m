//
//  NSObject+HeapInspector.m
//
//  Created by Christian Menschel on 06.08.14.
//  Copyright (c) 2014 tapwork. All rights reserved.
//

#import "NSObject+HeapInspector.h"
#import "HINSPRecorder.h"
#include <dlfcn.h>

void HINSPLinkObjectCategory(void)
{
}

@implementation NSObject (HeapInspector)

+ (NSCache *)hinsp_symbolCache
{
    static NSCache *cache = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [[NSCache alloc] init];
    });
    return cache;
}

+ (void)addClassPrefixesToRecord:(NSArray *)prefixes
{
    HINSPRecorderAddClassPrefixes((__bridge CFArrayRef)prefixes);
}

+ (void)removeAllClassPrefixesToRecord
{
    HINSPRecorderRemoveAllClassPrefixes();
}

+ (void)setRecordBacktrace:(BOOL)recordBacktrace
{
    HINSPRecorderSetRecordsBacktraces(recordBacktrace);
}

+ (void)beginSnapshot
{
    [[self hinsp_symbolCache] removeAllObjects];
    HINSPRecorderBegin();
}

+ (void)endSnapshot
{
    HINSPRecorderEnd();
}

+ (BOOL)isSnapshotRecording
{
    return HINSPRecorderIsRecording();
}

+ (void)resumeSnapshot
{
    HINSPRecorderResume();
}

+ (NSArray *)referenceHistoryForObject:(__unsafe_unretained id)obj
{
    return CFBridgingRelease(HINSPRecorderCopyHistory((__bridge const void *)obj));
}

+ (NSString *)symbolForPointerValue:(NSValue *)pointerValue
{
    if (!pointerValue) {
        return nil;
    }
    NSCache *cache = [self hinsp_symbolCache];
    NSString *symbol = [cache objectForKey:pointerValue];
    if (symbol) {
        return symbol;
    }
    // The recorder stores the frames as numbers
    void *pointer = NULL;
    if ([pointerValue isKindOfClass:[NSNumber class]]) {
        pointer = (void *)(uintptr_t)[(NSNumber *)pointerValue unsignedLongLongValue];
    } else {
        pointer = [pointerValue pointerValue];
    }
    Dl_info info;
    if (pointer && dladdr(pointer, &info) != 0 && info.dli_sname) {
        symbol = [NSString stringWithUTF8String:info.dli_sname];
    }
    if (symbol) {
        [cache setObject:symbol forKey:pointerValue];
    }

    return symbol;
}

+ (void)startSwizzle
{
    HINSPRecorderInstallHooks();
}

@end
