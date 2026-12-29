#include "OnDeviceObjC.h"

#ifdef __APPLE__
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
#endif
