//
//  HINSPRecorder.c
//
//  Created by Christian Menschel on 06.08.14.
//  Copyright (c) 2014 tapwork. All rights reserved.
//

#include "HINSPRecorder.h"
#include <objc/runtime.h>
#include <objc/message.h>
#include <os/lock.h>
#include <dispatch/dispatch.h>
#include <mach-o/getsect.h>
#include <mach-o/loader.h>
#include <execinfo.h>
#include <dlfcn.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

// Everything that can be on the stack when a backtrace is taken lives in its own section,
// so these frames can be told apart from the caller's without counting them:
// how many there are depends on what the compiler inlines.
#define HINSP_SECTION "__hinsp_rec"
#define HINSP_RECORDER_CODE __attribute__((section("__TEXT," HINSP_SECTION ",regular,pure_instructions")))

#define HINSP_MAX_FRAMES 1024

static atomic_bool isRecording = false;
static atomic_bool recordsBacktraces = false;

static os_unfair_lock historyLock = OS_UNFAIR_LOCK_INIT;
// Address of the object => CFMutableArray of entries. The address is not retained
// and removed when the object dies.
static CFMutableDictionaryRef histories = NULL;

static os_unfair_lock prefixLock = OS_UNFAIR_LOCK_INIT;
static char **classPrefixes = NULL;
static size_t classPrefixCount = 0;

// Set while this thread works on the recorder's own containers. Core Foundation retains and
// releases them through the hooked methods: those calls must not record, os_unfair_lock is not recursive.
static __thread bool isInsideRecorder = false;

static Class proxyClass = Nil;
static uintptr_t recorderCodeStart = 0, recorderCodeEnd = 0;
static uintptr_t runtimeCodeStart = 0, runtimeCodeEnd = 0;

#pragma mark - Which objects

bool HINSPRecorderCanRecordObject(const void *object)
{
    if (!object) {
        return false;
    }
    Class cls = object_getClass((id)object);
    if (!cls) {
        return false;
    }
    // Proxies forward whatever they are asked: stay away from them
    for (Class c = cls; c; c = class_getSuperclass(c)) {
        if (c == proxyClass) {
            return false;
        }
    }
    const char *name = class_getName(cls);
    if (!name || strcmp(name, "NSAutoreleasePool") == 0) {
        return false;
    }

    bool canRecord = true;
    os_unfair_lock_lock(&prefixLock);
    if (classPrefixCount > 0) {
        canRecord = false;
        for (size_t i = 0; i < classPrefixCount; i++) {
            if (strncmp(name, classPrefixes[i], strlen(classPrefixes[i])) == 0) {
                canRecord = true;
                break;
            }
        }
    }
    os_unfair_lock_unlock(&prefixLock);

    return canRecord;
}

// The name this function had in the public header before.
// Kept by the linker for those who only reach it through an app, like hosted tests.
__attribute__((used))
bool canRecordObject(id obj)
{
    return HINSPRecorderCanRecordObject(obj);
}

void HINSPRecorderAddClassPrefixes(CFArrayRef prefixes)
{
    if (!prefixes) {
        return;
    }
    CFIndex count = CFArrayGetCount(prefixes);
    for (CFIndex i = 0; i < count; i++) {
        CFStringRef prefix = CFArrayGetValueAtIndex(prefixes, i);
        if (!prefix || CFGetTypeID(prefix) != CFStringGetTypeID() || CFStringGetLength(prefix) == 0) {
            continue;
        }
        CFIndex size = CFStringGetMaximumSizeForEncoding(CFStringGetLength(prefix), kCFStringEncodingUTF8) + 1;
        char *name = malloc((size_t)size);
        if (!name) {
            continue;
        }
        if (!CFStringGetCString(prefix, name, size, kCFStringEncodingUTF8)) {
            free(name);
            continue;
        }

        os_unfair_lock_lock(&prefixLock);
        bool known = false;
        for (size_t j = 0; j < classPrefixCount; j++) {
            if (strcmp(classPrefixes[j], name) == 0) {
                known = true;
                break;
            }
        }
        if (!known) {
            char **grown = realloc(classPrefixes, (classPrefixCount + 1) * sizeof(char *));
            if (grown) {
                classPrefixes = grown;
                classPrefixes[classPrefixCount++] = name;
                name = NULL;
            }
        }
        os_unfair_lock_unlock(&prefixLock);
        free(name);
    }
}

