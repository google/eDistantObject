//
// Copyright 2026 Google LLC.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//      http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//

#import <XCTest/XCTest.h>

#include <errno.h>
#include <objc/runtime.h>

#import "Channel/Sources/EDOChannel.h"
#import "Channel/Sources/EDOHostPort.h"
#import "Service/Sources/EDOBlockObject.h"
#import "Service/Sources/EDOClassMessage.h"
#import "Service/Sources/EDOClientService+Private.h"
#import "Service/Sources/EDOClientService.h"
#import "Service/Sources/EDOHostService+Handlers.h"
#import "Service/Sources/EDOHostService+Private.h"
#import "Service/Sources/EDOHostService.h"
#import "Service/Sources/EDOInvocationMessage.h"
#import "Service/Sources/EDOMethodSignatureMessage.h"
#import "Service/Sources/EDOObject+Private.h"
#import "Service/Sources/EDOObject.h"
#import "Service/Sources/EDOObjectAliveMessage.h"
#import "Service/Sources/EDOObjectReleaseMessage.h"
#import "Service/Sources/EDOParameter.h"
#import "Service/Sources/EDOProtocolObject.h"
#import "Service/Sources/EDORemoteException.h"
#import "Service/Sources/EDOServiceError.h"
#import "Service/Sources/EDOServiceException.h"
#import "Service/Sources/EDOServicePort.h"
#import "Service/Sources/EDOServiceRequest.h"
#import "Service/Sources/NSKeyedArchiver+EDOAdditions.h"
#import "Service/Sources/NSKeyedUnarchiver+EDOAdditions.h"
#import "Service/Tests/TestsBundle/EDOTestDummy.h"
#import <OCMock/OCMock.h>

@interface EDOClientService (RestrictedHostServiceTest)
+ (id)resolveInstanceFromEDOObject:(EDOObject *)object;
@end

@protocol EDOTestBaseAllowedProtocol <NSObject>
@property(nonatomic, readonly) NSInteger readonlyProp;
@property(nonatomic, assign) NSInteger readwriteProp;
- (void)baseRequiredInstanceMethod;
+ (void)baseRequiredClassMethod;
@optional
- (void)baseOptionalInstanceMethod;
+ (void)baseOptionalClassMethod;
@end

@protocol EDOTestLeftAllowedProtocol <EDOTestBaseAllowedProtocol>
- (void)leftMethod;
@end

@protocol EDOTestRightAllowedProtocol <EDOTestBaseAllowedProtocol>
- (void)rightMethod;
@end

@protocol EDOTestDiamondAllowedProtocol <EDOTestLeftAllowedProtocol, EDOTestRightAllowedProtocol>
- (void)diamondMethod;
@end

@protocol EDOTestDummyAllowedSubsetProtocol <NSObject>
- (int)returnInt;
@end

/**
 * An NSCoding-only class (not NSSecureCoding) that counts decoder invocations.
 * Intentionally omits the EDO prefix so EDOMessageTest's EDO* NSSecureCoding check skips it.
 */
@interface TestNonSecureCodingPayload : NSObject <NSCoding>
@property(class, nonatomic) NSInteger decodeCount;
@end

@implementation TestNonSecureCodingPayload

static NSInteger gNonSecureDecodeCount = 0;

+ (NSInteger)decodeCount {
  return gNonSecureDecodeCount;
}

+ (void)setDecodeCount:(NSInteger)decodeCount {
  gNonSecureDecodeCount = decodeCount;
}

- (void)encodeWithCoder:(NSCoder *)coder {
}

- (instancetype)initWithCoder:(NSCoder *)coder {
  self = [super init];
  if (self) {
    gNonSecureDecodeCount += 1;
  }
  return self;
}

@end

/** An NSSecureCoding class outside the restricted parameter allowlist that counts decodes. */
@interface EDOTestUnlistedSecureCodingPayload : NSObject <NSSecureCoding>
@property(class, nonatomic) NSInteger decodeCount;
@end

@implementation EDOTestUnlistedSecureCodingPayload

static NSInteger gUnlistedSecureDecodeCount = 0;

+ (BOOL)supportsSecureCoding {
  return YES;
}

+ (NSInteger)decodeCount {
  return gUnlistedSecureDecodeCount;
}

+ (void)setDecodeCount:(NSInteger)decodeCount {
  gUnlistedSecureDecodeCount = decodeCount;
}

- (void)encodeWithCoder:(NSCoder *)coder {
}

- (instancetype)initWithCoder:(NSCoder *)coder {
  self = [super init];
  if (self) {
    gUnlistedSecureDecodeCount += 1;
  }
  return self;
}

@end

/** Helper that writes an EDOServicePort archive with custom UUID byte length. */
@interface EDOTestInvalidUUIDServicePort : NSObject <NSSecureCoding>
@property(nonatomic, readonly, copy) NSData *uuidBytes;
- (instancetype)initWithUUIDBytes:(NSData *)uuidBytes;
@end

@implementation EDOTestInvalidUUIDServicePort

+ (BOOL)supportsSecureCoding {
  return YES;
}

- (instancetype)initWithUUIDBytes:(NSData *)uuidBytes {
  self = [super init];
  if (self) {
    _uuidBytes = [uuidBytes copy];
  }
  return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
  return [super init];
}

- (void)encodeWithCoder:(NSCoder *)coder {
  [coder encodeInteger:0 forKey:@"port"];
  [coder encodeObject:[EDOHostPort hostPortWithLocalPort:0] forKey:@"hostPort"];
  if (self.uuidBytes.length > 0) {
    [coder encodeBytes:self.uuidBytes.bytes length:self.uuidBytes.length forKey:@"uuid"];
  }
}

@end

/** Minimal restricted NSCoder stub for directly exercising restricted -initWithCoder: checks. */
@interface TestRestrictedCoder : NSCoder
@end

@implementation TestRestrictedCoder

- (BOOL)edo_isRestricted {
  return YES;
}

@end

/** An NSProxy that impersonates any object for -isKindOfClass:, -hash, and -isEqual:. */
@interface EDOTestObjectImpersonator : NSProxy
- (instancetype)initWithObject:(id)object;
@end

@implementation EDOTestObjectImpersonator {
  id _object;
}

- (instancetype)initWithObject:(id)object {
  _object = object;
  return self;
}

- (id)forwardingTargetForSelector:(SEL)selector {
  return _object;
}

// NSProxy implements the methods below itself, so they are not forwarded automatically.

- (BOOL)isKindOfClass:(Class)aClass {
  return [_object isKindOfClass:aClass];
}

- (NSUInteger)hash {
  return [_object hash];
}

- (BOOL)isEqual:(id)object {
  return [_object isEqual:object];
}

- (id)copy {
  return self;
}

@end

/** Helper that writes an EDOObject archive so it can be embedded in sets/dictionaries safely. */
@interface EDOTestArchivedEDOObject : NSObject <NSSecureCoding, NSCopying>
@property(nonatomic, readonly) EDOServicePort *servicePort;
- (instancetype)initWithServicePort:(EDOServicePort *)servicePort;
@end

@implementation EDOTestArchivedEDOObject

+ (BOOL)supportsSecureCoding {
  return YES;
}

- (instancetype)initWithServicePort:(EDOServicePort *)servicePort {
  self = [super init];
  if (self) {
    _servicePort = servicePort;
  }
  return self;
}

- (id)copyWithZone:(NSZone *)zone {
  return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
  return [super init];
}

- (void)encodeWithCoder:(NSCoder *)coder {
  [coder encodeObject:self.servicePort forKey:@"edoServicePort"];
  [coder encodeInt64:0x1234 forKey:@"edoRemoteAddress"];
  [coder encodeInt64:0x5678 forKey:@"edoRemoteClass"];
  [coder encodeObject:@"NSObject" forKey:@"edoClassName"];
  [coder encodeObject:@"remote-process-uuid" forKey:@"edoProcessUUID"];
}

@end

/** Helper that writes an EDOInvocationRequest archive with a non-NSArray arguments payload. */
@interface EDOTestNonArrayArgumentsInvocationRequest : NSObject <NSSecureCoding>
@property(nonatomic, readonly) EDOPointerType target;
@property(nonatomic, readonly, copy) NSString *selectorName;
@property(nonatomic, readonly) EDOHostPort *hostPort;
- (instancetype)initWithTarget:(EDOPointerType)target
                  selectorName:(NSString *)selectorName
                      hostPort:(EDOHostPort *)hostPort;
@end

@implementation EDOTestNonArrayArgumentsInvocationRequest

+ (BOOL)supportsSecureCoding {
  return YES;
}

- (instancetype)initWithTarget:(EDOPointerType)target
                  selectorName:(NSString *)selectorName
                      hostPort:(EDOHostPort *)hostPort {
  self = [super init];
  if (self) {
    _target = target;
    _selectorName = [selectorName copy];
    _hostPort = hostPort;
  }
  return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
  return [super init];
}

- (void)encodeWithCoder:(NSCoder *)coder {
  [coder encodeObject:@"non-array-args" forKey:@"messageID"];
  [coder encodeInt64:self.target forKey:@"target"];
  [coder encodeObject:self.selectorName forKey:@"selName"];
  [coder encodeObject:[EDOParameter parameterWithObject:@"not an array"] forKey:@"arguments"];
  [coder encodeObject:self.hostPort forKey:@"hostPort"];
  [coder encodeBool:NO forKey:@"returnByValue"];
}

@end

/** Minimal in-memory EDOChannel for testing receive behavior across invalidate and dealloc. */
@interface EDOTestFakeChannel : NSObject <EDOChannel>
@property(nonatomic, readonly, getter=isInvalidated) BOOL invalidated;
@property(nonatomic, readonly) NSMutableArray<NSData *> *sentData;
@property(nonatomic, readonly, copy, nullable) EDOChannelReceiveHandler lastReceiveHandler;
@property(nonatomic, readonly) NSUInteger receiveScheduleCount;
@property(nonatomic, assign) BOOL deferSendCompletion;
- (void)deliverData:(nullable NSData *)data error:(nullable NSError *)error;
- (void)flushPendingSendCompletionWithError:(nullable NSError *)error;
@end

@implementation EDOTestFakeChannel {
  BOOL _valid;
  EDOChannelSentHandler _pendingSendCompletion;
}

- (instancetype)init {
  self = [super init];
  if (self) {
    _valid = YES;
    _sentData = [[NSMutableArray alloc] init];
  }
  return self;
}

- (BOOL)isValid {
  return _valid;
}

- (void)sendData:(NSData *)data withCompletionHandler:(EDOChannelSentHandler)handler {
  if (!_valid) {
    if (handler) {
      handler(self, [NSError errorWithDomain:NSPOSIXErrorDomain code:EPIPE userInfo:nil]);
    }
    return;
  }
  [_sentData addObject:data];
  if (handler) {
    if (self.deferSendCompletion) {
      _pendingSendCompletion = [handler copy];
    } else {
      handler(self, nil);
    }
  }
}

- (void)flushPendingSendCompletionWithError:(nullable NSError *)error {
  EDOChannelSentHandler handler = _pendingSendCompletion;
  _pendingSendCompletion = nil;
  if (handler) {
    handler(self, error);
  }
}

- (void)receiveDataWithHandler:(EDOChannelReceiveHandler)handler {
  _receiveScheduleCount += 1;
  _lastReceiveHandler = [handler copy];
}

- (void)receiveDataWithQueue:(dispatch_queue_t)queue handler:(EDOChannelReceiveHandler)handler {
  [self receiveDataWithHandler:handler];
}

- (void)invalidate {
  _valid = NO;
  _invalidated = YES;
}

- (void)deliverData:(nullable NSData *)data error:(nullable NSError *)error {
  EDOChannelReceiveHandler handler = _lastReceiveHandler;
  if (handler) {
    handler(self, data, error);
  }
}

@end

/** Target that invalidates its host service during an allowed invocation. */
@interface EDOTestInvalidatingTarget : NSObject
@property(nonatomic, weak) EDOHostService *service;
@property(nonatomic, weak) EDOTestFakeChannel *channel;
@property(nonatomic, assign) BOOL channelWasInvalidatedDuringInvocation;
@property(nonatomic, assign) NSInteger invocationCount;
- (int)invalidateAndReturnInt;
@end

@implementation EDOTestInvalidatingTarget

- (int)invalidateAndReturnInt {
  self.invocationCount += 1;
  [self.service invalidate];
  self.channelWasInvalidatedDuringInvocation = self.channel.invalidated;
  return 42;
}

@end

/** Non-NSCoding helper returned by value to exercise host response archive failure handling. */
@interface EDOTestNonCodingReturnValue : NSObject
@end

@implementation EDOTestNonCodingReturnValue
@end

typedef struct EDOTestPODStruct {
  int x;
  int y;
} EDOTestPODStruct;

typedef struct EDOTestPointerStruct {
  void *ptr;
} EDOTestPointerStruct;

/** Target exercising qualified Objective-C type encodings, blocks, Class, pointers, and returns. */
@interface EDOTestMarshallingTarget : NSObject
@property(nonatomic, assign) NSInteger pointerReturnInvocationCount;
@property(nonatomic, assign) NSInteger pointerStructInvocationCount;
@property(nonatomic, assign) int lastIntValue;
@property(nonatomic, assign) EDOTestPODStruct lastPODStruct;
@property(nonatomic, strong, nullable) id lastObject;
@property(nonatomic, assign, nullable) SEL lastSelector;
@property(nonatomic, assign, nullable) Class lastClass;
@property(nonatomic, assign) BOOL blockInvoked;
- (void)takeIntValue:(int)value;
- (void)takePODStruct:(EDOTestPODStruct)value;
- (void)takePointerStruct:(EDOTestPointerStruct)value;
- (void)takeInObject:(in id)object;
- (void)takeInSelector:(in SEL)selector;
- (void)takeOutObject:(out id _Nullable *)outObject;
- (void)takeBlock:(void (^_Nullable)(void))block;
- (void)takeClass:(nullable Class)cls;
- (void)takeConstVoidPointer:(const void *_Nullable)ptr;
- (void)takeCharPointer:(char *_Nullable)str;
- (void)takeConstCharPointer:(const char *_Nullable)str;
- (const void *)returnConstVoidPointer;
- (char *)returnCharPointer;
- (id _Nullable *)returnObjectPointer;
- (EDOTestNonCodingReturnValue *)returnNonCodingObject;
@end

