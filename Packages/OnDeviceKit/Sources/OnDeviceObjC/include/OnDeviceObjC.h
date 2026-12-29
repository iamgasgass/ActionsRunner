// Le eccezioni di Objective-C fermerebbero l'app: Swift non può intercettarle.
#ifndef ONDEVICE_OBJC_H
#define ONDEVICE_OBJC_H
#ifdef __APPLE__
#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
/// Esegue `body` e restituisce il motivo dell'eventuale eccezione, altrimenti nil.
NSString *_Nullable odk_catch(void (NS_NOESCAPE ^body)(void));
/// `-[MTLLibrary serializeToURL:error:]`, che scrive un `.metallib` ma non è dichiarato negli header. NO se non esiste o non riesce.
BOOL odk_serialize_library(id library, NSURL *url);
BOOL odk_can_serialize_library(id library);
NS_ASSUME_NONNULL_END
#endif
#endif
