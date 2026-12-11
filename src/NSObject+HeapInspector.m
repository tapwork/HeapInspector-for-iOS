//
//  NSObject+HeapInspector.m
//
//  Created by Christian Menschel on 06.08.14.
//  Copyright (c) 2014 tapwork. All rights reserved.
//
#import <UIKit/UIKit.h>
#import <os/lock.h>
#import <pthread.h>
#import <Foundation/Foundation.h>
#import "NSObject+HeapInspector.h"
#import <objc/runtime.h>
#import <objc/message.h>
#include <execinfo.h>
#include <dlfcn.h>
#include <unistd.h>

static NSCache *kPointerSymbolCache = nil;
static bool kRecordBacktrace = false;
static CFMutableDictionaryRef backtraceDict = NULL;
static CFMutableSetRef ignoreObjectsForRecord = NULL;
static os_unfair_lock backtraceDictLock = OS_UNFAIR_LOCK_INIT;
static os_unfair_lock ignoreObjectRecordingDictLock = OS_UNFAIR_LOCK_INIT;
// Set while this thread works on the recorder's own containers. The retain/release/dealloc
// hooks that fire for those containers must not record: os_unfair_lock is not recursive.
static __thread bool isInsideRecorder = false;
static bool isRecording;
static CFArrayRef recordClassPrefixes = NULL;
static inline void recordAndRegisterIfPossible(id obj, char *name);
static inline void setObjectIgnoringRecord(id obj);
static inline bool isObjectIgnoringRecord(id obj);

static inline void SwizzleInstanceMethod(Class c, SEL origSEL, SEL newSEL)
{
    Method origMethod = class_getInstanceMethod(c, origSEL);
    Method newMethod = class_getInstanceMethod(c, newSEL);
    
    if (class_addMethod(c, origSEL, method_getImplementation(newMethod), method_getTypeEncoding(origMethod))) {
        class_replaceMethod(c, newSEL, method_getImplementation(origMethod), method_getTypeEncoding(newMethod));
    } else {
        method_exchangeImplementations(origMethod, newMethod);
    }
}

// Swizzling a method the class only inherits would exchange it with the hook of the superclass:
// both hooks then call each other forever.
static inline void SwizzleInstanceMethodIfOverridden(Class c, SEL origSEL, SEL newSEL)
{
    Method method = class_getInstanceMethod(c, origSEL);
    if (method && method != class_getInstanceMethod(class_getSuperclass(c), origSEL)) {
        SwizzleInstanceMethod(c, origSEL, newSEL);
    }
}

static inline void SwizzleClassMethod(Class c, SEL origSEL, SEL newSEL)
{
    Method origMethod = class_getClassMethod(c, origSEL);
    Method newMethod = class_getClassMethod(c, newSEL);
    // Class methods live in the meta class
    c = object_getClass(c);

    if (class_addMethod(c, origSEL, method_getImplementation(newMethod), method_getTypeEncoding(origMethod))) {
        class_replaceMethod(c, newSEL, method_getImplementation(origMethod), method_getTypeEncoding(newMethod));
    } else {
        method_exchangeImplementations(origMethod, newMethod);
    }
}

static inline CFStringRef createCFString(const char *cStr)
{
    return CFStringCreateWithCString(NULL, cStr, kCFStringEncodingUTF8);
}

static inline void* createBacktrace(void)
{
    CFMutableArrayRef stack = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks);
    void *frames[1024];
    int bt_size;
    bt_size = backtrace(frames, sizeof(frames) / sizeof(frames[0]));
    for (int i = 4; i < bt_size; i++) {
        void *pointer = frames[i];
        if (pointer) {
            NSValue *bytes = [NSValue valueWithPointer:pointer];
            setObjectIgnoringRecord(bytes);
            CFArrayAppendValue(stack, bytes);
        }
    }

    return stack;
}