@implementation EDOTestMarshallingTarget

- (void)takeIntValue:(int)value {
  self.lastIntValue = value;
}

- (void)takePODStruct:(EDOTestPODStruct)value {
  self.lastPODStruct = value;
}

- (void)takePointerStruct:(EDOTestPointerStruct)value {
  (void)value;
  self.pointerStructInvocationCount += 1;
}

- (void)takeInObject:(in id)object {
  self.lastObject = object;
}

- (void)takeInSelector:(in SEL)selector {
  self.lastSelector = selector;
}

- (void)takeOutObject:(out id _Nullable *)outObject {
  if (outObject) {
    *outObject = @"out_value";
  }
}

- (void)takeBlock:(void (^_Nullable)(void))block {
  if (block) {
    block();
    self.blockInvoked = YES;
  }
}

- (void)takeClass:(nullable Class)cls {
  self.lastClass = cls;
}

- (void)takeConstVoidPointer:(const void *_Nullable)ptr {
  (void)ptr;
}

- (void)takeCharPointer:(char *_Nullable)str {
  (void)str;
}

- (void)takeConstCharPointer:(const char *_Nullable)str {
  (void)str;
}

- (const void *)returnConstVoidPointer {
  self.pointerReturnInvocationCount += 1;
  return (const void *)0x1234;
}

- (char *)returnCharPointer {
  self.pointerReturnInvocationCount += 1;
  return NULL;
}

- (id _Nullable *)returnObjectPointer {
  self.pointerReturnInvocationCount += 1;
  return NULL;
}

- (EDOTestNonCodingReturnValue *)returnNonCodingObject {
  return [[EDOTestNonCodingReturnValue alloc] init];
}

@end

/**
 * Target that forwards @c EDOTestMarshallingTarget selectors via @c -forwardInvocation:, matching
 * how mock recorders (such as OCMock) intercept calls with non-block/non-Class sentinel arguments.
 */
@interface EDOTestForwardingTarget : NSObject
@property(nonatomic, strong, nullable) id lastForwardedArgument;
@end

@implementation EDOTestForwardingTarget

- (NSMethodSignature *)methodSignatureForSelector:(SEL)aSelector {
  return [EDOTestMarshallingTarget instanceMethodSignatureForSelector:aSelector]
             ?: [super methodSignatureForSelector:aSelector];
}

- (void)forwardInvocation:(NSInvocation *)anInvocation {
  id __unsafe_unretained arg = nil;
  [anInvocation getArgument:&arg atIndex:2];
  self.lastForwardedArgument = arg;
}

@end

/** Tests the restricted services that EDOHostService creates from allowed selector names. */
@interface EDORestrictedHostServiceTest : XCTestCase
@end

@implementation EDORestrictedHostServiceTest {
  /** The root object of the service under test. Its value is 100 unless a test changes it. */
  EDOTestDummy *_rootObject;
  /** The execution queue of the service under test. */
  dispatch_queue_t _queue;
}

- (void)setUp {
  [super setUp];
  _rootObject = [[EDOTestDummy alloc] initWithValue:100];
  _queue = dispatch_queue_create("com.google.edotest.restricted", DISPATCH_QUEUE_SERIAL);
}

#pragma mark - Class requests

- (void)testClassRequestIsAnsweredAsIfTheClassDidNotExist {
  EDOHostService *service = [self restrictedServiceAllowingSelector:@selector(returnInt)];
  EDOClassRequest *request = [EDOClassRequest requestWithClassName:@"EDOTestDummy"
                                                          hostPort:service.port.hostPort];

  EDOClassResponse *response = (EDOClassResponse *)EDOClassRequest.requestHandler(request, service);

  XCTAssertEqualObjects([response class], [EDOClassResponse class]);
  XCTAssertNil(response.object);
}

#pragma mark - Invocations

- (void)testAllowedSelectorIsInvoked {
  EDOHostService *service = [self restrictedServiceAllowingSelector:@selector(returnInt)];

  EDOInvocationResponse *response = [self invokeSelector:@selector(returnInt)
                                                onTarget:_rootObject
                                                 service:service];

  XCTAssertNil(response.exception);
  int returnValue = 0;
  [response.returnValue getValue:&returnValue size:sizeof(returnValue)];
  XCTAssertEqual(returnValue, 100);
}

- (void)testOtherSelectorIsRejectedWithoutBeingInvoked {
  EDOHostService *service = [self restrictedServiceAllowingSelector:@selector(returnInt)];

  EDOInvocationResponse *response = [self invokeSelector:@selector(voidWithValuePlusOne)
                                                onTarget:_rootObject
                                                 service:service];

  XCTAssertEqualObjects(response.exception.name, EDOServiceGenericException);
  XCTAssertEqualObjects(response.exception.reason,
                        @"The selector is not allowed by this restricted service.");
  XCTAssertEqual(_rootObject.value, 100);
}

- (void)testRestrictionAppliesToEveryVendedObject {
  EDOHostService *service = [self restrictedServiceAllowingSelector:@selector(returnInt)];
  EDOTestDummy *vendedObject = [[EDOTestDummy alloc] initWithValue:7];
  [service distantObjectForLocalObject:vendedObject hostPort:nil];

  EDOInvocationResponse *allowedResponse = [self invokeSelector:@selector(returnInt)
                                                       onTarget:vendedObject
                                                        service:service];
  EDOInvocationResponse *rejectedResponse = [self invokeSelector:@selector(returnNumber)
                                                        onTarget:vendedObject
                                                         service:service];

  int returnValue = 0;
  [allowedResponse.returnValue getValue:&returnValue size:sizeof(returnValue)];
  XCTAssertEqual(returnValue, 7);
  XCTAssertEqualObjects(rejectedResponse.exception.name, EDOServiceGenericException);
  XCTAssertEqualObjects(rejectedResponse.exception.reason,
                        @"The selector is not allowed by this restricted service.");
}

- (void)testBlockInvocationIsRejected {
  EDOHostService *service = [self restrictedServiceAllowingSelector:@selector(returnInt)];
  __block BOOL blockInvoked = NO;
  // Capturing a variable makes -copy return a distinct heap block instead of a shared global one.
  dispatch_block_t block = [^{
    blockInvoked = YES;
  } copy];
  EDOObject *vendedBlock = [service distantObjectForLocalObject:block hostPort:nil];
  EDOInvocationRequest *request = [EDOInvocationRequest requestWithTarget:vendedBlock.remoteAddress
                                                                 selector:nil
                                                                arguments:@[]
                                                                 hostPort:service.port.hostPort
                                                            returnByValue:NO];

  EDOInvocationResponse *response =
      (EDOInvocationResponse *)EDOInvocationRequest.requestHandler(request, service);

  XCTAssertEqualObjects(response.exception.name, EDOServiceGenericException);
  XCTAssertFalse(blockInvoked);
}

#pragma mark - Method signature requests

- (void)testMethodSignatureIsAnsweredForAllowedSelectorOnly {
  EDOHostService *service = [self restrictedServiceAllowingSelector:@selector(returnInt)];
  EDOPointerType rootAddress = (EDOPointerType)(__bridge void *)_rootObject;
  EDOMethodSignatureRequest *allowedRequest =
      [EDOMethodSignatureRequest requestWithObject:rootAddress
                                              port:service.port
                                          selector:@selector(returnInt)];
  EDOMethodSignatureRequest *rejectedRequest =
      [EDOMethodSignatureRequest requestWithObject:rootAddress
                                              port:service.port
                                          selector:@selector(returnNumber)];
  EDORequestHandler handler = EDOMethodSignatureRequest.requestHandler;

  EDOMethodSignatureResponse *allowedResponse =
      (EDOMethodSignatureResponse *)handler(allowedRequest, service);
  EDOMethodSignatureResponse *rejectedResponse =
      (EDOMethodSignatureResponse *)handler(rejectedRequest, service);

  XCTAssertEqualObjects(allowedResponse.signature, @"i@:");
  XCTAssertNil(allowedResponse.exception);
  XCTAssertNil(rejectedResponse.signature);
  XCTAssertEqualObjects(rejectedResponse.exception.name, EDOServiceGenericException);
}

#pragma mark - Selector names that are not strings

- (void)testObjectThatOnlyActsLikeAnAllowedNameIsNotAllowed {
  EDOHostService *service = [self restrictedServiceAllowingSelector:@selector(returnInt)];
  id impersonator = [[EDOTestObjectImpersonator alloc] initWithObject:@"returnInt"];
  // The impersonator passes the checks that an object answers for itself.
  XCTAssertTrue([impersonator isKindOfClass:[NSString class]]);
  XCTAssertEqualObjects(impersonator, @"returnInt");

  XCTAssertFalse([service allowsSelectorName:impersonator]);
}

- (void)testInvocationWithSelectorNameThatIsNotAStringIsRejected {
  EDOHostService *service = [self restrictedServiceAllowingSelector:@selector(returnInt)];
  EDOInvocationRequest *request =
      [EDOInvocationRequest requestWithTarget:(EDOPointerType)(__bridge void *)_rootObject
                                     selector:@selector(returnInt)
                                    arguments:@[]
                                     hostPort:service.port.hostPort
                                returnByValue:NO];
  // Use an impersonator that matches @"returnInt" by -hash/-isEqual: so only the real-NSString
  // check rejects it.
  [request setValue:[[EDOTestObjectImpersonator alloc] initWithObject:@"returnInt"]
             forKey:@"selectorName"];

  EDOInvocationResponse *response =
      (EDOInvocationResponse *)EDOInvocationRequest.requestHandler(request, service);

  XCTAssertEqualObjects(response.exception.name, EDOServiceGenericException);
  XCTAssertEqualObjects(response.exception.reason,
                        @"The selector is not allowed by this restricted service.");
}

- (void)testMethodSignatureWithSelectorNameThatIsNotAStringIsRejected {
  EDOHostService *service = [self restrictedServiceAllowingSelector:@selector(returnInt)];
  EDOMethodSignatureRequest *request =
      [EDOMethodSignatureRequest requestWithObject:(EDOPointerType)(__bridge void *)_rootObject
                                              port:service.port
                                          selector:@selector(returnInt)];
  [request setValue:[[EDOTestObjectImpersonator alloc] initWithObject:@"returnInt"]
             forKey:@"selectorName"];

  EDOMethodSignatureResponse *response =
      (EDOMethodSignatureResponse *)EDOMethodSignatureRequest.requestHandler(request, service);

  XCTAssertNil(response.signature);
  XCTAssertEqualObjects(response.exception.name, EDOServiceGenericException);
  XCTAssertEqualObjects(response.exception.reason,
                        @"The selector is not allowed by this restricted service.");
}

- (void)testDisallowedSelectorIsRejectedBeforeTargetLookup {
  EDOHostService *service = [self restrictedServiceAllowingSelector:@selector(returnInt)];
  EDOPointerType untrackedAddress = (EDOPointerType)0x1234;
  EDOInvocationRequest *invocationRequest =
      [EDOInvocationRequest requestWithTarget:untrackedAddress
                                     selector:@selector(voidWithValuePlusOne)
                                    arguments:@[]
                                     hostPort:service.port.hostPort
                                returnByValue:NO];
  EDOMethodSignatureRequest *signatureRequest =
      [EDOMethodSignatureRequest requestWithObject:untrackedAddress
                                              port:service.port
                                          selector:@selector(voidWithValuePlusOne)];

  EDOInvocationResponse *invocationResponse =
      (EDOInvocationResponse *)EDOInvocationRequest.requestHandler(invocationRequest, service);
  EDOMethodSignatureResponse *signatureResponse =
      (EDOMethodSignatureResponse *)EDOMethodSignatureRequest.requestHandler(signatureRequest,
                                                                             service);

  XCTAssertEqualObjects(invocationResponse.exception.name, EDOServiceGenericException);
  XCTAssertEqualObjects(invocationResponse.exception.reason,
                        @"The selector is not allowed by this restricted service.");
  XCTAssertEqualObjects(signatureResponse.exception.name, EDOServiceGenericException);
  XCTAssertEqualObjects(signatureResponse.exception.reason,
                        @"The selector is not allowed by this restricted service.");
}

- (void)testMutatingAllowedSelectorSetAfterInitDoesNotChangeAllowlist {
  NSMutableSet<NSString *> *allowedSelectorNames =
      [NSMutableSet setWithObject:NSStringFromSelector(@selector(returnInt))];
  EDOHostService *service = [EDOHostService serviceWithPort:0
                                                 rootObject:_rootObject
                                                      queue:_queue
                                       allowedSelectorNames:allowedSelectorNames];
  [self addTeardownBlock:^{
    [service invalidate];
  }];

  [allowedSelectorNames removeAllObjects];
  [allowedSelectorNames addObject:NSStringFromSelector(@selector(returnNumber))];

  EDOInvocationResponse *originallyAllowedResponse = [self invokeSelector:@selector(returnInt)
                                                                 onTarget:_rootObject
                                                                  service:service];
  EDOInvocationResponse *laterAddedResponse = [self invokeSelector:@selector(returnNumber)
                                                          onTarget:_rootObject
                                                           service:service];

  XCTAssertNil(originallyAllowedResponse.exception);
  XCTAssertEqualObjects(laterAddedResponse.exception.name, EDOServiceGenericException);
}

#pragma mark - Secure decoding and parameter validation

- (void)testRestrictedUnarchivingRejectsNonRequestAndUnlistedClasses {
  TestNonSecureCodingPayload.decodeCount = 0;
  NSData *nonRequestData =
      [NSKeyedArchiver edo_archivedDataWithObject:[[TestNonSecureCodingPayload alloc] init]];

  XCTAssertThrowsSpecificNamed(
      [NSKeyedUnarchiver edo_unarchiveObjectOfClasses:EDOHostService.restrictedRequestClasses
                                             fromData:nonRequestData
                                 allowedSelectorNames:[NSSet setWithObject:@"returnInt"]],
      NSException, NSInvalidUnarchiveOperationException);
  XCTAssertEqual(TestNonSecureCodingPayload.decodeCount, 0);
}

