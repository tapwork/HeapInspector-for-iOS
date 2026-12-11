//
//  HINSPRecorder.h
//
//  The recorder behind NSObject+HeapInspector: hooks alloc, retain, release and dealloc
//  and keeps the history of each recorded object.
//
//  Plain C on purpose: these hooks must stay free of automatic retains and releases,
//  and a C file is never compiled with ARC, whatever the build system.
//

#ifndef HINSPRecorder_h
#define HINSPRecorder_h

#include <CoreFoundation/CoreFoundation.h>
#include <stdbool.h>

CF_EXTERN_C_BEGIN

/// Installs the hooks once. Nothing is recorded before HINSPRecorderBegin().
void HINSPRecorderInstallHooks(void);

/// Forgets all histories and starts recording.
void HINSPRecorderBegin(void);
/// Continues recording and keeps the histories.
void HINSPRecorderResume(void);
void HINSPRecorderEnd(void);
bool HINSPRecorderIsRecording(void);

/// Without backtraces no history is kept at all.
void HINSPRecorderSetRecordsBacktraces(bool recordsBacktraces);

/// CFStrings. Only classes whose name starts with one of them are recorded; none means all classes.
void HINSPRecorderAddClassPrefixes(CFArrayRef prefixes);
void HINSPRecorderRemoveAllClassPrefixes(void);

/// Whether an object of that class is recorded. The pointer is never retained.
bool HINSPRecorderCanRecordObject(const void *object);

/// A copy of the object's history, NULL if there is none. Only the address is used.
/// Each entry is a dictionary: "type" (CFString), "last_frame" (CFNumber, an address)
/// and "all_frames" (CFArray of CFNumber).
CFArrayRef HINSPRecorderCopyHistory(const void *object) CF_RETURNS_RETAINED;

/// Defined next to the NSObject (HeapInspector) category. A static library only brings along
/// the object files something refers to, and messages to a category refer to nothing:
/// calling this makes sure the category is linked.
void HINSPLinkObjectCategory(void);

CF_EXTERN_C_END

#endif