static inline void registerBacktraceForObject(void *obj, char *type)
{
    if (!kRecordBacktrace || isInsideRecorder) {
        return;
    }
    isInsideRecorder = true;

    // Build the entry before taking the lock
    CFStringRef cfType = createCFString(type);
    CFMutableDictionaryRef item = CFDictionaryCreateMutable(NULL,
                                                            0,
                                                            &kCFTypeDictionaryKeyCallBacks,
                                                            &kCFTypeDictionaryValueCallBacks);
    CFDictionarySetValue(item, CFSTR("type"), cfType);
    CFRelease(cfType);
    CFArrayRef backtraceStack = createBacktrace();
    if (CFArrayGetCount(backtraceStack) > 0) {
        CFDictionarySetValue(item, CFSTR("last_frame"), CFArrayGetValueAtIndex(backtraceStack, 0));
        CFDictionarySetValue(item, CFSTR("all_frames"), backtraceStack);
    }
    CFRelease(backtraceStack);

    os_unfair_lock_lock(&backtraceDictLock);
    if (!backtraceDict) {
        // Keyed by the object's address: not retained, removed in dealloc
        backtraceDict = CFDictionaryCreateMutable(NULL,
                                                  0,
                                                  NULL,
                                                  &kCFTypeDictionaryValueCallBacks);
    }
    CFMutableArrayRef history = (CFMutableArrayRef)CFDictionaryGetValue(backtraceDict, obj);
    if (!history) {
        history = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks);
        CFDictionarySetValue(backtraceDict, obj, history);
        CFRelease(history);
    }
    CFArrayAppendValue(history, item);
    os_unfair_lock_unlock(&backtraceDictLock);

    CFRelease(item);
    isInsideRecorder = false;
}

// Forgets everything recorded for the address of a dying object,
// so that the next object at the same address starts with an empty history.
static inline void removeRecordsForObject(void *obj)
{
    // Core Foundation retains and releases through the hooked methods as well
    bool wasInsideRecorder = isInsideRecorder;
    isInsideRecorder = true;

    CFTypeRef history = NULL;
    os_unfair_lock_lock(&backtraceDictLock);
    if (backtraceDict) {
        history = CFDictionaryGetValue(backtraceDict, obj);
        if (history) {
            CFRetain(history);
            CFDictionaryRemoveValue(backtraceDict, obj);
        }
    }
    os_unfair_lock_unlock(&backtraceDictLock);

    os_unfair_lock_lock(&ignoreObjectRecordingDictLock);
    if (ignoreObjectsForRecord) {
        CFSetRemoveValue(ignoreObjectsForRecord, obj);
    }
    os_unfair_lock_unlock(&ignoreObjectRecordingDictLock);

    if (history) {
        // Released outside the lock: the frames in it die here and come back into this function
        CFRelease(history);
    }
    isInsideRecorder = wasInsideRecorder;
}

static inline void cleanup(void)
{
    os_unfair_lock_lock(&backtraceDictLock);
    CFMutableDictionaryRef recorded = backtraceDict;
    backtraceDict = NULL;
    os_unfair_lock_unlock(&backtraceDictLock);

    if (recorded) {
        bool wasInsideRecorder = isInsideRecorder;
        isInsideRecorder = true;
        CFRelease(recorded);
        isInsideRecorder = wasInsideRecorder;
    }
    [kPointerSymbolCache removeAllObjects];
}

bool canRecordObject(id obj)
{
    if ([obj isProxy]) {
        // NSProxy sub classes will cause crash when calling class_getName on its class
        return false;
    }

    Class cls = object_getClass(obj);
    bool ignoreRecord = isObjectIgnoringRecord(obj);
    if (ignoreRecord) {
        return false;
    }
    
    bool canRecord = true;
    const char *name = class_getName(cls);
    if (!name || strcmp(name, "NSAutoreleasePool") == 0) {
        return false;
    }

    if (recordClassPrefixes) {
        CFStringRef className = createCFString(name);
        if (!className) {
            return false;
        }
        for (int i = 0; i < CFArrayGetCount(recordClassPrefixes); i++) {
            CFStringRef prefix = CFArrayGetValueAtIndex(recordClassPrefixes, i);
            canRecord = CFStringHasPrefix(className, prefix);
            if (canRecord) {
                break;
            }
        }
        CFRelease(className);
    }

    return canRecord;
}

static inline void recordAndRegisterIfPossible(id obj, char *name)
{
    if (isRecording && !isInsideRecorder && canRecordObject(obj)) {
        registerBacktraceForObject(obj, name);
    }
}