- (void)testDisallowedInvocationSkipsArgumentDecoding {
  EDOTestUnlistedSecureCodingPayload.decodeCount = 0;
  TestNonSecureCodingPayload.decodeCount = 0;
  EDOHostService *service = [self restrictedServiceAllowingSelector:@selector(returnInt)];
  EDOParameter *secureArg =
      [EDOParameter parameterWithObject:[[EDOTestUnlistedSecureCodingPayload alloc] init]];
  EDOParameter *nonSecureArg =
      [EDOParameter parameterWithObject:[[TestNonSecureCodingPayload alloc] init]];
  EDOInvocationRequest *request =
      [EDOInvocationRequest requestWithTarget:(EDOPointerType)(__bridge void *)_rootObject
                                     selector:@selector(voidWithId:)
                                    arguments:@[ secureArg, nonSecureArg ]
                                     hostPort:service.port.hostPort
                                returnByValue:NO];
  NSData *wireData = [NSKeyedArchiver edo_archivedDataWithObject:request];

  EDOInvocationRequest *decoded =
      [NSKeyedUnarchiver edo_unarchiveObjectOfClasses:EDOHostService.restrictedRequestClasses
                                             fromData:wireData
                                 allowedSelectorNames:[NSSet setWithObject:@"returnInt"]];

  XCTAssertEqualObjects([decoded class], [EDOInvocationRequest class]);
  XCTAssertEqual(EDOTestUnlistedSecureCodingPayload.decodeCount, 0);
  XCTAssertEqual(TestNonSecureCodingPayload.decodeCount, 0);
  EDOInvocationResponse *response =
      (EDOInvocationResponse *)EDOInvocationRequest.requestHandler(decoded, service);
  XCTAssertEqualObjects(response.exception.name, EDOServiceGenericException);
}

- (void)testAllowedInvocationRejectsUnlistedParameterAndBlockObjectClasses {
  EDOTestUnlistedSecureCodingPayload.decodeCount = 0;
  EDOHostService *service = [self restrictedServiceAllowingSelector:@selector(voidWithId:)];
  NSSet<NSString *> *allowlist = [NSSet setWithObject:NSStringFromSelector(@selector(voidWithId:))];

  EDOInvocationRequest *unlistedRequest = [EDOInvocationRequest
      requestWithTarget:(EDOPointerType)(__bridge void *)_rootObject
               selector:@selector(voidWithId:)
              arguments:@[ [EDOParameter
                            parameterWithObject:[[EDOTestUnlistedSecureCodingPayload alloc] init]] ]
               hostPort:service.port.hostPort
          returnByValue:NO];
  NSData *unlistedWireData = [NSKeyedArchiver edo_archivedDataWithObject:unlistedRequest];
  XCTAssertThrowsSpecificNamed(
      [NSKeyedUnarchiver edo_unarchiveObjectOfClasses:EDOHostService.restrictedRequestClasses
                                             fromData:unlistedWireData
                                 allowedSelectorNames:allowlist],
      NSException, NSInvalidUnarchiveOperationException);
  XCTAssertEqual(EDOTestUnlistedSecureCodingPayload.decodeCount, 0);

  NSObject *blockCapture = [[NSObject alloc] init];
  dispatch_block_t block = [^{
    (void)blockCapture;
  } copy];
  EDOObject *blockProxy = [service distantObjectForLocalObject:block hostPort:nil];
  EDOInvocationRequest *blockArgRequest =
      [EDOInvocationRequest requestWithTarget:(EDOPointerType)(__bridge void *)_rootObject
                                     selector:@selector(voidWithId:)
                                    arguments:@[ [EDOParameter parameterWithObject:blockProxy] ]
                                     hostPort:service.port.hostPort
                                returnByValue:NO];
  NSData *blockWireData = [NSKeyedArchiver edo_archivedDataWithObject:blockArgRequest];
  @autoreleasepool {
    XCTAssertThrowsSpecificNamed(
        [NSKeyedUnarchiver edo_unarchiveObjectOfClasses:EDOHostService.restrictedRequestClasses
                                               fromData:blockWireData
                                   allowedSelectorNames:allowlist],
        NSException, NSInvalidUnarchiveOperationException);
  }
  // Bypass EDOParameter's class filter under a restricted unarchiver and also invoke
  // -[EDOObject initWithCoder:] / -[EDOBlockObject initWithCoder:] directly on a restricted coder.
  EDOObject *directProxy = [service distantObjectForLocalObject:[[NSObject alloc] init]
                                                       hostPort:nil];
  NSData *directProxyData = [NSKeyedArchiver edo_archivedDataWithObject:directProxy];
  NSSet<Class> *proxyClasses =
      [NSSet setWithObjects:[EDOObject class], [EDOBlockObject class], nil];
  @autoreleasepool {
    XCTAssertThrowsSpecificNamed([NSKeyedUnarchiver edo_unarchiveObjectOfClasses:proxyClasses
                                                                        fromData:directProxyData
                                                            allowedSelectorNames:allowlist],
                                 NSException, NSInvalidUnarchiveOperationException);
    TestRestrictedCoder *restrictedCoder = [[TestRestrictedCoder alloc] init];
    @try {
      (void)[[EDOBlockObject alloc] initWithCoder:restrictedCoder];
      XCTFail(@"Expected -[EDOBlockObject initWithCoder:] to raise on a restricted coder.");
    } @catch (NSException *exception) {
      XCTAssertEqualObjects(exception.name, NSInvalidUnarchiveOperationException);
      XCTAssertTrue([exception.reason containsString:@"EDOBlockObject is not allowed"]);
    } @
    try {
      (void)[[EDOObject alloc] initWithCoder:restrictedCoder];
      XCTFail(@"Expected -[EDOObject initWithCoder:] to raise on a restricted coder.");
    } @catch (NSException *exception) {
      XCTAssertEqualObjects(exception.name, NSInvalidUnarchiveOperationException);
      XCTAssertTrue([exception.reason containsString:@"EDOObject is not allowed"]);
    }
  }
  XCTAssertTrue([EDOClientService isServiceAvailableOnPort:service.port.port]);
}

- (void)testAllowedInvocationRejectsEDOObjectProxyArguments {
  EDOHostService *service = [self restrictedServiceAllowingSelector:@selector(voidWithId:)];
  NSSet<NSString *> *allowlist = [NSSet setWithObject:NSStringFromSelector(@selector(voidWithId:))];
  EDOPointerType rootAddress = (EDOPointerType)(__bridge void *)_rootObject;

  // Direct EDOObject argument is rejected during restricted decoding.
  EDOObject *proxyArg = [service distantObjectForLocalObject:[[NSObject alloc] init] hostPort:nil];
  EDOInvocationRequest *directProxyRequest =
      [EDOInvocationRequest requestWithTarget:rootAddress
                                     selector:@selector(voidWithId:)
                                    arguments:@[ [EDOParameter parameterWithObject:proxyArg] ]
                                     hostPort:service.port.hostPort
                                returnByValue:NO];
  NSData *directProxyData = [NSKeyedArchiver edo_archivedDataWithObject:directProxyRequest];
  XCTAssertThrowsSpecificNamed(
      [NSKeyedUnarchiver edo_unarchiveObjectOfClasses:EDOHostService.restrictedRequestClasses
                                             fromData:directProxyData
                                 allowedSelectorNames:allowlist],
      NSException, NSInvalidUnarchiveOperationException);

  // EDOObject nested inside an NSSet or used as an NSDictionary key is rejected before hashing or
  // deallocating a remote proxy.
  EDOServicePort *fakeRemotePort = [EDOServicePort servicePortWithPort:0
                                                           serviceName:@"untrusted.peer"];
  EDOTestArchivedEDOObject *archivedProxy =
      [[EDOTestArchivedEDOObject alloc] initWithServicePort:fakeRemotePort];
  NSArray<id> *containers = @[ [NSSet setWithObject:archivedProxy], @{archivedProxy : @"value"} ];
  for (id container in containers) {
    EDOInvocationRequest *containerRequest =
        [EDOInvocationRequest requestWithTarget:rootAddress
                                       selector:@selector(voidWithId:)
                                      arguments:@[ [EDOParameter parameterWithObject:container] ]
                                       hostPort:service.port.hostPort
                                  returnByValue:NO];
    NSKeyedArchiver *archiver = [[NSKeyedArchiver alloc] initRequiringSecureCoding:YES];
    [archiver setClassName:@"EDOObject" forClass:[EDOTestArchivedEDOObject class]];
    [archiver encodeObject:containerRequest forKey:NSKeyedArchiveRootObjectKey];
    [archiver finishEncoding];
    @autoreleasepool {
      XCTAssertThrowsSpecificNamed(
          [NSKeyedUnarchiver edo_unarchiveObjectOfClasses:EDOHostService.restrictedRequestClasses
                                                 fromData:archiver.encodedData
                                     allowedSelectorNames:allowlist],
          NSException, NSInvalidUnarchiveOperationException);
    }
  }
  // Verify deallocating the rejected EDOObject did not deadlock EDOChannelPool on a nil port.
  XCTAssertTrue([EDOClientService isServiceAvailableOnPort:service.port.port]);
}

- (void)testDecodingBlockObjectWithNilSignatureRaisesInsteadOfCrashing {
  // A malformed remote EDOBlockObject that throws in -initWithCoder: must not send a release
  // request during -dealloc.
  id clientServiceMock = OCMClassMock([EDOClientService class]);
  OCMReject([clientServiceMock sendSynchronousRequest:OCMOCK_ANY onPort:OCMOCK_ANY]);
  EDOServicePort *remotePort = [EDOServicePort servicePortWithPort:12345
                                                       serviceName:@"untrusted.peer"];
  EDOTestArchivedEDOObject *archivedBlock =
      [[EDOTestArchivedEDOObject alloc] initWithServicePort:remotePort];
  NSKeyedArchiver *archiver = [[NSKeyedArchiver alloc] initRequiringSecureCoding:YES];
  [archiver setClassName:@"EDOBlockObject" forClass:[EDOTestArchivedEDOObject class]];
  [archiver encodeObject:archivedBlock forKey:NSKeyedArchiveRootObjectKey];
  [archiver finishEncoding];
  @autoreleasepool {
    @try {
      (void)[NSKeyedUnarchiver edo_unarchiveObjectWithData:archiver.encodedData];
      XCTFail(@"Expected missing EDOBlockObject signature to raise.");
    } @catch (NSException *exception) {
      XCTAssertEqualObjects(exception.name, NSInvalidUnarchiveOperationException);
      XCTAssertTrue([exception.reason containsString:@"missing a valid signature"]);
    }
  }
  OCMVerifyAll(clientServiceMock);
}

- (void)testDecodingServicePortWithInvalidUUIDRaisesInsteadOfCrashing {
  NSKeyedArchiver *emptyArchiver = [[NSKeyedArchiver alloc] initRequiringSecureCoding:YES];
  [emptyArchiver setClassName:@"EDOServicePort" forClass:[EDOTestInvalidUUIDServicePort class]];
  [emptyArchiver
      encodeObject:[[EDOTestInvalidUUIDServicePort alloc] initWithUUIDBytes:[NSData data]]
            forKey:NSKeyedArchiveRootObjectKey];
  [emptyArchiver finishEncoding];

  XCTAssertThrowsSpecificNamed(
      [NSKeyedUnarchiver edo_unarchiveObjectWithData:emptyArchiver.encodedData], NSException,
      NSInvalidUnarchiveOperationException);

  NSKeyedArchiver *shortArchiver = [[NSKeyedArchiver alloc] initRequiringSecureCoding:YES];
  [shortArchiver setClassName:@"EDOServicePort" forClass:[EDOTestInvalidUUIDServicePort class]];
  uint8_t shortBytes[4] = {1, 2, 3, 4};
  [shortArchiver encodeObject:[[EDOTestInvalidUUIDServicePort alloc]
                                  initWithUUIDBytes:[NSData dataWithBytes:shortBytes length:4]]
                       forKey:NSKeyedArchiveRootObjectKey];
  [shortArchiver finishEncoding];

  XCTAssertThrowsSpecificNamed(
      [NSKeyedUnarchiver edo_unarchiveObjectWithData:shortArchiver.encodedData], NSException,
      NSInvalidUnarchiveOperationException);

  // Also verify decoding an EDOObject wrapping an invalid-UUID EDOServicePort fails cleanly
  // without deadlocking EDOChannelPool in -[EDOObject dealloc].
  NSKeyedArchiver *wrappedArchiver = [[NSKeyedArchiver alloc] initRequiringSecureCoding:YES];
  [wrappedArchiver setClassName:@"EDOObject" forClass:[EDOTestArchivedEDOObject class]];
  [wrappedArchiver setClassName:@"EDOServicePort" forClass:[EDOTestInvalidUUIDServicePort class]];
  EDOTestInvalidUUIDServicePort *badPort =
      [[EDOTestInvalidUUIDServicePort alloc] initWithUUIDBytes:[NSData data]];
  [wrappedArchiver
      encodeObject:[[EDOTestArchivedEDOObject alloc] initWithServicePort:(EDOServicePort *)badPort]
            forKey:NSKeyedArchiveRootObjectKey];
  [wrappedArchiver finishEncoding];
  @autoreleasepool {
    XCTAssertThrowsSpecificNamed(
        [NSKeyedUnarchiver edo_unarchiveObjectWithData:wrappedArchiver.encodedData], NSException,
        NSInvalidUnarchiveOperationException);
  }
  EDOHostService *probeService = [self restrictedServiceAllowingSelector:@selector(returnInt)];
  XCTAssertTrue([EDOClientService isServiceAvailableOnPort:probeService.port.port]);
}

