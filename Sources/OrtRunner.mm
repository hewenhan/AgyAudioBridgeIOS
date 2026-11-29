#import "OrtRunner.h"
#include <onnxruntime/onnxruntime_c_api.h>
#include <stdint.h>

static NSError *MakeOrtError(const OrtApi *api, OrtStatus *status, NSInteger code) {
    NSString *msg = @"Unknown ONNX Runtime error";
    if (status != NULL && api != NULL) {
        const char *raw = api->GetErrorMessage(status);
        if (raw != NULL) {
            msg = [NSString stringWithUTF8String:raw] ?: msg;
        }
        api->ReleaseStatus(status);
    }
    return [NSError errorWithDomain:@"OrtRunner"
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: msg}];
}

@implementation OrtRunner {
    const OrtApi *_api;
    OrtEnv *_env;
    OrtSession *_session;
    OrtMemoryInfo *_memInfo;
}

- (nullable instancetype)initWithModelPath:(NSString *)modelPath
                                numThreads:(NSInteger)numThreads
                                     error:(NSError * _Nullable * _Nullable)error {
    self = [super init];
    if (!self) return nil;

    const OrtApiBase *base = OrtGetApiBase();
    if (!base) {
        if (error) {
            *error = [NSError errorWithDomain:@"OrtRunner"
                                         code:-1
                                     userInfo:@{NSLocalizedDescriptionKey: @"OrtGetApiBase() returned NULL"}];
        }
        return nil;
    }
    _api = base->GetApi(ORT_API_VERSION);
    if (!_api) {
        if (error) {
            *error = [NSError errorWithDomain:@"OrtRunner"
                                         code:-2
                                     userInfo:@{NSLocalizedDescriptionKey: @"GetApi(ORT_API_VERSION) returned NULL"}];
        }
        return nil;
    }

    OrtStatus *status = _api->CreateEnv(ORT_LOGGING_LEVEL_WARNING, "AgyAudioBridge", &_env);
    if (status != NULL) {
        if (error) *error = MakeOrtError(_api, status, -3);
        return nil;
    }

    OrtSessionOptions *opts = NULL;
    status = _api->CreateSessionOptions(&opts);
    if (status != NULL) {
        if (error) *error = MakeOrtError(_api, status, -4);
        return nil;
    }

    int threads = (int)(numThreads > 0 ? numThreads : 2);
    status = _api->SetIntraOpNumThreads(opts, threads);
    if (status != NULL) {
        _api->ReleaseSessionOptions(opts);
        if (error) *error = MakeOrtError(_api, status, -5);
        return nil;
    }

    status = _api->SetInterOpNumThreads(opts, 1);
    if (status != NULL) {
        _api->ReleaseSessionOptions(opts);
        if (error) *error = MakeOrtError(_api, status, -6);
        return nil;
    }

    status = _api->SetSessionGraphOptimizationLevel(opts, ORT_ENABLE_ALL);
    if (status != NULL) {
        _api->ReleaseSessionOptions(opts);
        if (error) *error = MakeOrtError(_api, status, -7);
        return nil;
    }

    status = _api->CreateSession(_env, [modelPath UTF8String], opts, &_session);
    _api->ReleaseSessionOptions(opts);
    if (status != NULL) {
        if (error) *error = MakeOrtError(_api, status, -8);
        return nil;
    }

    OrtAllocator *alloc = NULL;
    status = _api->GetAllocatorWithDefaultOptions(&alloc);
    if (status != NULL) {
        if (error) *error = MakeOrtError(_api, status, -9);
        return nil;
    }

    char *inNameRaw = NULL;
    status = _api->SessionGetInputName(_session, 0, alloc, &inNameRaw);
    if (status != NULL || inNameRaw == NULL) {
        if (error) *error = MakeOrtError(_api, status, -10);
        return nil;
    }
    _inputName = [[NSString stringWithUTF8String:inNameRaw] copy];
    _api->AllocatorFree(alloc, inNameRaw);

    char *outNameRaw = NULL;
    status = _api->SessionGetOutputName(_session, 0, alloc, &outNameRaw);
    if (status != NULL || outNameRaw == NULL) {
        if (error) *error = MakeOrtError(_api, status, -11);
        return nil;
    }
    _outputName = [[NSString stringWithUTF8String:outNameRaw] copy];
    _api->AllocatorFree(alloc, outNameRaw);

    status = _api->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &_memInfo);
    if (status != NULL) {
        if (error) *error = MakeOrtError(_api, status, -12);
        return nil;
    }

    return self;
}

- (nullable NSData *)runFbankData:(NSData *)float32Data
                          nFrames:(NSInteger)nFrames
                            nMels:(NSInteger)nMels
                            error:(NSError * _Nullable * _Nullable)error {
    if (!_api || !_session || !_memInfo || float32Data.length == 0 || nFrames <= 0 || nMels <= 0) {
        if (error) {
            *error = [NSError errorWithDomain:@"OrtRunner"
                                         code:-20
                                     userInfo:@{NSLocalizedDescriptionKey: @"Invalid ORT input or uninitialized session"}];
        }
        return nil;
    }

    int64_t shape[3] = {1, (int64_t)nFrames, (int64_t)nMels};
    OrtValue *inTensor = NULL;
    OrtStatus *status = _api->CreateTensorWithDataAsOrtValue(
        _memInfo,
        (void *)float32Data.bytes,
        (size_t)float32Data.length,
        shape,
        3,
        ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT,
        &inTensor
    );
    if (status != NULL) {
        if (error) *error = MakeOrtError(_api, status, -21);
        return nil;
    }

    const char *inNames[1] = { [_inputName UTF8String] };
    const char *outNames[1] = { [_outputName UTF8String] };
    OrtValue *outTensor = NULL;

    status = _api->Run(_session, NULL, inNames, (const OrtValue *const *)&inTensor, 1, outNames, 1, &outTensor);
    _api->ReleaseValue(inTensor);
    if (status != NULL || outTensor == NULL) {
        if (error) *error = MakeOrtError(_api, status, -22);
        return nil;
    }

    OrtTensorTypeAndShapeInfo *typeInfo = NULL;
    status = _api->GetTensorTypeAndShape(outTensor, &typeInfo);
    if (status != NULL || typeInfo == NULL) {
        _api->ReleaseValue(outTensor);
        if (error) *error = MakeOrtError(_api, status, -23);
        return nil;
    }

    size_t elemCount = 0;
    status = _api->GetTensorShapeElementCount(typeInfo, &elemCount);
    _api->ReleaseTensorTypeAndShapeInfo(typeInfo);
    if (status != NULL || elemCount == 0) {
        _api->ReleaseValue(outTensor);
        if (error) *error = MakeOrtError(_api, status, -24);
        return nil;
    }

    float *outPtr = NULL;
    status = _api->GetTensorMutableData(outTensor, (void **)&outPtr);
    if (status != NULL || outPtr == NULL) {
        _api->ReleaseValue(outTensor);
        if (error) *error = MakeOrtError(_api, status, -25);
        return nil;
    }

    NSData *result = [NSData dataWithBytes:outPtr length:elemCount * sizeof(float)];
    _api->ReleaseValue(outTensor);
    return result;
}

- (void)dealloc {
    if (_api) {
        if (_memInfo) {
            _api->ReleaseMemoryInfo(_memInfo);
            _memInfo = NULL;
        }
        if (_session) {
            _api->ReleaseSession(_session);
            _session = NULL;
        }
        if (_env) {
            _api->ReleaseEnv(_env);
            _env = NULL;
        }
    }
}

@end
