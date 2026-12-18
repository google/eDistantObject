//
// Copyright 2018 Google Inc.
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

#import "Service/Sources/EDOMethodSignatureMessage.h"

#import "Service/Sources/EDOHostService+Private.h"
#import "Service/Sources/EDOHostService.h"
#import "Service/Sources/EDOMessage.h"
#import "Service/Sources/EDOObject+Private.h"
#import "Service/Sources/EDORemoteException.h"
#import "Service/Sources/EDORuntimeUtils.h"
#import "Service/Sources/EDOServiceException.h"
#import "Service/Sources/EDOServicePort.h"
#import "Service/Sources/EDOServiceRequest.h"

#import <objc/runtime.h>

static NSString *const kEDOMethodSignatureCoderObjectKey = @"object";
static NSString *const kEDOMethodSignatureCoderPortKey = @"port";
static NSString *const kEDOMethodSignatureCoderSignatureKey = @"signature";
static NSString *const kEDOMethodSignatureCoderExceptionKey = @"exception";
static NSString *const kEDOMethodSignatureCoderSelectorKey = @"selector";

#pragma mark - EDOMethodSignatureResponse

@implementation EDOMethodSignatureResponse

+ (BOOL)supportsSecureCoding {
  return YES;
}

- (instancetype)initWithSignature:(nullable NSString *)signature
                        exception:(nullable EDORemoteException *)exception
                       forRequest:(EDOServiceRequest *)request {
  self = [super initWithMessageID:request.messageID];
  if (self) {
    _signature = signature;
    _exception = exception;
  }
  return self;
}

- (instancetype)initWithCoder:(NSCoder *)aDecoder {
  self = [super initWithCoder:aDecoder];
  if (self) {
    _signature = [aDecoder decodeObjectOfClass:[NSString class]
                                        forKey:kEDOMethodSignatureCoderSignatureKey];
    _exception = [aDecoder decodeObjectOfClass:[EDORemoteException class]
                                        forKey:kEDOMethodSignatureCoderExceptionKey];
  }
  return self;
}

- (void)encodeWithCoder:(NSCoder *)aCoder {
  [super encodeWithCoder:aCoder];
  [aCoder encodeObject:self.signature forKey:kEDOMethodSignatureCoderSignatureKey];
  [aCoder encodeObject:self.exception forKey:kEDOMethodSignatureCoderExceptionKey];
}

- (NSString *)description {
  return [NSString
      stringWithFormat:@"Method signature response (%@): (%@)", self.messageID, self.signature];
}

@end

#pragma mark - EDOMethodSignatureRequest

@interface EDOMethodSignatureRequest ()
/** The pointer to the class. */
@property(nonatomic, readonly) EDOPointerType object;
/** The service port for the underlying object. */
@property(nonatomic, readonly, nullable) EDOServicePort *port;
/** The selector name. */
@property(nonatomic, readonly) NSString *selectorName;
@end

@implementation EDOMethodSignatureRequest

+ (BOOL)supportsSecureCoding {
  return YES;
}

+ (instancetype)requestWithObject:(EDOPointerType)object
                             port:(EDOServicePort *)port
                         selector:(SEL)selector {
  return [[self alloc] initWithObject:object port:port selName:NSStringFromSelector(selector)];
}

+ (EDORequestHandler)requestHandler {
  return ^EDOServiceResponse *(EDOServiceRequest *request, EDOHostService *service) {
    if (![request matchesService:service.port]) {
      return nil;
    }

    EDOMethodSignatureRequest *methodRequest = (EDOMethodSignatureRequest *)request;
    // Check the allowlist before resolving the target address so disallowed selectors cannot probe
    // tracked addresses or acquire the local-objects queue.
    if (service && ![service allowsSelectorName:methodRequest.selectorName]) {
      // The rejected name is left out of the reason: it may not even be a string.
      EDORemoteException *remoteException = [[EDORemoteException alloc]
              initWithName:EDOServiceGenericException
                    reason:@"The selector is not allowed by this restricted service."
          callStackSymbols:@[]];
      return [[EDOMethodSignatureResponse alloc] initWithSignature:nil
                                                         exception:remoteException
                                                        forRequest:request];
    }
    // Resolve the wire address against tracked objects before NSSelectorFromString to avoid
    // interning untrusted selector names when the target address is not tracked.
    id object = [service localObjectForRemoteAddress:methodRequest.object];
    if (!object) {
      NSString *reason =
          [NSString stringWithFormat:@"The target address (%llx) is not tracked by this service.",
                                     methodRequest.object];
      EDORemoteException *remoteException =
          [[EDORemoteException alloc] initWithName:EDOServiceGenericException
                                            reason:reason
                                  callStackSymbols:@[]];
      return [[EDOMethodSignatureResponse alloc] initWithSignature:nil
                                                         exception:remoteException
                                                        forRequest:request];
    }
    SEL sel = NSSelectorFromString(methodRequest.selectorName);

    NSMethodSignature *signature = EDOGetMethodSignature(object, sel);
    NSMutableString *encoding =
        signature ? [NSMutableString stringWithUTF8String:signature.methodReturnType] : nil;
    for (NSUInteger i = 0; i < signature.numberOfArguments; ++i) {
      [encoding appendFormat:@"%s", [signature getArgumentTypeAtIndex:i]];
    }
    return [[EDOMethodSignatureResponse alloc] initWithSignature:encoding
                                                       exception:nil
                                                      forRequest:request];
  };
}

- (instancetype)initWithObject:(EDOPointerType)object
                          port:(EDOServicePort *)port
                       selName:(NSString *)selName {
  self = [super init];
  if (self) {
    _object = object;
    _port = port;
    _selectorName = selName;
  }
  return self;
}

- (instancetype)initWithCoder:(NSCoder *)aDecoder {
  self = [super initWithCoder:aDecoder];
  if (self) {
    _object = [aDecoder decodeInt64ForKey:kEDOMethodSignatureCoderObjectKey];
    _selectorName = [aDecoder decodeObjectOfClass:[NSString class]
                                           forKey:kEDOMethodSignatureCoderSelectorKey];
    _port = [aDecoder decodeObjectOfClass:[EDOServicePort class]
                                   forKey:kEDOMethodSignatureCoderPortKey];
  }
  return self;
}

- (void)encodeWithCoder:(NSCoder *)aCoder {
  [super encodeWithCoder:aCoder];
  [aCoder encodeInt64:self.object forKey:kEDOMethodSignatureCoderObjectKey];
  [aCoder encodeObject:self.selectorName forKey:kEDOMethodSignatureCoderSelectorKey];
  [aCoder encodeObject:self.port forKey:kEDOMethodSignatureCoderPortKey];
}

- (BOOL)matchesService:(EDOServicePort *)originatorPort {
  return [self.port match:originatorPort];
}

- (NSString *)description {
  return [NSString
      stringWithFormat:@"Method signature request (%@): (%@)", self.messageID, self.selectorName];
}

@end