- (void)testInvocationRejectsInvalidArgumentCountTypesAndParameterBufferSizes {
  NSSet<NSString *> *allowlist =
      [NSSet setWithObjects:NSStringFromSelector(@selector(voidWithInt:)),
                            NSStringFromSelector(@selector(voidWithNullCPointer:)), nil];
  EDOHostService *service = [EDOHostService serviceWithPort:0
                                                 rootObject:_rootObject
                                                      queue:_queue
                                       allowedSelectorNames:allowlist];
  [self addTeardownBlock:^{
    [service invalidate];
  }];
  EDOPointerType rootAddress = (EDOPointerType)(__bridge void *)_rootObject;

  // Wrong argument count.
  EDOInvocationRequest *wrongCount = [EDOInvocationRequest requestWithTarget:rootAddress
                                                                    selector:@selector(voidWithInt:)
                                                                   arguments:@[]
                                                                    hostPort:service.port.hostPort
                                                               returnByValue:NO];
  EDOInvocationResponse *wrongCountResp =
      (EDOInvocationResponse *)EDOInvocationRequest.requestHandler(wrongCount, service);
  XCTAssertEqualObjects(wrongCountResp.exception.name, EDOServiceGenericException);
  XCTAssertEqualObjects(wrongCountResp.exception.reason,
                        @"Expected 1 arguments. Received 0 arguments.");

  // Mismatched Objective-C type encoding (same 4-byte size as int so only typeMatches rejects it).
  float floatValue = 1.5f;
  EDOParameter *floatParam =
      [EDOParameter parameterWithValue:[NSData dataWithBytes:&floatValue length:sizeof(floatValue)]
                              objCType:@"f"];
  EDOInvocationRequest *wrongType = [EDOInvocationRequest requestWithTarget:rootAddress
                                                                   selector:@selector(voidWithInt:)
                                                                  arguments:@[ floatParam ]
                                                                   hostPort:service.port.hostPort
                                                              returnByValue:NO];
  EDOInvocationResponse *wrongTypeResp =
      (EDOInvocationResponse *)EDOInvocationRequest.requestHandler(wrongType, service);
  XCTAssertEqualObjects(wrongTypeResp.exception.name, EDOServiceGenericException);
  XCTAssertTrue(
      [wrongTypeResp.exception.reason containsString:@"The argument type does not match"]);

  // Oversized NSData for a primitive int parameter.
  NSMutableData *oversizedData = [NSMutableData dataWithLength:64];
  EDOParameter *oversizedParam = [EDOParameter parameterWithValue:oversizedData objCType:@"i"];
  EDOInvocationRequest *oversizedReq =
      [EDOInvocationRequest requestWithTarget:rootAddress
                                     selector:@selector(voidWithInt:)
                                    arguments:@[ oversizedParam ]
                                     hostPort:service.port.hostPort
                                returnByValue:NO];
  EDOInvocationResponse *oversizedResp =
      (EDOInvocationResponse *)EDOInvocationRequest.requestHandler(oversizedReq, service);
  XCTAssertEqualObjects(oversizedResp.exception.name, EDOServiceGenericException);
  XCTAssertTrue(
      [oversizedResp.exception.reason containsString:@"The buffer size (64) does not match"]);

  // Non-NSData value for a primitive int parameter.
  EDOParameter *nonDataParam = [EDOParameter parameterWithValue:@42 objCType:@"i"];
  EDOInvocationRequest *nonDataReq = [EDOInvocationRequest requestWithTarget:rootAddress
                                                                    selector:@selector(voidWithInt:)
                                                                   arguments:@[ nonDataParam ]
                                                                    hostPort:service.port.hostPort
                                                               returnByValue:NO];
  EDOInvocationResponse *nonDataResp =
      (EDOInvocationResponse *)EDOInvocationRequest.requestHandler(nonDataReq, service);
  XCTAssertEqualObjects(nonDataResp.exception.name, EDOServiceGenericException);
  XCTAssertTrue([nonDataResp.exception.reason containsString:@"must be NSData"]);

  // Non-nil C pointer argument.
  uint64_t fakePtr = 0xdeadbeef;
  EDOParameter *nonNullPtrParam =
      [EDOParameter parameterWithValue:[NSData dataWithBytes:&fakePtr length:sizeof(fakePtr)]
                              objCType:@"^v"];
  EDOInvocationRequest *nonNullPtrReq =
      [EDOInvocationRequest requestWithTarget:rootAddress
                                     selector:@selector(voidWithNullCPointer:)
                                    arguments:@[ nonNullPtrParam ]
                                     hostPort:service.port.hostPort
                                returnByValue:NO];
  EDOInvocationResponse *nonNullPtrResp =
      (EDOInvocationResponse *)EDOInvocationRequest.requestHandler(nonNullPtrReq, service);
  XCTAssertEqualObjects(nonNullPtrResp.exception.name, EDOServiceGenericException);
  XCTAssertTrue([nonNullPtrResp.exception.reason
      containsString:@"Non-nil C pointer argument is not supported"]);

  // Non-NSArray arguments container (NSProxy impersonating a valid 1-element NSArray so only
  // EDOObjectIsInstanceOfClass catches it, plus wire-decoded EDOParameter under @"arguments").
  int validInt = 5;
  EDOParameter *validIntParam = [EDOParameter parameterWithBytes:&validInt objCType:@encode(int)];
  id impersonatedArray = [[EDOTestObjectImpersonator alloc] initWithObject:@[ validIntParam ]];
  XCTAssertTrue([impersonatedArray isKindOfClass:[NSArray class]]);
  EDOInvocationRequest *nonArrayArgsReq =
      [EDOInvocationRequest requestWithTarget:rootAddress
                                     selector:@selector(voidWithInt:)
                                    arguments:impersonatedArray
                                     hostPort:service.port.hostPort
                                returnByValue:NO];
  XCTAssertEqual(object_getClass([nonArrayArgsReq valueForKey:@"arguments"]),
                 [EDOTestObjectImpersonator class]);
  EDOInvocationResponse *nonArrayArgsResp =
      (EDOInvocationResponse *)EDOInvocationRequest.requestHandler(nonArrayArgsReq, service);
  XCTAssertEqualObjects(nonArrayArgsResp.exception.name, EDOServiceGenericException);
  XCTAssertEqualObjects(nonArrayArgsResp.exception.reason,
                        @"Expected 1 arguments. Received 0 arguments.");

  EDOTestNonArrayArgumentsInvocationRequest *wireNonArrayArgs =
      [[EDOTestNonArrayArgumentsInvocationRequest alloc]
          initWithTarget:rootAddress
            selectorName:NSStringFromSelector(@selector(voidWithInt:))
                hostPort:service.port.hostPort];
  NSKeyedArchiver *nonArrayArchiver = [[NSKeyedArchiver alloc] initRequiringSecureCoding:YES];
  [nonArrayArchiver setClassName:@"EDOInvocationRequest"
                        forClass:[EDOTestNonArrayArgumentsInvocationRequest class]];
  [nonArrayArchiver encodeObject:wireNonArrayArgs forKey:NSKeyedArchiveRootObjectKey];
  [nonArrayArchiver finishEncoding];
  @try {
    (void)[NSKeyedUnarchiver edo_unarchiveObjectOfClasses:EDOHostService.restrictedRequestClasses
                                                 fromData:nonArrayArchiver.encodedData
                                     allowedSelectorNames:allowlist];
    XCTFail(@"Expected non-NSArray arguments wire payload to raise.");
  } @catch (NSException *exception) {
    XCTAssertEqualObjects(exception.name, NSInvalidUnarchiveOperationException);
    XCTAssertTrue(
        [exception.reason containsString:@"EDOInvocationRequest arguments must be an NSArray"]);
  }

  // Nil arguments for a 0-argument allowlisted selector succeeds.
  EDOHostService *zeroArgService = [self restrictedServiceAllowingSelector:@selector(returnInt)];
  NSArray<id> *nilArgs = nil;
  EDOInvocationRequest *nilArgsReq =
      [EDOInvocationRequest requestWithTarget:rootAddress
                                     selector:@selector(returnInt)
                                    arguments:nilArgs
                                     hostPort:zeroArgService.port.hostPort
                                returnByValue:NO];
  EDOInvocationResponse *nilArgsResp =
      (EDOInvocationResponse *)EDOInvocationRequest.requestHandler(nilArgsReq, zeroArgService);
  XCTAssertNil(nilArgsResp.exception);
  int nilArgsReturnValue = 0;
  [nilArgsResp.returnValue getValue:&nilArgsReturnValue size:sizeof(nilArgsReturnValue)];
  XCTAssertEqual(nilArgsReturnValue, 100);

  // Non-EDOParameter element impersonating an EDOParameter via NSProxy so only
  // EDOObjectIsInstanceOfClass catches it.
  id impersonatedParam = [[EDOTestObjectImpersonator alloc] initWithObject:validIntParam];
  XCTAssertTrue([impersonatedParam isKindOfClass:[EDOParameter class]]);
  EDOInvocationRequest *nonParamElemReq =
      [EDOInvocationRequest requestWithTarget:rootAddress
                                     selector:@selector(voidWithInt:)
                                    arguments:@[ impersonatedParam ]
                                     hostPort:service.port.hostPort
                                returnByValue:NO];
  EDOInvocationResponse *nonParamElemResp =
      (EDOInvocationResponse *)EDOInvocationRequest.requestHandler(nonParamElemReq, service);
  XCTAssertEqualObjects(nonParamElemResp.exception.name, EDOServiceGenericException);
  XCTAssertTrue([nonParamElemResp.exception.reason containsString:@"is not an EDOParameter"]);

  // Empty objCType on EDOParameter.
  EDOParameter *emptyTypeParam = [EDOParameter parameterWithValue:@1 objCType:@""];
  EDOInvocationRequest *emptyTypeReq =
      [EDOInvocationRequest requestWithTarget:rootAddress
                                     selector:@selector(voidWithInt:)
                                    arguments:@[ emptyTypeParam ]
                                     hostPort:service.port.hostPort
                                returnByValue:NO];
  EDOInvocationResponse *emptyTypeResp =
      (EDOInvocationResponse *)EDOInvocationRequest.requestHandler(emptyTypeReq, service);
  XCTAssertEqualObjects(emptyTypeResp.exception.name, EDOServiceGenericException);
  XCTAssertTrue([emptyTypeResp.exception.reason containsString:@"missing an Objective-C type"]);

  // Destination buffer size mismatch and NULL buffer are rejected by -getValue:size:.
  char smallBuf = 0;
  @try {
    [validIntParam getValue:&smallBuf size:sizeof(smallBuf)];
    XCTFail(@"Expected mismatched destination buffer size to raise.");
  } @catch (NSException *exception) {
    XCTAssertEqualObjects(exception.name, EDOServiceGenericException);
    XCTAssertTrue([exception.reason containsString:@"The destination buffer size"]);
  }
  XCTAssertThrowsSpecificNamed([validIntParam getValue:NULL size:sizeof(int)], NSException,
                               EDOServiceGenericException);
  EDOParameter *objParam = [EDOParameter parameterWithObject:@"ok"];
  XCTAssertThrowsSpecificNamed([objParam getValue:&smallBuf size:sizeof(smallBuf)], NSException,
                               EDOServiceGenericException);
  EDOParameter *selParam = [EDOParameter parameterWithValue:@"returnInt" objCType:@":"];
  XCTAssertThrowsSpecificNamed([selParam getValue:&smallBuf size:sizeof(smallBuf)], NSException,
                               EDOServiceGenericException);

  XCTAssertEqual(_rootObject.value, 100);
}

#pragma mark - Requests sent by a client

- (void)testRestrictionHoldsForRequestsSentByAClient {
  EDOHostService *service = [self restrictedServiceAllowingSelector:@selector(returnInt)];
  EDOHostPort *hostPort = service.port.hostPort;
  EDOPointerType rootAddress = (EDOPointerType)(__bridge void *)_rootObject;
  EDOClassRequest *classRequest = [EDOClassRequest requestWithClassName:@"EDOTestDummy"
                                                               hostPort:hostPort];
  EDOInvocationRequest *allowedRequest =
      [EDOInvocationRequest requestWithTarget:rootAddress
                                     selector:@selector(returnInt)
                                    arguments:@[]
                                     hostPort:hostPort
                                returnByValue:NO];
  EDOInvocationRequest *rejectedRequest =
      [EDOInvocationRequest requestWithTarget:rootAddress
                                     selector:@selector(voidWithValuePlusOne)
                                    arguments:@[]
                                     hostPort:hostPort
                                returnByValue:NO];

  EDOClassResponse *classResponse =
      (EDOClassResponse *)[EDOClientService sendSynchronousRequest:classRequest onPort:hostPort];
  EDOInvocationResponse *allowedResponse =
      (EDOInvocationResponse *)[EDOClientService sendSynchronousRequest:allowedRequest
                                                                 onPort:hostPort];
  EDOInvocationResponse *rejectedResponse =
      (EDOInvocationResponse *)[EDOClientService sendSynchronousRequest:rejectedRequest
                                                                 onPort:hostPort];

  XCTAssertNil(classResponse.object);
  int returnValue = 0;
  [allowedResponse.returnValue getValue:&returnValue size:sizeof(returnValue)];
  XCTAssertEqual(returnValue, 100);
  XCTAssertEqualObjects(rejectedResponse.exception.name, EDOServiceGenericException);
  XCTAssertEqual(_rootObject.value, 100);
}

- (void)testClientProxyForwardsAllowedSelectorsAndRejectsDisallowedAndClassLookups {
  // Keep in-process proxies wrapped as EDOObject so invocations travel over the host socket.
  id clientServiceMock = OCMClassMock([EDOClientService class]);
  OCMStub([clientServiceMock resolveInstanceFromEDOObject:OCMOCK_ANY]).andReturn(nil);

  NSSet<NSString *> *allowlist =
      [NSSet setWithObjects:NSStringFromSelector(@selector(returnInt)),
                            NSStringFromSelector(@selector(voidWithInt:)),
                            NSStringFromSelector(@selector(voidWithProtocol:)),
                            NSStringFromSelector(@selector(voidWithNullCPointer:)), nil];
  EDOHostService *service = [EDOHostService serviceWithPort:0
                                                 rootObject:_rootObject
                                                      queue:_queue
                                       allowedSelectorNames:allowlist];
  [self addTeardownBlock:^{
    [service invalidate];
  }];
  EDOHostPort *hostPort = service.port.hostPort;
  EDOTestDummy *proxy = [EDOClientService rootObjectWithHostPort:hostPort];
  XCTAssertEqual(object_getClass(proxy), [EDOObject class]);

  XCTAssertEqual([proxy returnInt], 100);
  XCTAssertNoThrow([proxy voidWithInt:25]);
  XCTAssertEqual(_rootObject.value, 125);
  XCTAssertNoThrow([proxy voidWithProtocol:@protocol(NSObject)]);
  void *nullPointer = NULL;
  XCTAssertNoThrow([proxy voidWithNullCPointer:nullPointer]);
  XCTAssertThrowsSpecificNamed([proxy voidWithValuePlusOne], EDORemoteException,
                               EDOServiceGenericException);
  XCTAssertEqual(_rootObject.value, 125);
  XCTAssertFalse([(id)proxy isKindOfClass:[NSError class]]);
  XCTAssertNil([EDOClientService classObjectWithName:@"EDOTestDummy" hostPort:hostPort]);
}

