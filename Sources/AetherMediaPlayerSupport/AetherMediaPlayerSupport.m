#import "AetherMediaPlayerSupport.h"
#if TARGET_OS_IOS || TARGET_OS_TV || TARGET_OS_VISION
#import <MediaPlayer/MediaPlayer.h>

MPNowPlayingSession *AetherMakeNowPlayingSession(AVPlayer *player) {
    // Some Macs run iPad apps without exporting the class. A direct reference
    // would fail in dyld before any availability check could run.
    Class session = NSClassFromString(@"MPNowPlayingSession");
    if (!session) return nil;
    return [[session alloc] initWithPlayers:@[player]];
}
#endif
