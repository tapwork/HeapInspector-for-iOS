#ifdef __OBJC__
#import <UIKit/UIKit.h>
#else
#ifndef FOUNDATION_EXPORT
#if defined(__cplusplus)
#define FOUNDATION_EXPORT extern "C"
#else
#define FOUNDATION_EXPORT extern
#endif
#endif
#endif

#import "HeapInspector.h"
#import "HINSPDebug.h"
#import "HINSPHeapStackInspector.h"
#import "NSObject+HeapInspector.h"

FOUNDATION_EXPORT double HeapInspectorVersionNumber;
FOUNDATION_EXPORT const unsigned char HeapInspectorVersionString[];