- (void)testRestrictedServiceStillReportsAsAvailable {
  EDOHostService *service = [self restrictedServiceAllowingSelector:@selector(returnInt)];

  XCTAssertTrue([EDOClientService isServiceAvailableOnPort:service.port.port]);
}

- (void)testObjectAliveRequestIsRejectedByRestrictedService {
  EDOHostService *service = [self restrictedServiceAllowingSelector:@selector(returnInt)];
  EDOObject *vendedProxy = [service distantObjectForLocalObject:[[EDOTestDummy alloc] init]
                                                       hostPort:nil];
  EDOObjectAliveRequest *vendedAliveRequest = [EDOObjectAliveRequest requestWithObject:vendedProxy];

  // Direct handler returns NO without probing tracked objects.
  EDOObjectAliveResponse *handlerResponse =
      (EDOObjectAliveResponse *)EDOObjectAliveRequest.requestHandler(vendedAliveRequest, service);
  XCTAssertFalse(handlerResponse.alive);

  // Restricted unarchiving rejects EDOObjectAliveRequest.
  NSData *wireData = [NSKeyedArchiver edo_archivedDataWithObject:vendedAliveRequest];
  XCTAssertThrowsSpecificNamed(
      [NSKeyedUnarchiver edo_unarchiveObjectOfClasses:EDOHostService.restrictedRequestClasses
                                             fromData:wireData
                                 allowedSelectorNames:[NSSet setWithObject:@"returnInt"]],
      NSException, NSInvalidUnarchiveOperationException);

  // Over the wire, the host returns an error response instead of answering the probe, using
  // EDOServiceErrorDomain and storing the failure reason in userInfo.
  XCTAssertThrows([EDOClientService sendSynchronousRequest:vendedAliveRequest
                                                    onPort:service.port.hostPort]);
  EDOTestFakeChannel *channel = [[EDOTestFakeChannel alloc] init];
  [service startReceivingRequestsForChannel:channel];
  [channel deliverData:wireData error:nil];
  XCTAssertEqual(channel.sentData.count, 1U);
  id channelResponse = [NSKeyedUnarchiver edo_unarchiveObjectWithData:channel.sentData.lastObject];
  XCTAssertTrue([channelResponse isKindOfClass:[EDOErrorResponse class]]);
  EDOErrorResponse *errorResponse = (EDOErrorResponse *)channelResponse;
  XCTAssertEqualObjects(errorResponse.error.domain, EDOServiceErrorDomain);
  XCTAssertEqual(errorResponse.error.code, EDOServiceErrorRequestNotHandled);
  XCTAssertNotNil(errorResponse.error.userInfo[NSLocalizedFailureReasonErrorKey]);
  XCTAssertTrue(channel.invalidated);
}

- (void)testObjectReleaseRequestIsIgnoredByRestrictedService {
  EDOHostService *service = [self restrictedServiceAllowingSelector:@selector(returnInt)];
  EDOTestDummy *vendedObject = [[EDOTestDummy alloc] initWithValue:7];
  EDOObject *vendedProxy = [service distantObjectForLocalObject:vendedObject hostPort:nil];
  EDOPointerType vendedAddress = vendedProxy.remoteAddress;

  // Direct handler calls do not evict tracked objects on a restricted service.
  EDOObjectReleaseRequest *uncountedRelease =
      [EDOObjectReleaseRequest requestWithRemoteAddress:vendedAddress];
  EDOObjectReleaseRequest *countedRelease =
      [EDOObjectReleaseRequest requestWithCountedRemoteAddress:vendedAddress];
  EDOObjectReleaseRequest *weakRelease =
      [EDOObjectReleaseRequest requestWithWeakRemoteAddress:vendedAddress];
  EDOObjectReleaseRequest.requestHandler(uncountedRelease, service);
  EDOObjectReleaseRequest.requestHandler(countedRelease, service);
  EDOObjectReleaseRequest.requestHandler(weakRelease, service);
  XCTAssertEqual([service localObjectForRemoteAddress:vendedAddress], vendedObject);

  // Over the wire, release requests are ignored without desynchronizing subsequent calls.
  EDOHostPort *hostPort = service.port.hostPort;
  [EDOClientService sendSynchronousRequest:uncountedRelease onPort:hostPort];
  [EDOClientService sendSynchronousRequest:countedRelease onPort:hostPort];
  EDOInvocationRequest *followUpRequest =
      [EDOInvocationRequest requestWithTarget:vendedAddress
                                     selector:@selector(returnInt)
                                    arguments:@[]
                                     hostPort:hostPort
                                returnByValue:NO];
  EDOInvocationResponse *followUpResponse =
      (EDOInvocationResponse *)[EDOClientService sendSynchronousRequest:followUpRequest
                                                                 onPort:hostPort];
  XCTAssertNil(followUpResponse.exception);
  int returnValue = 0;
  [followUpResponse.returnValue getValue:&returnValue size:sizeof(returnValue)];
  XCTAssertEqual(returnValue, 7);
}

#pragma mark - Channel teardown on invalidate and dealloc

- (void)testRestrictedChannelDoesNotDecodeAfterInvalidateOrDealloc {
  NSData *nonSecureData =
      [NSKeyedArchiver edo_archivedDataWithObject:[[TestNonSecureCodingPayload alloc] init]];
  NSSet<NSString *> *allowlist =
      [NSSet setWithObject:NSStringFromSelector(@selector(voidWithValuePlusOne))];
  EDOPointerType rootAddress = (EDOPointerType)(__bridge void *)_rootObject;

  // 1. Explicit -invalidate on a device-registered restricted service closes the idle channel and
  // prevents any racing frame (including a valid allowlisted request) from being decoded or run.
  TestNonSecureCodingPayload.decodeCount = 0;
  XCTestExpectation *registrationGaveUp =
      [self expectationWithDescription:@"Device registration finished."];
  EDOHostService *deviceService =
      [EDOHostService serviceWithName:@"com.google.edotest.restricted.teardown"
                     registerToDevice:@"not_exist"
                           rootObject:_rootObject
                                queue:_queue
                              timeout:0
                         errorHandler:^(NSError *error) {
                           [registrationGaveUp fulfill];
                         }
                 allowedSelectorNames:allowlist];
  EDOTestFakeChannel *deviceChannel = [[EDOTestFakeChannel alloc] init];
  [deviceService startReceivingRequestsForChannel:deviceChannel];
  // Wait for the timeout:0 registration attempt to finish before -invalidate cancels it.
  [self waitForExpectations:@[ registrationGaveUp ] timeout:20];
  XCTAssertFalse(deviceChannel.invalidated);

  NSData *deviceMutationData = [NSKeyedArchiver
      edo_archivedDataWithObject:[EDOInvocationRequest
                                     requestWithTarget:rootAddress
                                              selector:@selector(voidWithValuePlusOne)
                                             arguments:@[]
                                              hostPort:deviceService.port.hostPort
                                         returnByValue:NO]];
  [deviceService invalidate];
  XCTAssertTrue(deviceChannel.invalidated);
  [deviceChannel deliverData:nonSecureData error:nil];
  [deviceChannel deliverData:deviceMutationData error:nil];
  XCTAssertEqual(TestNonSecureCodingPayload.decodeCount, 0);
  XCTAssertEqual(_rootObject.value, 100);
  XCTAssertEqual(deviceChannel.sentData.count, 0U);

  // 2. Deallocating the service closes the channel and never falls back to non-secure decoding
  // or processes an allowed request when strongSelf is nil.
  TestNonSecureCodingPayload.decodeCount = 0;
  EDOTestFakeChannel *deallocChannel = [[EDOTestFakeChannel alloc] init];
  __weak EDOHostService *weakService = nil;
  NSData *ephemeralMutationData = nil;
  @autoreleasepool {
    EDOHostService *ephemeral = [EDOHostService serviceWithPort:0
                                                     rootObject:_rootObject
                                                          queue:nil
                                           allowedSelectorNames:allowlist];
    weakService = ephemeral;
    [ephemeral startReceivingRequestsForChannel:deallocChannel];
    ephemeralMutationData = [NSKeyedArchiver
        edo_archivedDataWithObject:[EDOInvocationRequest
                                       requestWithTarget:rootAddress
                                                selector:@selector(voidWithValuePlusOne)
                                               arguments:@[]
                                                hostPort:ephemeral.port.hostPort
                                           returnByValue:NO]];
  }
  XCTAssertNil(weakService);
  XCTAssertTrue(deallocChannel.invalidated);
  [deallocChannel deliverData:nonSecureData error:nil];
  [deallocChannel deliverData:ephemeralMutationData error:nil];
  XCTAssertEqual(TestNonSecureCodingPayload.decodeCount, 0);
  XCTAssertEqual(_rootObject.value, 100);
  XCTAssertEqual(deallocChannel.sentData.count, 0U);
}

- (void)testInFlightInvocationInvalidatingServiceFlushesReplyThenClosesChannel {
  TestNonSecureCodingPayload.decodeCount = 0;
  EDOTestInvalidatingTarget *target = [[EDOTestInvalidatingTarget alloc] init];
  EDOHostService *service =
      [EDOHostService serviceWithPort:0
                           rootObject:target
                                queue:_queue
                 allowedSelectorNames:[NSSet setWithObject:NSStringFromSelector(
                                                               @selector(invalidateAndReturnInt))]];
  target.service = service;
  EDOTestFakeChannel *channel = [[EDOTestFakeChannel alloc] init];
  target.channel = channel;
  [service startReceivingRequestsForChannel:channel];

  EDOInvocationRequest *request =
      [EDOInvocationRequest requestWithTarget:(EDOPointerType)(__bridge void *)target
                                     selector:@selector(invalidateAndReturnInt)
                                    arguments:@[]
                                     hostPort:service.port.hostPort
                                returnByValue:NO];
  NSData *requestData = [NSKeyedArchiver edo_archivedDataWithObject:request];
  [channel deliverData:requestData error:nil];

  // The channel stayed valid while -invalidate ran mid-invocation, received the ping and reply,
  // did not re-arm receiving, and was invalidated after sending the reply.
  XCTAssertEqual(target.invocationCount, 1);
  XCTAssertFalse(target.channelWasInvalidatedDuringInvocation);
  XCTAssertEqual(channel.sentData.count, 2U);
  EDOInvocationResponse *response =
      [NSKeyedUnarchiver edo_unarchiveObjectWithData:channel.sentData.lastObject];
  XCTAssertNil(response.exception);
  int returnValue = 0;
  [response.returnValue getValue:&returnValue size:sizeof(returnValue)];
  XCTAssertEqual(returnValue, 42);
  XCTAssertEqual(channel.receiveScheduleCount, 1U);
  XCTAssertTrue(channel.invalidated);

  // Any subsequent frame (non-secure or valid allowlisted) or close error delivered to the old
  // handler is ignored cleanly.
  NSData *nonSecureData =
      [NSKeyedArchiver edo_archivedDataWithObject:[[TestNonSecureCodingPayload alloc] init]];
  [channel deliverData:nonSecureData error:nil];
  [channel deliverData:requestData error:nil];
  XCTAssertEqual(TestNonSecureCodingPayload.decodeCount, 0);
  XCTAssertEqual(target.invocationCount, 1);
  XCTAssertEqual(channel.sentData.count, 2U);
  NSError *teardownError = [NSError errorWithDomain:NSPOSIXErrorDomain
                                               code:ECONNRESET
                                           userInfo:nil];
  XCTAssertNoThrow([channel deliverData:nil error:teardownError]);

  // Registering a new channel after -invalidate immediately invalidates it without scheduling
  // reads.
  EDOTestFakeChannel *lateChannel = [[EDOTestFakeChannel alloc] init];
  [service startReceivingRequestsForChannel:lateChannel];
  XCTAssertTrue(lateChannel.invalidated);
  XCTAssertEqual(lateChannel.receiveScheduleCount, 0U);
}