static inline bool isObjectIgnoringRecord(id obj)
{
    os_unfair_lock_lock(&ignoreObjectRecordingDictLock);
    bool ignore = false;
    if (obj && ignoreObjectsForRecord) {
        ignore = CFSetContainsValue(ignoreObjectsForRecord, obj);
    }
    
    os_unfair_lock_unlock(&ignoreObjectRecordingDictLock);

    return ignore;
}

static inline void setObjectIgnoringRecord(id obj)
{
    os_unfair_lock_lock(&ignoreObjectRecordingDictLock);

    if (!ignoreObjectsForRecord) {
        ignoreObjectsForRecord = CFSetCreateMutable(NULL, 0, NULL);
    }
    CFSetAddValue(ignoreObjectsForRecord, obj);
    
    os_unfair_lock_unlock(&ignoreObjectRecordingDictLock);
}

#pragma mark - Overriding ARC

// The compiler turns a plain retain/release message into a call of objc_retain()/objc_release(),
// the very functions we replace here: they would call themselves forever.
// So these go through objc_msgSend by hand.
static inline id messageRetain(id value)
{
    return ((id (*)(id, SEL))objc_msgSend)(value, @selector(retain));
}

static inline void messageRelease(id value)
{
    ((void (*)(id, SEL))objc_msgSend)(value, @selector(release));
}

static inline id messageAutorelease(id value)
{
    return ((id (*)(id, SEL))objc_msgSend)(value, @selector(autorelease));
}

// SEE more http://clang.llvm.org/docs/AutomaticReferenceCounting.html
// or http://clang.llvm.org/doxygen/structclang_1_1CodeGen_1_1ARCEntrypoints.html
id objc_retain(id value)
{
    messageRetain(value);
    
    return value;
}

id objc_storeStrong(id *object, id value)
{
    if (value) {
        recordAndRegisterIfPossible(value,"storeStrong");
    }
    value = messageRetain(value);
    id oldValue = *object;
    *object = value;
    messageRelease(oldValue);
    return value;
}

id objc_retainBlock(id value)
{
    if (value) {
        recordAndRegisterIfPossible(value,"retainBlock");
    }
    return [value copy];
}

id objc_release(id value)
{
    messageRelease(value);
    
    return value;
}

id objc_retainAutorelease(id value)
{
    if (value) {
        recordAndRegisterIfPossible(value,"retainAutorelease");
    }
    messageRetain(value);
    messageAutorelease(value);
    
    return value;
}

#pragma mark - NSObject Category

@implementation NSObject (HeapInspector)

+ (id)tw_alloc
{
    bool canRec = (isRecording && !isInsideRecorder && canRecordObject(self));
    id obj = [self tw_alloc];
    if (canRec) {
        registerBacktraceForObject(obj, "alloc");
    }

    return obj;
}

- (void)tw_dealloc
{
    removeRecordsForObject(self);
    [self tw_dealloc];
}

- (id)tw_retain
{
    recordAndRegisterIfPossible(self,"retain");
    return [self tw_retain];
}

- (oneway void)tw_release
{
    recordAndRegisterIfPossible(self,"release");
    [self tw_release];
}

#pragma mark - NSObject generated properties


#pragma mark - Public methods

+ (void)addClassPrefixesToRecord:(NSArray *)prefixes
{
    @synchronized(self) {
        if ([prefixes count] > 0) {
            if (recordClassPrefixes) {
                NSMutableSet *existing = [NSMutableSet setWithArray:(__bridge NSArray*)recordClassPrefixes];
                [existing addObjectsFromArray:prefixes];
                recordClassPrefixes = (__bridge CFArrayRef)[[existing allObjects] copy];
            } else {
                recordClassPrefixes = (__bridge CFArrayRef)[prefixes copy];
            }
        }
    }
}

+ (void)removeAllClassPrefixesToRecord
{
    recordClassPrefixes = NULL;
}

+ (void)setRecordBacktrace:(BOOL)recordBacktrace
{
    if (recordBacktrace) {
        kRecordBacktrace = true;
    } else {
        kRecordBacktrace = false;
    }
}

+ (void)beginSnapshot
{
    isRecording = true;
    cleanup();
}

