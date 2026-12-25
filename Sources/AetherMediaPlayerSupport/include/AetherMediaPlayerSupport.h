#import <Foundation/Foundation.h>

#if TARGET_OS_IOS || TARGET_OS_TV || TARGET_OS_VISION
@class AVPlayer, MPNowPlayingSession;

FOUNDATION_EXPORT NS_SWIFT_UI_ACTOR MPNowPlayingSession * _Nullable
AetherMakeNowPlayingSession(AVPlayer * _Nonnull player);
#endif