void HINSPRecorderRemoveAllClassPrefixes(void)
{
    os_unfair_lock_lock(&prefixLock);
    char **prefixes = classPrefixes;
    size_t count = classPrefixCount;
    classPrefixes = NULL;
    classPrefixCount = 0;
    os_unfair_lock_unlock(&prefixLock);

    for (size_t i = 0; i < count; i++) {
        free(prefixes[i]);
    }
    free(prefixes);
}

#pragma mark - History

static inline bool isOwnFrame(uintptr_t address)
{
    return (address >= recorderCodeStart && address < recorderCodeEnd) ||
           (address >= runtimeCodeStart && address < runtimeCodeEnd);
}

// The backtrace of the caller, as CFNumbers: they need no allocation on 64 bit.
HINSP_RECORDER_CODE
static CFArrayRef createBacktrace(void)
{
    CFMutableArrayRef stack = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks);
    void *frames[HINSP_MAX_FRAMES];
    int count = backtrace(frames, HINSP_MAX_FRAMES);
    int first = 0;
    // Leave out the recorder itself and the Objective-C runtime that called it
    // (objc_retain, objc_storeStrong, objc_alloc_init, ...)
    while (first < count && isOwnFrame((uintptr_t)frames[first])) {
        first++;
    }
    for (int i = first; i < count; i++) {
        if (!frames[i]) {
            continue;
        }
        int64_t address = (int64_t)(intptr_t)frames[i];
        CFNumberRef number = CFNumberCreate(NULL, kCFNumberSInt64Type, &address);
        if (number) {
            CFArrayAppendValue(stack, number);
            CFRelease(number);
        }
    }

    return stack;
}

HINSP_RECORDER_CODE
static void record(const void *object, const char *type)
{
    if (!atomic_load_explicit(&isRecording, memory_order_relaxed) ||
        !atomic_load_explicit(&recordsBacktraces, memory_order_relaxed) ||
        isInsideRecorder ||
        !HINSPRecorderCanRecordObject(object)) {
        return;
    }
    isInsideRecorder = true;

    // Build the entry before taking the lock
    CFMutableDictionaryRef entry = CFDictionaryCreateMutable(NULL,
                                                             0,
                                                             &kCFTypeDictionaryKeyCallBacks,
                                                             &kCFTypeDictionaryValueCallBacks);
    CFStringRef cfType = CFStringCreateWithCString(NULL, type, kCFStringEncodingUTF8);
    if (cfType) {
        CFDictionarySetValue(entry, CFSTR("type"), cfType);
        CFRelease(cfType);
    }
    CFArrayRef stack = createBacktrace();
    if (CFArrayGetCount(stack) > 0) {
        CFDictionarySetValue(entry, CFSTR("last_frame"), CFArrayGetValueAtIndex(stack, 0));
        CFDictionarySetValue(entry, CFSTR("all_frames"), stack);
    }
    CFRelease(stack);

    os_unfair_lock_lock(&historyLock);
    if (!histories) {
        histories = CFDictionaryCreateMutable(NULL, 0, NULL, &kCFTypeDictionaryValueCallBacks);
    }
    CFMutableArrayRef history = (CFMutableArrayRef)CFDictionaryGetValue(histories, object);
    if (!history) {
        history = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks);
        CFDictionarySetValue(histories, object, history);
        CFRelease(history);
    }
    CFArrayAppendValue(history, entry);
    os_unfair_lock_unlock(&historyLock);

    CFRelease(entry);
    isInsideRecorder = false;
}

// Forgets the history of a dying object, so that the next object
// at the same address starts with an empty one.
HINSP_RECORDER_CODE
static void forget(const void *object)
{
    bool wasInsideRecorder = isInsideRecorder;
    isInsideRecorder = true;

    CFTypeRef history = NULL;
    os_unfair_lock_lock(&historyLock);
    if (histories) {
        history = CFDictionaryGetValue(histories, object);
        if (history) {
            CFRetain(history);
            CFDictionaryRemoveValue(histories, object);
        }
    }
    os_unfair_lock_unlock(&historyLock);

    if (history) {
        // Released outside the lock: what dies in there comes back into this function
        CFRelease(history);
    }
    isInsideRecorder = wasInsideRecorder;
}