- (void)testEmptyOrNilAllowlistReturnsNilWireNilSelectorAndSilentRelease {
  // 1. Empty or nil allowlist returns nil on both restricted factories instead of starting a
  // listening service.
  NSSet<NSString *> *nilSet = nil;
  XCTAssertNil([EDOHostService serviceWithPort:0
                                    rootObject:_rootObject
                                         queue:_queue
                          allowedSelectorNames:[NSSet set]]);
  XCTAssertNil([EDOHostService serviceWithPort:0
                                    rootObject:_rootObject
                                         queue:_queue
                          allowedSelectorNames:nilSet]);
  XCTAssertNil([EDOHostService serviceWithName:@"com.google.edotest.empty"
                              registerToDevice:@"not_exist"
                                    rootObject:_rootObject
                                         queue:_queue
                                       timeout:0
                                  errorHandler:nil
                          allowedSelectorNames:[NSSet set]]);
  XCTAssertNil([EDOHostService serviceWithName:@"com.google.edotest.nil"
                              registerToDevice:@"not_exist"
                                    rootObject:_rootObject
                                         queue:_queue
                                       timeout:0
                                  errorHandler:nil
                          allowedSelectorNames:nilSet]);

  // 2. Wire-decoded selector:nil (block) invocation is rejected on a restricted service.
  EDOHostService *service = [self restrictedServiceAllowingSelector:@selector(returnInt)];
  EDOInvocationRequest *nilSelRequest =
      [EDOInvocationRequest requestWithTarget:(EDOPointerType)(__bridge void *)_rootObject
                                     selector:NULL
                                    arguments:@[]
                                     hostPort:service.port.hostPort
                                returnByValue:NO];
  NSData *nilSelWireData = [NSKeyedArchiver edo_archivedDataWithObject:nilSelRequest];
  EDOInvocationRequest *decodedNilSel =
      [NSKeyedUnarchiver edo_unarchiveObjectOfClasses:EDOHostService.restrictedRequestClasses
                                             fromData:nilSelWireData
                                 allowedSelectorNames:[NSSet setWithObject:@"returnInt"]];
  EDOInvocationResponse *nilSelResp =
      (EDOInvocationResponse *)EDOInvocationRequest.requestHandler(decodedNilSel, service);
  XCTAssertEqualObjects(nilSelResp.exception.name, EDOServiceGenericException);
  XCTAssertEqualObjects(nilSelResp.exception.reason,
                        @"The selector is not allowed by this restricted service.");

  // 3. EDOObjectReleaseRequest writes no response bytes on a restricted channel and re-arms reads.
  EDOTestFakeChannel *releaseChannel = [[EDOTestFakeChannel alloc] init];
  [service startReceivingRequestsForChannel:releaseChannel];
  EDOObjectReleaseRequest *releaseRequest = [EDOObjectReleaseRequest
      requestWithRemoteAddress:(EDOPointerType)(__bridge void *)_rootObject];
  [releaseChannel deliverData:[NSKeyedArchiver edo_archivedDataWithObject:releaseRequest]
                        error:nil];
  XCTAssertEqual(releaseChannel.sentData.count, 0U);
  XCTAssertEqual(releaseChannel.receiveScheduleCount, 2U);
  XCTAssertFalse(releaseChannel.invalidated);
}

- (void)testQualifiedEncodingsBlockAndClassArgumentsAndPointerReturns {
  EDOTestMarshallingTarget *target = [[EDOTestMarshallingTarget alloc] init];
  NSSet<NSString *> *allowlist =
      [NSSet setWithObjects:NSStringFromSelector(@selector(returnInt)),
                            NSStringFromSelector(@selector(takeIntValue:)),
                            NSStringFromSelector(@selector(takePODStruct:)),
                            NSStringFromSelector(@selector(takePointerStruct:)),
                            NSStringFromSelector(@selector(takeInObject:)),
                            NSStringFromSelector(@selector(takeInSelector:)),
                            NSStringFromSelector(@selector(takeOutObject:)),
                            NSStringFromSelector(@selector(takeBlock:)),
                            NSStringFromSelector(@selector(takeClass:)),
                            NSStringFromSelector(@selector(takeConstVoidPointer:)),
                            NSStringFromSelector(@selector(takeCharPointer:)),
                            NSStringFromSelector(@selector(takeConstCharPointer:)),
                            NSStringFromSelector(@selector(returnConstVoidPointer)),
                            NSStringFromSelector(@selector(returnCharPointer)),
                            NSStringFromSelector(@selector(returnObjectPointer)), nil];
  EDOHostService *service = [EDOHostService serviceWithPort:0
                                                 rootObject:target
                                                      queue:_queue
                                       allowedSelectorNames:allowlist];
  [self addTeardownBlock:^{
    [service invalidate];
  }];
  EDOHostPort *hostPort = service.port.hostPort;
  EDOPointerType targetAddress = (EDOPointerType)(__bridge void *)target;

  // Qualified `in id` (n@): raw NSData does not enter POD pointer-copy path; string works.
  uint64_t fakeAddress = 0xdeadbeef;
  NSData *rawPtrBytes = [NSData dataWithBytes:&fakeAddress length:sizeof(fakeAddress)];
  EDOParameter *qualifiedObjParam = [EDOParameter parameterWithValue:rawPtrBytes objCType:@"n@"];
  EDOInvocationRequest *qualifiedObjReq =
      [EDOInvocationRequest requestWithTarget:targetAddress
                                     selector:@selector(takeInObject:)
                                    arguments:@[ qualifiedObjParam ]
                                     hostPort:hostPort
                                returnByValue:NO];
  EDOInvocationResponse *qualifiedObjResp =
      (EDOInvocationResponse *)EDOInvocationRequest.requestHandler(qualifiedObjReq, service);
  XCTAssertNil(qualifiedObjResp.exception);
  XCTAssertEqualObjects(target.lastObject, rawPtrBytes);

  // Qualified `in SEL` (n:): non-string NSData is rejected instead of copied as a raw SEL pointer.
  EDOParameter *badQualifiedSelParam = [EDOParameter parameterWithValue:rawPtrBytes objCType:@"n:"];
  EDOInvocationRequest *badQualifiedSelReq =
      [EDOInvocationRequest requestWithTarget:targetAddress
                                     selector:@selector(takeInSelector:)
                                    arguments:@[ badQualifiedSelParam ]
                                     hostPort:hostPort
                                returnByValue:NO];
  EDOInvocationResponse *badQualifiedSelResp =
      (EDOInvocationResponse *)EDOInvocationRequest.requestHandler(badQualifiedSelReq, service);
  XCTAssertEqualObjects(badQualifiedSelResp.exception.name, EDOServiceGenericException);
  XCTAssertTrue(
      [badQualifiedSelResp.exception.reason containsString:@"selector argument is not allowed"]);
  XCTAssertEqual(target.lastSelector, (SEL)NULL);

  // Valid allowlisted qualified `in SEL` (boxed as ":") succeeds.
  EDOParameter *validSelParam = [EDOParameter parameterWithValue:@"returnInt" objCType:@":"];
  EDOInvocationRequest *validSelReq =
      [EDOInvocationRequest requestWithTarget:targetAddress
                                     selector:@selector(takeInSelector:)
                                    arguments:@[ validSelParam ]
                                     hostPort:hostPort
                                returnByValue:NO];
  EDOInvocationResponse *validSelResp =
      (EDOInvocationResponse *)EDOInvocationRequest.requestHandler(validSelReq, service);
  XCTAssertNil(validSelResp.exception);
  XCTAssertEqual(target.lastSelector, @selector(returnInt));

  // Non-allowlisted `in SEL` and string impersonators are rejected on a restricted service.
  EDOParameter *disallowedSelParam = [EDOParameter parameterWithValue:@"voidWithValuePlusOne"
                                                             objCType:@":"];
  EDOInvocationRequest *disallowedSelReq =
      [EDOInvocationRequest requestWithTarget:targetAddress
                                     selector:@selector(takeInSelector:)
                                    arguments:@[ disallowedSelParam ]
                                     hostPort:hostPort
                                returnByValue:NO];
  EDOInvocationResponse *disallowedSelResp =
      (EDOInvocationResponse *)EDOInvocationRequest.requestHandler(disallowedSelReq, service);
  XCTAssertEqualObjects(disallowedSelResp.exception.name, EDOServiceGenericException);
  XCTAssertEqualObjects(disallowedSelResp.exception.reason,
                        @"The selector argument is not allowed by this restricted service.");
  XCTAssertEqual(target.lastSelector, @selector(returnInt));

  EDOParameter *impersonatedSelParam = [EDOParameter
      parameterWithValue:(id)[[EDOTestObjectImpersonator alloc] initWithObject:@"returnInt"]
                objCType:@":"];
  EDOInvocationRequest *impersonatedSelReq =
      [EDOInvocationRequest requestWithTarget:targetAddress
                                     selector:@selector(takeInSelector:)
                                    arguments:@[ impersonatedSelParam ]
                                     hostPort:hostPort
                                returnByValue:NO];
  EDOInvocationResponse *impersonatedSelResp =
      (EDOInvocationResponse *)EDOInvocationRequest.requestHandler(impersonatedSelReq, service);
  XCTAssertEqualObjects(impersonatedSelResp.exception.name, EDOServiceGenericException);
  XCTAssertEqualObjects(impersonatedSelResp.exception.reason,
                        @"The selector argument is not allowed by this restricted service.");
  XCTAssertEqual(target.lastSelector, @selector(returnInt));

  // Nil `in SEL` passes NULL cleanly.
  EDOParameter *nilSelParam = [EDOParameter parameterWithValue:nil objCType:@":"];
  EDOInvocationRequest *nilSelArgReq =
      [EDOInvocationRequest requestWithTarget:targetAddress
                                     selector:@selector(takeInSelector:)
                                    arguments:@[ nilSelParam ]
                                     hostPort:hostPort
                                returnByValue:NO];
  EDOInvocationResponse *nilSelArgResp =
      (EDOInvocationResponse *)EDOInvocationRequest.requestHandler(nilSelArgReq, service);
  XCTAssertNil(nilSelArgResp.exception);
  XCTAssertEqual(target.lastSelector, (SEL)NULL);

  // Plain POD struct succeeds on a restricted service, while a struct holding a pointer is
  // rejected before invocation.
  EDOTestPODStruct podStruct = {3, 4};
  EDOParameter *podStructParam = [EDOParameter parameterWithBytes:&podStruct
                                                         objCType:@encode(EDOTestPODStruct)];
  EDOInvocationRequest *podStructReq =
      [EDOInvocationRequest requestWithTarget:targetAddress
                                     selector:@selector(takePODStruct:)
                                    arguments:@[ podStructParam ]
                                     hostPort:hostPort
                                returnByValue:NO];
  EDOInvocationResponse *podStructResp =
      (EDOInvocationResponse *)EDOInvocationRequest.requestHandler(podStructReq, service);
  XCTAssertNil(podStructResp.exception);
  XCTAssertEqual(target.lastPODStruct.x, 3);
  XCTAssertEqual(target.lastPODStruct.y, 4);

  EDOTestPointerStruct ptrStruct = {(void *)0xdeadbeef};
  EDOParameter *ptrStructParam = [EDOParameter parameterWithBytes:&ptrStruct
                                                         objCType:@encode(EDOTestPointerStruct)];
  EDOInvocationRequest *ptrStructReq =
      [EDOInvocationRequest requestWithTarget:targetAddress
                                     selector:@selector(takePointerStruct:)
                                    arguments:@[ ptrStructParam ]
                                     hostPort:hostPort
                                returnByValue:NO];
  EDOInvocationResponse *ptrStructResp =
      (EDOInvocationResponse *)EDOInvocationRequest.requestHandler(ptrStructReq, service);
  XCTAssertEqualObjects(ptrStructResp.exception.name, EDOServiceGenericException);
  XCTAssertTrue([ptrStructResp.exception.reason
      containsString:@"Aggregate argument with pointer or object fields is not supported"]);
  XCTAssertEqual(target.pointerStructInvocationCount, 0);

  // Table coverage for EDOAggregateContainsUnsafeField across structs, unions, fixed arrays,
  // quoted field names, named tags, and qualifier-prefixed encodings.
  const char *safeEncodings[] = {
      NULL,
      "",
      "i",
      "{?=ii}",
      "{EDOTestPOD=ii}",
      "{Foo=\"ptr@^*#:\"i}",
      "{Outer={Inner=ii}d}",
      "(PODUnion=id)",
      "[4i]",
      "r{POD=ii}",
  };
  for (size_t i = 0; i < sizeof(safeEncodings) / sizeof(safeEncodings[0]); ++i) {
    XCTAssertFalse(EDOAggregateContainsUnsafeField(safeEncodings[i]), @"Expected safe: %s",
                   safeEncodings[i] ?: "(null)");
  }
  const char *unsafeEncodings[] = {
      "{?=^v}",
      "{Named=^v}",
      "{Foo=*}",
      "{Foo=@}",
      "{Foo=#}",
      "{Foo=:}",
      "{Outer={Inner=ii}{Bad=^v}}",
      "{Foo=\"safe\"^v}",
      "(PtrUnion=i^v)",
      "[4^v]",
      "[4*]",
      "r{?=^v}",
      "n{Foo=@}",
  };
  for (size_t i = 0; i < sizeof(unsafeEncodings) / sizeof(unsafeEncodings[0]); ++i) {
    XCTAssertTrue(EDOAggregateContainsUnsafeField(unsafeEncodings[i]), @"Expected unsafe: %s",
                  unsafeEncodings[i]);
  }

  // Qualified `out id *` (o^@) is treated as an object pointer, not a raw C pointer.
  EDOInvocationRequest *outObjReq =
      [EDOInvocationRequest requestWithTarget:targetAddress
                                     selector:@selector(takeOutObject:)
                                    arguments:@[ [EDOParameter parameterForNilValue] ]
                                     hostPort:hostPort
                                returnByValue:NO];
  EDOInvocationResponse *outObjResp =
      (EDOInvocationResponse *)EDOInvocationRequest.requestHandler(outObjReq, service);
  XCTAssertNil(outObjResp.exception);
  XCTAssertEqual(outObjResp.outValues.count, 1U);

  // Non-block passed to `@?` block parameter is rejected instead of invoking arbitrary memory.
  EDOInvocationRequest *badBlockReq =
      [EDOInvocationRequest requestWithTarget:targetAddress
                                     selector:@selector(takeBlock:)
                                    arguments:@[ [EDOParameter parameterWithObject:@"not a block"] ]
                                     hostPort:hostPort
                                returnByValue:NO];
  EDOInvocationResponse *badBlockResp =
      (EDOInvocationResponse *)EDOInvocationRequest.requestHandler(badBlockReq, service);
  XCTAssertEqualObjects(badBlockResp.exception.name, EDOServiceGenericException);
  XCTAssertEqualObjects(badBlockResp.exception.reason, @"Expected a block argument.");
  XCTAssertFalse(target.blockInvoked);

  // Non-Class passed to `#` Class parameter is rejected; valid Class and nil are allowed.
  EDOInvocationRequest *badClassReq =
      [EDOInvocationRequest requestWithTarget:targetAddress
                                     selector:@selector(takeClass:)
                                    arguments:@[ [EDOParameter parameterWithObject:@"not a class"] ]
                                     hostPort:hostPort
                                returnByValue:NO];
  EDOInvocationResponse *badClassResp =
      (EDOInvocationResponse *)EDOInvocationRequest.requestHandler(badClassReq, service);
  XCTAssertEqualObjects(badClassResp.exception.name, EDOServiceGenericException);
  XCTAssertEqualObjects(badClassResp.exception.reason, @"Expected a Class argument.");
  XCTAssertNil(target.lastClass);

  EDOInvocationRequest *validClassReq = [EDOInvocationRequest
      requestWithTarget:targetAddress
               selector:@selector(takeClass:)
              arguments:@[ [EDOParameter parameterWithObject:(id)[NSString class]] ]
               hostPort:hostPort
          returnByValue:NO];
  EDOInvocationResponse *validClassResp =
      (EDOInvocationResponse *)EDOInvocationRequest.requestHandler(validClassReq, service);
  XCTAssertNil(validClassResp.exception);
  XCTAssertEqual(target.lastClass, [NSString class]);

  EDOInvocationRequest *nilClassReq =
      [EDOInvocationRequest requestWithTarget:targetAddress
                                     selector:@selector(takeClass:)
                                    arguments:@[ [EDOParameter parameterForNilValue] ]
                                     hostPort:hostPort
                                returnByValue:NO];
  EDOInvocationResponse *nilClassResp =
      (EDOInvocationResponse *)EDOInvocationRequest.requestHandler(nilClassReq, service);
  XCTAssertNil(nilClassResp.exception);
  XCTAssertNil(target.lastClass);

  // Non-object argType for `out id *` is rejected.
  int intVal = 7;
  EDOParameter *intParam = [EDOParameter parameterWithValue:[NSData dataWithBytes:&intVal
                                                                           length:sizeof(intVal)]
                                                   objCType:@"i"];
  EDOInvocationRequest *badOutObjReq =
      [EDOInvocationRequest requestWithTarget:targetAddress
                                     selector:@selector(takeOutObject:)
                                    arguments:@[ intParam ]
                                     hostPort:hostPort
                                returnByValue:NO];
  EDOInvocationResponse *badOutObjResp =
      (EDOInvocationResponse *)EDOInvocationRequest.requestHandler(badOutObjReq, service);
  XCTAssertEqualObjects(badOutObjResp.exception.name, EDOServiceGenericException);
  XCTAssertTrue(
      [badOutObjResp.exception.reason containsString:@"should be id type for object pointer"]);

  // Nil POD value zero-initializes cleanly.
  target.lastIntValue = 99;
  EDOParameter *nilIntParam = [EDOParameter parameterWithValue:nil objCType:@"i"];
  EDOInvocationRequest *nilIntReq = [EDOInvocationRequest requestWithTarget:targetAddress
                                                                   selector:@selector(takeIntValue:)
                                                                  arguments:@[ nilIntParam ]
                                                                   hostPort:hostPort
                                                              returnByValue:NO];
  EDOInvocationResponse *nilIntResp =
      (EDOInvocationResponse *)EDOInvocationRequest.requestHandler(nilIntReq, service);
  XCTAssertNil(nilIntResp.exception);
  XCTAssertEqual(target.lastIntValue, 0);

  // Non-nil `const void *`, `char *`, and `const char *` arguments are rejected on the host.
  EDOParameter *nonNullConstVoidParam = [EDOParameter parameterWithValue:rawPtrBytes
                                                                objCType:@"r^v"];
  EDOInvocationRequest *nonNullConstVoidReq =
      [EDOInvocationRequest requestWithTarget:targetAddress
                                     selector:@selector(takeConstVoidPointer:)
                                    arguments:@[ nonNullConstVoidParam ]
                                     hostPort:hostPort
                                returnByValue:NO];
  XCTAssertEqualObjects(
      ((EDOInvocationResponse *)EDOInvocationRequest.requestHandler(nonNullConstVoidReq, service))
          .exception.name,
      EDOServiceGenericException);

  EDOParameter *nonNullCharPtrParam = [EDOParameter parameterWithValue:rawPtrBytes objCType:@"*"];
  EDOInvocationRequest *nonNullCharPtrReq =
      [EDOInvocationRequest requestWithTarget:targetAddress
                                     selector:@selector(takeCharPointer:)
                                    arguments:@[ nonNullCharPtrParam ]
                                     hostPort:hostPort
                                returnByValue:NO];
  XCTAssertEqualObjects(
      ((EDOInvocationResponse *)EDOInvocationRequest.requestHandler(nonNullCharPtrReq, service))
          .exception.name,
      EDOServiceGenericException);

  EDOParameter *nonNullConstCharPtrParam = [EDOParameter parameterWithValue:rawPtrBytes
                                                                   objCType:@"r*"];
  EDOInvocationRequest *nonNullConstCharPtrReq =
      [EDOInvocationRequest requestWithTarget:targetAddress
                                     selector:@selector(takeConstCharPointer:)
                                    arguments:@[ nonNullConstCharPtrParam ]
                                     hostPort:hostPort
                                returnByValue:NO];
  XCTAssertEqualObjects(((EDOInvocationResponse *)EDOInvocationRequest.requestHandler(
                             nonNullConstCharPtrReq, service))
                            .exception.name,
                        EDOServiceGenericException);

  // Pointer returns (`const void *`, `char *`, and `id *`) are rejected BEFORE invoking the
  // target method.
  EDOInvocationResponse *constVoidReturnResp =
      [self invokeSelector:@selector(returnConstVoidPointer) onTarget:target service:service];
  XCTAssertEqualObjects(constVoidReturnResp.exception.name, EDOServiceGenericException);
  XCTAssertTrue(
      [constVoidReturnResp.exception.reason containsString:@"Doesn't support pointer returns"]);
  EDOInvocationResponse *charPtrReturnResp = [self invokeSelector:@selector(returnCharPointer)
                                                         onTarget:target
                                                          service:service];
  XCTAssertEqualObjects(charPtrReturnResp.exception.name, EDOServiceGenericException);
  XCTAssertTrue(
      [charPtrReturnResp.exception.reason containsString:@"Doesn't support pointer returns"]);
  EDOInvocationResponse *objPtrReturnResp = [self invokeSelector:@selector(returnObjectPointer)
                                                        onTarget:target
                                                         service:service];
  XCTAssertEqualObjects(objPtrReturnResp.exception.name, EDOServiceGenericException);
  XCTAssertTrue(
      [objPtrReturnResp.exception.reason containsString:@"Doesn't support pointer returns"]);
  XCTAssertEqual(target.pointerReturnInvocationCount, 0);

  // Client proxy encoding matches host for qualified parameters, NULL C pointers, and pointer
  // returns (including `id *`), and EDOObject Class proxies are rejected only on restricted
  // services.
  id clientServiceMock = OCMClassMock([EDOClientService class]);
  OCMStub([clientServiceMock resolveInstanceFromEDOObject:OCMOCK_ANY]).andReturn(nil);
  EDOTestMarshallingTarget *proxy = [EDOClientService rootObjectWithHostPort:hostPort];
  XCTAssertNoThrow([proxy takeInObject:@"hello"]);
  XCTAssertEqualObjects(target.lastObject, @"hello");
  XCTAssertNoThrow([proxy takeInSelector:@selector(returnInt)]);
  XCTAssertEqual(target.lastSelector, @selector(returnInt));
  id outObj = nil;
  XCTAssertNoThrow([proxy takeOutObject:&outObj]);
  XCTAssertEqualObjects(outObj, @"out_value");

  EDOHostService *unrestrictedService = [EDOHostService serviceWithPort:0
                                                             rootObject:target
                                                                  queue:_queue];
  [self addTeardownBlock:^{
    [unrestrictedService invalidate];
  }];
  EDOObject *remoteClassProxy = [unrestrictedService distantObjectForLocalObject:[NSString class]
                                                                        hostPort:nil];
  EDOInvocationRequest *restrictedProxyClassReq = [EDOInvocationRequest
      requestWithTarget:targetAddress
               selector:@selector(takeClass:)
              arguments:@[ [EDOParameter parameterWithObject:remoteClassProxy] ]
               hostPort:hostPort
          returnByValue:NO];
  EDOInvocationResponse *restrictedProxyClassResp =
      (EDOInvocationResponse *)EDOInvocationRequest.requestHandler(restrictedProxyClassReq,
                                                                   service);
  XCTAssertEqualObjects(restrictedProxyClassResp.exception.name, EDOServiceGenericException);
  XCTAssertNil(target.lastClass);

  EDOInvocationRequest *unrestrictedProxyClassReq = [EDOInvocationRequest
      requestWithTarget:targetAddress
               selector:@selector(takeClass:)
              arguments:@[ [EDOParameter parameterWithObject:remoteClassProxy] ]
               hostPort:unrestrictedService.port.hostPort
          returnByValue:NO];
  EDOInvocationResponse *unrestrictedProxyClassResp =
      (EDOInvocationResponse *)EDOInvocationRequest.requestHandler(unrestrictedProxyClassReq,
                                                                   unrestrictedService);
  XCTAssertNil(unrestrictedProxyClassResp.exception);
  XCTAssertEqual((id)target.lastClass, (id)remoteClassProxy);

  // Unrestricted services keep accepting non-block and non-Class sentinel objects (such as OCMArg
  // matchers used by OCMStub) for `@?` and `#` parameters on forwarding targets.
  EDOTestForwardingTarget *forwardingTarget = [[EDOTestForwardingTarget alloc] init];
  EDOHostService *forwardingService = [EDOHostService serviceWithPort:0
                                                           rootObject:forwardingTarget
                                                                queue:_queue];
  [self addTeardownBlock:^{
    [forwardingService invalidate];
  }];
  EDOPointerType forwardingTargetAddress = (EDOPointerType)(__bridge void *)forwardingTarget;
  id sentinelArg = [OCMArg any];
  EDOInvocationRequest *unrestrictedBlockSentinelReq =
      [EDOInvocationRequest requestWithTarget:forwardingTargetAddress
                                     selector:@selector(takeBlock:)
                                    arguments:@[ [EDOParameter parameterWithObject:sentinelArg] ]
                                     hostPort:forwardingService.port.hostPort
                                returnByValue:NO];
  EDOInvocationResponse *unrestrictedBlockSentinelResp =
      (EDOInvocationResponse *)EDOInvocationRequest.requestHandler(unrestrictedBlockSentinelReq,
                                                                   forwardingService);
  XCTAssertNil(unrestrictedBlockSentinelResp.exception);
  XCTAssertEqual(forwardingTarget.lastForwardedArgument, sentinelArg);

  forwardingTarget.lastForwardedArgument = nil;
  EDOInvocationRequest *unrestrictedClassSentinelReq =
      [EDOInvocationRequest requestWithTarget:forwardingTargetAddress
                                     selector:@selector(takeClass:)
                                    arguments:@[ [EDOParameter parameterWithObject:sentinelArg] ]
                                     hostPort:forwardingService.port.hostPort
                                returnByValue:NO];
  EDOInvocationResponse *unrestrictedClassSentinelResp =
      (EDOInvocationResponse *)EDOInvocationRequest.requestHandler(unrestrictedClassSentinelReq,
                                                                   forwardingService);
  XCTAssertNil(unrestrictedClassSentinelResp.exception);
  XCTAssertEqual(forwardingTarget.lastForwardedArgument, sentinelArg);

  XCTAssertNoThrow([proxy takeConstVoidPointer:NULL]);
  XCTAssertNoThrow([proxy takeCharPointer:NULL]);
  XCTAssertNoThrow([proxy takeConstCharPointer:NULL]);
  const char *nonNullStr = "hello";
  XCTAssertThrowsSpecificNamed([proxy takeConstVoidPointer:nonNullStr], NSException,
                               EDOTypeEncodingException);
  XCTAssertThrowsSpecificNamed([proxy takeCharPointer:(char *)nonNullStr], NSException,
                               EDOTypeEncodingException);
  XCTAssertThrowsSpecificNamed([proxy takeConstCharPointer:nonNullStr], NSException,
                               EDOTypeEncodingException);
  XCTAssertThrowsSpecificNamed([proxy returnConstVoidPointer], NSException,
                               EDOTypeEncodingException);
  XCTAssertThrowsSpecificNamed([proxy returnCharPointer], NSException, EDOTypeEncodingException);
  XCTAssertThrowsSpecificNamed([proxy returnObjectPointer], NSException, EDOTypeEncodingException);
  XCTAssertEqual(target.pointerReturnInvocationCount, 0);
}

