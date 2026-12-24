// nPlayer 3.13.0 private API declarations.
//
// Compile-time placeholders only: the real classes are looked up by name at
// runtime. Names, inheritance and property types follow nPlayer.h (ipsw
// class-dump); method prototypes that the dump does not carry (return types,
// parameters) follow the observed call sites.
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

@interface MediaPlayerConfig : NSObject
+ (NSArray<NSString *> *)availableQuickTimeAudioFileExtensions;
- (void)setObject:(id)object forKey:(id)key;
@end

@protocol MediaPlayer <NSObject>
- (NSString *)fileFormat;
- (NSArray *)videoTracks;
- (NSInteger)currentVideoTrackIndex;
- (NSArray *)audioTracks;
- (NSInteger)currentAudioTrackIndex;
- (NSUInteger)mediaTypes;
@end

@interface MediaPlayerController : NSObject
+ (BOOL)isHEVCHardwareDecodingSupported;
+ (BOOL)isH264Hi10PHardwareDecodingSupported;
- (BOOL)canUseQuickTimePlugin;
- (BOOL)showSubtitles;
- (void)setShowSubtitles:(BOOL)showSubtitles;
- (void)updateSubtitles;
- (void)onRenderSubtitle;
- (void)subtitleDidChangeWithBitmap:(id)bitmap;
@end

@interface nPlayerView : UIView
- (NSInteger)decoder;
- (void)mediaPlayerDecoderChanged:(BOOL)hardware;
@end

@interface GlobalSettingsBaseController : UIViewController
- (instancetype)initWithItems:(NSArray *)items;
- (instancetype)initWithSections:(NSArray *)sections;
@end

@interface FileBrowser : NSObject
+ (NSInteger)itemTypeFromExtension:(NSString *)extension;
- (void)_enumerateForURL:(NSURL *)url
              usingBlock:(void (^)(id browser, NSDictionary *item, BOOL *stop))usingBlock
              completion:(id)completion
                 failure:(id)failure;
@end

@interface MediaPlayerItem : NSObject
- (instancetype)initWithURL:(NSURL *)url;
- (NSURL *)URL;
@end

@interface MediaPlayerPlaylist : NSObject
- (instancetype)initWithItem:(MediaPlayerItem *)item;
@end

@interface ImageWebView : UIView
- (instancetype)initWithURL:(NSURL *)url;
@end

@interface SingleImageViewController : UIViewController
- (MediaPlayerItem *)playerItem;
@end

@interface FileBrowserBaseViewController : UIViewController
- (void)openURL:(NSURL *)url;
- (void)viewImageWithPlaylist:(MediaPlayerPlaylist *)playlist;
@end