static void forgetAll(void)
{
    bool wasInsideRecorder = isInsideRecorder;
    isInsideRecorder = true;

    os_unfair_lock_lock(&historyLock);
    CFMutableDictionaryRef recorded = histories;
    histories = NULL;
    os_unfair_lock_unlock(&historyLock);

    if (recorded) {
        CFRelease(recorded);
    }
    isInsideRecorder = wasInsideRecorder;
}

CFArrayRef HINSPRecorderCopyHistory(const void *object)
{
    if (!object) {
        return NULL;
    }
    // A copy: the recorder keeps appending to the stored history on any thread
    CFArrayRef history = NULL;
    bool wasInsideRecorder = isInsideRecorder;
    isInsideRecorder = true;
    os_unfair_lock_lock(&historyLock);
    if (histories) {
        CFArrayRef stored = CFDictionaryGetValue(histories, object);
        if (stored) {
            history = CFArrayCreateCopy(NULL, stored);
        }
    }
    os_unfair_lock_unlock(&historyLock);
    isInsideRecorder = wasInsideRecorder;

    return history;
}

#pragma mark - Recording

void HINSPRecorderBegin(void)
{
    forgetAll();
    atomic_store(&isRecording, true);
}

void HINSPRecorderResume(void)
{
    atomic_store(&isRecording, true);
}

void HINSPRecorderEnd(void)
{
    atomic_store(&isRecording, false);
}

bool HINSPRecorderIsRecording(void)
{
    return atomic_load(&isRecording);
}

void HINSPRecorderSetRecordsBacktraces(bool records)
{
    atomic_store(&recordsBacktraces, records);
}

#pragma mark - ARC entry points

// The code that links these functions statically calls them instead of the runtime's,
// which adds the kind of reference to the history. They send the plain message,
// that is what the hooks below listen to.
// SEE more http://clang.llvm.org/docs/AutomaticReferenceCounting.html
// or http://clang.llvm.org/doxygen/structclang_1_1CodeGen_1_1ARCEntrypoints.html

HINSP_RECORDER_CODE
static inline id messageRetain(id value)
{
    return ((id (*)(id, SEL))objc_msgSend)(value, sel_registerName("retain"));
}

HINSP_RECORDER_CODE
static inline void messageRelease(id value)
{
    ((void (*)(id, SEL))objc_msgSend)(value, sel_registerName("release"));
}

HINSP_RECORDER_CODE
id objc_retain(id value)
{
    messageRetain(value);

    return value;
}

HINSP_RECORDER_CODE
id objc_storeStrong(id *object, id value)
{
    if (value) {
        record(value, "storeStrong");
    }
    value = messageRetain(value);
    id oldValue = *object;
    *object = value;
    messageRelease(oldValue);
    return value;
}

HINSP_RECORDER_CODE
id objc_retainBlock(id value)
{
    if (value) {
        record(value, "retainBlock");
    }
    return ((id (*)(id, SEL))objc_msgSend)(value, sel_registerName("copy"));
}

HINSP_RECORDER_CODE
id objc_release(id value)
{
    messageRelease(value);

    return value;
}

HINSP_RECORDER_CODE
id objc_retainAutorelease(id value)
{
    if (value) {
        record(value, "retainAutorelease");
    }
    messageRetain(value);
    ((id (*)(id, SEL))objc_msgSend)(value, sel_registerName("autorelease"));

    return value;
}

#pragma mark - Hooks

static IMP originalAlloc = NULL;
static IMP originalAllocWithZone = NULL;
static IMP originalDealloc = NULL;

// +alloc ends in +allocWithZone: where a class overrides one of them,
// and Swift goes to +allocWithZone: directly. One entry per object.
static __thread const void *lastRecordedAlloc = NULL;

HINSP_RECORDER_CODE
static void recordAlloc(id object)
{
    if (object && object != lastRecordedAlloc) {
        record(object, "alloc");
    }
}

HINSP_RECORDER_CODE
static id hookAlloc(id self, SEL _cmd)
{
    lastRecordedAlloc = NULL;
    id object = ((id (*)(id, SEL))originalAlloc)(self, _cmd);
    recordAlloc(object);
    lastRecordedAlloc = NULL;
    return object;
}

HINSP_RECORDER_CODE
static id hookAllocWithZone(id self, SEL _cmd, void *zone)
{
    id object = ((id (*)(id, SEL, void *))originalAllocWithZone)(self, _cmd, zone);
    recordAlloc(object);
    // Remembered for the +alloc that may have called this
    lastRecordedAlloc = object;
    return object;
}

