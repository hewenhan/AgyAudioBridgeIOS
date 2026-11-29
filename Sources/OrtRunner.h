#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface OrtRunner : NSObject
@property (nonatomic, readonly, copy) NSString *inputName;
@property (nonatomic, readonly, copy) NSString *outputName;

- (nullable instancetype)initWithModelPath:(NSString *)modelPath
                                numThreads:(NSInteger)numThreads
                                     error:(NSError * _Nullable * _Nullable)error;

- (nullable NSData *)runFbankData:(NSData *)float32Data
                          nFrames:(NSInteger)nFrames
                            nMels:(NSInteger)nMels
                            error:(NSError * _Nullable * _Nullable)error;
@end

NS_ASSUME_NONNULL_END