+ (void)endSnapshot
{
    isRecording = false;
    os_unfair_lock_lock(&ignoreObjectRecordingDictLock);
    CFMutableSetRef ignored = ignoreObjectsForRecord;
    ignoreObjectsForRecord = NULL;
    os_unfair_lock_unlock(&ignoreObjectRecordingDictLock);
    if (ignored) {
        CFRelease(ignored);
    }
}

+ (BOOL)isSnapshotRecording
{
    return isRecording;
}

+ (void)resumeSnapshot
{
    isRecording = true;
}

+ (NSArray *)referenceHistoryForObject:(id)obj
{
    if (!obj) {
        return nil;
    }
    // A copy: the recorder keeps appending to the stored history on any thread
    CFArrayRef history = NULL;
    bool wasInsideRecorder = isInsideRecorder;
    isInsideRecorder = true;
    os_unfair_lock_lock(&backtraceDictLock);
    if (backtraceDict) {
        CFArrayRef storedHistory = CFDictionaryGetValue(backtraceDict, obj);
        if (storedHistory) {
            history = CFArrayCreateCopy(NULL, storedHistory);
        }
    }
    os_unfair_lock_unlock(&backtraceDictLock);
    isInsideRecorder = wasInsideRecorder;

    return [(NSArray *)history autorelease];
}

+ (NSString *)symbolForPointerValue:(NSValue *)pointerValue
{
    if (pointerValue == NULL) {
        return nil;
    }
    void *pointer = [pointerValue pointerValue];
    if ([kPointerSymbolCache objectForKey:pointerValue]) {
        return [kPointerSymbolCache objectForKey:pointerValue];
    }
    if (!kPointerSymbolCache) {
        kPointerSymbolCache = [[NSCache alloc] init];
    }
    Dl_info sub_info;
    dladdr(pointer, &sub_info);
    NSString *symbol = [NSString stringWithUTF8String:sub_info.dli_sname];

    if (symbol) {
        [kPointerSymbolCache setObject:symbol forKey:pointerValue];
    }

    return symbol;
}

+ (void)startSwizzle
{
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        SwizzleClassMethod([self class], NSSelectorFromString(@"alloc"), @selector(tw_alloc));
        SwizzleInstanceMethod([self class], NSSelectorFromString(@"dealloc"), @selector(tw_dealloc));
        SwizzleInstanceMethod([self class], NSSelectorFromString(@"retain"), @selector(tw_retain));
        SwizzleInstanceMethod(self, NSSelectorFromString(@"release"), @selector(tw_release));
        
        // Old UIKit versions bring their own retain/release for these two.
        // Where they only inherit NSObject's, the hooks above already cover them.
        SwizzleInstanceMethodIfOverridden([UIView class], NSSelectorFromString(@"retain"), NSSelectorFromString(@"tw_viewRetain"));
        SwizzleInstanceMethodIfOverridden([UIView class], NSSelectorFromString(@"release"), NSSelectorFromString(@"tw_viewRelease"));
        SwizzleInstanceMethodIfOverridden([UIViewController class], NSSelectorFromString(@"retain"), NSSelectorFromString(@"tw_viewControllerRetain"));
        SwizzleInstanceMethodIfOverridden([UIViewController class], NSSelectorFromString(@"release"), NSSelectorFromString(@"tw_viewControllerRelease"));
    });
}

@end

#pragma mark - UIResponder categories & Swizzling

//
// Own selectors per class: a tw_retain here would shadow the one of NSObject,
// and NSObject's hook would end up calling this one instead of the original.
//
@implementation UIView (HeapInspector)

- (id)tw_viewRetain
{
    recordAndRegisterIfPossible(self,"retain");
    return [self tw_viewRetain];
}

- (oneway void)tw_viewRelease
{
    recordAndRegisterIfPossible(self,"release");
    [self tw_viewRelease];
}

@end

@implementation UIViewController (HeapInspector)

- (id)tw_viewControllerRetain
{
    recordAndRegisterIfPossible(self,"retain");
    return [self tw_viewControllerRetain];
}

- (oneway void)tw_viewControllerRelease
{
    recordAndRegisterIfPossible(self,"release");
    [self tw_viewControllerRelease];
}

@end