HINSP_RECORDER_CODE
static void hookDealloc(id self, SEL _cmd)
{
    forget(self);
    ((void (*)(id, SEL))originalDealloc)(self, _cmd);
}

// retain and release are hooked on NSObject and on the classes that bring their own
#define HINSP_RETAIN_RELEASE_HOOKS(name) \
    static IMP originalRetain_##name = NULL; \
    static IMP originalRelease_##name = NULL; \
    HINSP_RECORDER_CODE \
    static id hookRetain_##name(id self, SEL _cmd) \
    { \
        record(self, "retain"); \
        return ((id (*)(id, SEL))originalRetain_##name)(self, _cmd); \
    } \
    HINSP_RECORDER_CODE \
    static void hookRelease_##name(id self, SEL _cmd) \
    { \
        record(self, "release"); \
        ((void (*)(id, SEL))originalRelease_##name)(self, _cmd); \
    }

HINSP_RETAIN_RELEASE_HOOKS(NSObject)
HINSP_RETAIN_RELEASE_HOOKS(UIView)
HINSP_RETAIN_RELEASE_HOOKS(UIViewController)

// The original goes into its variable before the hook is installed:
// another thread may run into the hook right away.
static void hook(Method method, IMP replacement, IMP *original)
{
    if (!method) {
        return;
    }
    *original = method_getImplementation(method);
    method_setImplementation(method, replacement);
}

// Only where the class implements the method itself. Replacing an inherited one
// would replace the method of the superclass a second time.
static Method ownInstanceMethod(Class cls, const char *name)
{
    if (!cls) {
        return NULL;
    }
    SEL selector = sel_registerName(name);
    Method method = class_getInstanceMethod(cls, selector);
    if (method && method == class_getInstanceMethod(class_getSuperclass(cls), selector)) {
        return NULL;
    }
    return method;
}

// Where the recorder's code and the Objective-C runtime are in memory
static void findOwnFrames(void)
{
    Dl_info info;
    if (dladdr((void *)(uintptr_t)&hookAlloc, &info) && info.dli_fbase) {
        unsigned long size = 0;
        uint8_t *start = getsectiondata(info.dli_fbase, "__TEXT", HINSP_SECTION, &size);
        if (start && size > 0) {
            recorderCodeStart = (uintptr_t)start;
            recorderCodeEnd = recorderCodeStart + size;
        }
    }
    if (dladdr((void *)(uintptr_t)&object_getClass, &info) && info.dli_fbase) {
        unsigned long size = 0;
        uint8_t *start = getsegmentdata(info.dli_fbase, "__TEXT", &size);
        if (start && size > 0) {
            runtimeCodeStart = (uintptr_t)start;
            runtimeCodeEnd = runtimeCodeStart + size;
        }
    }
}

void HINSPRecorderInstallHooks(void)
{
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        proxyClass = objc_getClass("NSProxy");
        findOwnFrames();

        Class object = objc_getClass("NSObject");
        hook(class_getClassMethod(object, sel_registerName("alloc")), (IMP)hookAlloc, &originalAlloc);
        hook(class_getClassMethod(object, sel_registerName("allocWithZone:")), (IMP)hookAllocWithZone, &originalAllocWithZone);
        hook(class_getInstanceMethod(object, sel_registerName("dealloc")), (IMP)hookDealloc, &originalDealloc);
        hook(class_getInstanceMethod(object, sel_registerName("retain")), (IMP)hookRetain_NSObject, &originalRetain_NSObject);
        hook(class_getInstanceMethod(object, sel_registerName("release")), (IMP)hookRelease_NSObject, &originalRelease_NSObject);

        // Old UIKit versions bring their own retain/release for these two
        Class view = objc_getClass("UIView");
        hook(ownInstanceMethod(view, "retain"), (IMP)hookRetain_UIView, &originalRetain_UIView);
        hook(ownInstanceMethod(view, "release"), (IMP)hookRelease_UIView, &originalRelease_UIView);
        Class viewController = objc_getClass("UIViewController");
        hook(ownInstanceMethod(viewController, "retain"), (IMP)hookRetain_UIViewController, &originalRetain_UIViewController);
        hook(ownInstanceMethod(viewController, "release"), (IMP)hookRelease_UIViewController, &originalRelease_UIViewController);
    });
}
