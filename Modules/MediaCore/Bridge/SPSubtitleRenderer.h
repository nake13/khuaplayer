#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

@interface SPSubtitleRenderer : NSObject

- (instancetype)initWithDevice:(id<MTLDevice>)device logId:(unsigned)logId;

@property (nonatomic) unsigned spLogId;

- (void)processChunk:(const uint8_t *)data length:(size_t)len ptsUs:(int64_t)ptsUs durationUs:(int64_t)durationUs;

- (void)processBitmapPacket:(const uint8_t *)data length:(size_t)len ptsUs:(int64_t)ptsUs;

- (void)bitmapStreamDiscontinuity;

- (void)setCodecPrivate:(NSData *)priv;

- (void)loadSubtitleText:(NSString *)text completion:(void (^)(BOOL ok))completion;

- (void)loadBitmapSubtitleData:(NSData *)data completion:(void (^)(BOOL ok))completion;

- (void)invalidatePendingLoads;

- (id<MTLTexture>)textureForTime:(int64_t)us viewportWidth:(int)vw viewportHeight:(int)vh
                     pictureRect:(CGRect)pictureRect;

- (void)forceNextSample;

- (void)resetTrack;

- (void)setFontScale:(double)scale;

@property (nonatomic, readonly) BOOL hasSubtitles;

@property (nonatomic, readonly) CGRect textureRect;

@property (atomic, copy) void (^publishCallback)(void);

@end

FOUNDATION_EXPORT NSString *SPSubtitleInlineTagsToASS(NSString *line);
