#include "OnDeviceObjC.h"

#ifdef __APPLE__
#import <objc/objc-exception.h>

NSString *odk_catch(void (NS_NOESCAPE ^body)(void)) {
    @try {
        body();
        return nil;
    } @catch (NSException *exception) { return exception.reason ?: exception.name; }
}

@protocol ODKSerializableLibrary
- (BOOL)serializeToURL:(NSURL *)url error:(NSError **)error;
@end

BOOL odk_can_serialize_library(id library) { return [library respondsToSelector:@selector(serializeToURL:error:)]; }

BOOL odk_serialize_library(id library, NSURL *url) {
    if (!odk_can_serialize_library(library)) return NO;
    @try {
        NSError *error = nil;
        return [(id<ODKSerializableLibrary>)library serializeToURL:url error:&error];
    } @catch (NSException *exception) { return NO; }
}

static void (*note_exception)(const char *);
static objc_uncaught_exception_handler previous_handler;
static void on_exception(id exception) {
    if (note_exception) {
        BOOL known = [exception isKindOfClass:NSException.class];
        NSString *text = known ? [NSString stringWithFormat:@"eccezione %@: %@", [exception name], [exception reason]] : [NSString stringWithFormat:@"eccezione %@", [exception class]];
        note_exception(text.UTF8String ?: "eccezione");
    }
    if (previous_handler) previous_handler(exception);
}

// Non `NSSetUncaughtExceptionHandler`: LiveContainer la ignora.
void odk_watch_exceptions(void (*note)(const char *)) {
    note_exception = note;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ previous_handler = objc_setUncaughtExceptionHandler(on_exception); });
}
#endif