- (void)testRestrictedHostHandlesArchiveFailureAndChannelErrorWithoutCrashing {
  EDOTestMarshallingTarget *target = [[EDOTestMarshallingTarget alloc] init];
  NSSet<NSString *> *allowlist =
      [NSSet setWithObjects:NSStringFromSelector(@selector(returnNonCodingObject)),
                            NSStringFromSelector(@selector(takeInObject:)), nil];
  EDOHostService *service = [EDOHostService serviceWithPort:0
                                                 rootObject:target
                                                      queue:_queue
                                       allowedSelectorNames:allowlist];
  [self addTeardownBlock:^{
    [service invalidate];
  }];

  // 1. Archiving a returnByValue response for a non-NSCoding return object sends an
  // EDOErrorResponse and cleans up channel state rather than throwing uncaught.
  EDOTestFakeChannel *channel = [[EDOTestFakeChannel alloc] init];
  [service startReceivingRequestsForChannel:channel];
  EDOInvocationRequest *nonCodingReq =
      [EDOInvocationRequest requestWithTarget:(EDOPointerType)(__bridge void *)target
                                     selector:@selector(returnNonCodingObject)
                                    arguments:@[]
                                     hostPort:service.port.hostPort
                                returnByValue:YES];
  NSData *nonCodingReqData = [NSKeyedArchiver edo_archivedDataWithObject:nonCodingReq];
  XCTAssertNoThrow([channel deliverData:nonCodingReqData error:nil]);
  XCTAssertEqual(channel.sentData.count, 2U);
  id response = [NSKeyedUnarchiver edo_unarchiveObjectWithData:channel.sentData.lastObject];
  XCTAssertTrue([response isKindOfClass:[EDOErrorResponse class]]);
  EDOErrorResponse *errorResponse = (EDOErrorResponse *)response;
  XCTAssertEqualObjects(errorResponse.error.domain, EDOServiceErrorDomain);
  XCTAssertEqual(errorResponse.error.code, EDOServiceErrorRequestNotHandled);
  XCTAssertNotNil(errorResponse.error.userInfo[NSLocalizedFailureReasonErrorKey]);
  XCTAssertEqual(channel.receiveScheduleCount, 2U);

  // 2. A peer disconnecting mid-frame (error != nil) on an active restricted service does not trip
  // an assertion in debug builds.
  NSError *disconnectError = [NSError errorWithDomain:NSPOSIXErrorDomain
                                                 code:ECONNRESET
                                             userInfo:nil];
  XCTAssertNoThrow([channel deliverData:nil error:disconnectError]);
}

#pragma mark - Services registered to a device

- (void)testServiceRegisteredToDeviceIsRestricted {
  NSSet<NSString *> *allowedSelectorNames =
      [NSSet setWithObject:NSStringFromSelector(@selector(returnInt))];
  XCTestExpectation *registrationGaveUp =
      [self expectationWithDescription:@"The service gave up registering to the device."];
  // No device has this serial, so the service serves no client. Its request handlers are driven
  // directly instead.
  EDOHostService *service = [EDOHostService serviceWithName:@"com.google.edotest.restricted"
                                           registerToDevice:@"not_exist"
                                                 rootObject:_rootObject
                                                      queue:_queue
                                                    timeout:0
                                               errorHandler:^(NSError *error) {
                                                 [registrationGaveUp fulfill];
                                               }
                                       allowedSelectorNames:allowedSelectorNames];
  [self addTeardownBlock:^{
    [service invalidate];
  }];
  EDOClassRequest *classRequest = [EDOClassRequest requestWithClassName:@"EDOTestDummy"
                                                               hostPort:service.port.hostPort];

  EDOClassResponse *classResponse =
      (EDOClassResponse *)EDOClassRequest.requestHandler(classRequest, service);
  EDOInvocationResponse *allowedResponse = [self invokeSelector:@selector(returnInt)
                                                       onTarget:_rootObject
                                                        service:service];
  EDOInvocationResponse *rejectedResponse = [self invokeSelector:@selector(returnNumber)
                                                        onTarget:_rootObject
                                                         service:service];

  XCTAssertNil(classResponse.object);
  XCTAssertNil(allowedResponse.exception);
  XCTAssertEqualObjects(rejectedResponse.exception.name, EDOServiceGenericException);
  // Let the registration attempt finish so that it cannot run during another test.
  [self waitForExpectations:@[ registrationGaveUp ] timeout:20];
}

- (void)testActiveDeviceRegisteredChannelReArmsAndHandlesFollowUpRequests {
  NSSet<NSString *> *allowlist =
      [NSSet setWithObject:NSStringFromSelector(@selector(voidWithValuePlusOne))];
  XCTestExpectation *registrationGaveUp =
      [self expectationWithDescription:@"Device registration finished."];
  EDOHostService *deviceService =
      [EDOHostService serviceWithName:@"com.google.edotest.restricted.active"
                     registerToDevice:@"not_exist"
                           rootObject:_rootObject
                                queue:_queue
                              timeout:0
                         errorHandler:^(NSError *error) {
                           [registrationGaveUp fulfill];
                         }
                 allowedSelectorNames:allowlist];
  [self addTeardownBlock:^{
    [deviceService invalidate];
  }];
  EDOTestFakeChannel *channel = [[EDOTestFakeChannel alloc] init];
  [deviceService startReceivingRequestsForChannel:channel];
  [self waitForExpectations:@[ registrationGaveUp ] timeout:20];

  EDOInvocationRequest *request =
      [EDOInvocationRequest requestWithTarget:(EDOPointerType)(__bridge void *)_rootObject
                                     selector:@selector(voidWithValuePlusOne)
                                    arguments:@[]
                                     hostPort:deviceService.port.hostPort
                                returnByValue:NO];
  NSData *requestData = [NSKeyedArchiver edo_archivedDataWithObject:request];

  [channel deliverData:requestData error:nil];
  XCTAssertEqual(_rootObject.value, 101);
  XCTAssertEqual(channel.sentData.count, 2U);
  XCTAssertEqual(channel.receiveScheduleCount, 2U);
  XCTAssertFalse(channel.invalidated);

  [channel deliverData:requestData error:nil];
  XCTAssertEqual(_rootObject.value, 102);
  XCTAssertEqual(channel.sentData.count, 4U);
  XCTAssertEqual(channel.receiveScheduleCount, 3U);
  XCTAssertFalse(channel.invalidated);
}

- (void)testConcurrentInvalidateWhileReplySendIsInFlightKeepsChannelOpenUntilSendCompletes {
  // 1. Concurrent -invalidate while reply write is in flight keeps channel open until send
  // completes, then invalidates without re-arming.
  EDOHostService *service = [self restrictedServiceAllowingSelector:@selector(returnInt)];
  EDOTestFakeChannel *channel = [[EDOTestFakeChannel alloc] init];
  channel.deferSendCompletion = YES;
  [service startReceivingRequestsForChannel:channel];

  EDOInvocationRequest *request =
      [EDOInvocationRequest requestWithTarget:(EDOPointerType)(__bridge void *)_rootObject
                                     selector:@selector(returnInt)
                                    arguments:@[]
                                     hostPort:service.port.hostPort
                                returnByValue:NO];
  [channel deliverData:[NSKeyedArchiver edo_archivedDataWithObject:request] error:nil];
  XCTAssertEqual(channel.sentData.count, 2U);
  XCTAssertEqual(channel.receiveScheduleCount, 1U);
  XCTAssertFalse(channel.invalidated);

  [service invalidate];
  XCTAssertFalse(channel.invalidated);

  [channel flushPendingSendCompletionWithError:nil];
  XCTAssertTrue(channel.invalidated);
  XCTAssertEqual(channel.receiveScheduleCount, 1U);

  // 2. Non-nil sendError on an active service invalidates the channel without re-arming reads.
  EDOHostService *errorService = [self restrictedServiceAllowingSelector:@selector(returnInt)];
  EDOTestFakeChannel *errorChannel = [[EDOTestFakeChannel alloc] init];
  errorChannel.deferSendCompletion = YES;
  [errorService startReceivingRequestsForChannel:errorChannel];
  EDOInvocationRequest *errorReq =
      [EDOInvocationRequest requestWithTarget:(EDOPointerType)(__bridge void *)_rootObject
                                     selector:@selector(returnInt)
                                    arguments:@[]
                                     hostPort:errorService.port.hostPort
                                returnByValue:NO];
  [errorChannel deliverData:[NSKeyedArchiver edo_archivedDataWithObject:errorReq] error:nil];
  XCTAssertEqual(errorChannel.sentData.count, 2U);
  XCTAssertFalse(errorChannel.invalidated);

  NSError *writeError = [NSError errorWithDomain:NSPOSIXErrorDomain code:EPIPE userInfo:nil];
  [errorChannel flushPendingSendCompletionWithError:writeError];
  XCTAssertTrue(errorChannel.invalidated);
  XCTAssertEqual(errorChannel.receiveScheduleCount, 1U);

  // 3. Releasing the service while a reply send is in flight leaves the channel open until the
  // completion runs with weakSelf == nil, then invalidates the channel cleanly.
  EDOTestFakeChannel *deallocChannel = [[EDOTestFakeChannel alloc] init];
  deallocChannel.deferSendCompletion = YES;
  __weak EDOHostService *weakService = nil;
  @autoreleasepool {
    EDOHostService *ephemeral = [EDOHostService
             serviceWithPort:0
                  rootObject:_rootObject
                       queue:nil
        allowedSelectorNames:[NSSet setWithObject:NSStringFromSelector(@selector(returnInt))]];
    weakService = ephemeral;
    [ephemeral startReceivingRequestsForChannel:deallocChannel];
    EDOInvocationRequest *ephemeralReq =
        [EDOInvocationRequest requestWithTarget:(EDOPointerType)(__bridge void *)_rootObject
                                       selector:@selector(returnInt)
                                      arguments:@[]
                                       hostPort:ephemeral.port.hostPort
                                  returnByValue:NO];
    [deallocChannel deliverData:[NSKeyedArchiver edo_archivedDataWithObject:ephemeralReq]
                          error:nil];
  }
  XCTAssertNil(weakService);
  XCTAssertFalse(deallocChannel.invalidated);

  [deallocChannel flushPendingSendCompletionWithError:nil];
  XCTAssertTrue(deallocChannel.invalidated);
  XCTAssertEqual(deallocChannel.receiveScheduleCount, 1U);
}

#pragma mark - EDOSelectorNamesFromProtocol

- (void)testSelectorNamesFromProtocolExtractsHierarchyAndExcludesNSObject {
  NSSet<NSString *> *expectedBase = [NSSet setWithArray:@[
    @"readonlyProp",
    @"readwriteProp",
    @"setReadwriteProp:",
    @"baseRequiredInstanceMethod",
    @"baseRequiredClassMethod",
    @"baseOptionalInstanceMethod",
    @"baseOptionalClassMethod",
  ]];
  NSSet<NSString *> *actualBase =
      EDOSelectorNamesFromProtocol(@protocol(EDOTestBaseAllowedProtocol));
  XCTAssertEqualObjects(actualBase, expectedBase);
  XCTAssertFalse([actualBase containsObject:@"performSelector:"]);
  XCTAssertFalse([actualBase containsObject:@"conformsToProtocol:"]);
  XCTAssertFalse([actualBase containsObject:@"class"]);
  XCTAssertFalse([actualBase containsObject:@"description"]);

  // Diamond inheritance collects all ancestor protocols without duplicates and still excludes
  // NSObject.
  NSSet<NSString *> *expectedDiamond = [expectedBase
      setByAddingObjectsFromArray:@[ @"leftMethod", @"rightMethod", @"diamondMethod" ]];
  XCTAssertEqualObjects(EDOSelectorNamesFromProtocol(@protocol(EDOTestDiamondAllowedProtocol)),
                        expectedDiamond);

  // NSObject itself and nil return an empty set.
  XCTAssertEqualObjects(EDOSelectorNamesFromProtocol(@protocol(NSObject)), [NSSet set]);
  XCTAssertEqualObjects(EDOSelectorNamesFromProtocol(nil), [NSSet set]);
}

- (void)testRestrictedServiceWithProtocolHelperAllowsProtocolMethodsAndBlocksNSObject {
  NSSet<NSString *> *allowedSelectors =
      EDOSelectorNamesFromProtocol(@protocol(EDOTestDummyAllowedSubsetProtocol));
  EDOHostService *service = [EDOHostService serviceWithPort:0
                                                 rootObject:_rootObject
                                                      queue:_queue
                                       allowedSelectorNames:allowedSelectors];
  [self addTeardownBlock:^{
    [service invalidate];
  }];

  EDOInvocationResponse *allowedResp = [self invokeSelector:@selector(returnInt)
                                                   onTarget:_rootObject
                                                    service:service];
  XCTAssertNil(allowedResp.exception);
  int returnValue = 0;
  [allowedResp.returnValue getValue:&returnValue size:sizeof(returnValue)];
  XCTAssertEqual(returnValue, 100);

  EDOInvocationResponse *descriptionResp = [self invokeSelector:@selector(description)
                                                       onTarget:_rootObject
                                                        service:service];
  XCTAssertEqualObjects(descriptionResp.exception.name, EDOServiceGenericException);

  EDOInvocationResponse *conformsResp = [self invokeSelector:@selector(conformsToProtocol:)
                                                    onTarget:_rootObject
                                                     service:service];
  XCTAssertEqualObjects(conformsResp.exception.name, EDOServiceGenericException);

  // Explicit opt-in of a single NSObject selector composes cleanly with protocol selectors over
  // the real socket/unarchiver wire path (so EDOProtocolObject resolves to Protocol *).
  NSSet<NSString *> *withConforms =
      [allowedSelectors setByAddingObject:NSStringFromSelector(@selector(conformsToProtocol:))];
  EDOHostService *composedService = [EDOHostService serviceWithPort:0
                                                         rootObject:_rootObject
                                                              queue:_queue
                                               allowedSelectorNames:withConforms];
  [self addTeardownBlock:^{
    [composedService invalidate];
  }];
  EDOInvocationRequest *conformsReq = [EDOInvocationRequest
      requestWithTarget:(EDOPointerType)(__bridge void *)_rootObject
               selector:@selector(conformsToProtocol:)
              arguments:@[ [EDOParameter
                            parameterWithObject:[[EDOProtocolObject alloc]
                                                    initWithProtocol:@protocol(NSObject)]] ]
               hostPort:composedService.port.hostPort
          returnByValue:NO];
  EDOInvocationResponse *composedConformsResp = (EDOInvocationResponse *)[EDOClientService
      sendSynchronousRequest:conformsReq
                      onPort:composedService.port.hostPort];
  XCTAssertNil(composedConformsResp.exception);
  BOOL conforms = NO;
  [composedConformsResp.returnValue getValue:&conforms size:sizeof(conforms)];
  XCTAssertTrue(conforms);

  EDOInvocationResponse *composedDescResp = [self invokeSelector:@selector(description)
                                                        onTarget:_rootObject
                                                         service:composedService];
  XCTAssertEqualObjects(composedDescResp.exception.name, EDOServiceGenericException);
}

#pragma mark - Helper methods

/** Creates a service for the root object that lets remote clients invoke only @c selector. */
- (EDOHostService *)restrictedServiceAllowingSelector:(SEL)selector {
  NSSet<NSString *> *allowedSelectorNames = [NSSet setWithObject:NSStringFromSelector(selector)];
  EDOHostService *service = [EDOHostService serviceWithPort:0
                                                 rootObject:_rootObject
                                                      queue:_queue
                                       allowedSelectorNames:allowedSelectorNames];
  [self addTeardownBlock:^{
    [service invalidate];
  }];
  return service;
}

/** Handles an invocation request the way @c service does when a remote client sends it. */
- (EDOInvocationResponse *)invokeSelector:(SEL)selector
                                 onTarget:(id)target
                                  service:(EDOHostService *)service {
  EDOInvocationRequest *request =
      [EDOInvocationRequest requestWithTarget:(EDOPointerType)(__bridge void *)target
                                     selector:selector
                                    arguments:@[]
                                     hostPort:service.port.hostPort
                                returnByValue:NO];
  return (EDOInvocationResponse *)EDOInvocationRequest.requestHandler(request, service);
}

@end
