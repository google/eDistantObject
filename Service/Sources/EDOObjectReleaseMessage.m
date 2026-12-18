//
// Copyright 2019 Google LLC.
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

#import "Service/Sources/EDOObjectReleaseMessage.h"
#import "Service/Sources/EDOHostService.h"
#import "Service/Sources/EDOMessage.h"
#import "Service/Sources/EDOObject+Private.h"
#import "Service/Sources/EDOServiceRequest.h"

#import "Service/Sources/EDOHostService+Private.h"

static NSString *const kEDOObjectReleaseCoderWeaklyReferencedKey = @"weaklyReferenced";
static NSString *const kEDOObjectReleaseCoderRemoteAddressKey = @"remoteAddress";
static NSString *const kEDOObjectReleaseCoderCountedReleaseKey = @"countedRelease";

@interface EDOObjectReleaseRequest ()

@property(nonatomic, readonly) EDOPointerType remoteAddress;

/** Indicates whether the object to be released is a weakly referenced object. */
@property(nonatomic, readonly, getter=isWeaklyReferenced) BOOL weaklyReferenced;
/** Indicates whether this request decrements one counted vend rather than force-removing. */
@property(nonatomic, readonly, getter=isCountedRelease) BOOL countedRelease;

@end

@implementation EDOObjectReleaseRequest

+ (BOOL)supportsSecureCoding {
  return YES;
}

- (instancetype)initWithRemoteAddress:(EDOPointerType)remoteAddress
                     weaklyReferenced:(BOOL)weaklyReferenced
                       countedRelease:(BOOL)countedRelease {
  self = [super init];
  if (self) {
    _remoteAddress = remoteAddress;
    _weaklyReferenced = weaklyReferenced;
    _countedRelease = countedRelease;
  }
  return self;
}

+ (instancetype)requestWithRemoteAddress:(EDOPointerType)remoteAddress {
  return [[self alloc] initWithRemoteAddress:remoteAddress weaklyReferenced:NO countedRelease:NO];
}

+ (instancetype)requestWithCountedRemoteAddress:(EDOPointerType)remoteAddress {
  return [[self alloc] initWithRemoteAddress:remoteAddress weaklyReferenced:NO countedRelease:YES];
}

+ (instancetype)requestWithWeakRemoteAddress:(EDOPointerType)remoteAddress {
  return [[self alloc] initWithRemoteAddress:remoteAddress weaklyReferenced:YES countedRelease:NO];
}

- (instancetype)initWithCoder:(NSCoder *)aDecoder {
  self = [super initWithCoder:aDecoder];
  if (self) {
    _remoteAddress = [aDecoder decodeInt64ForKey:kEDOObjectReleaseCoderRemoteAddressKey];
    _weaklyReferenced = [aDecoder decodeBoolForKey:kEDOObjectReleaseCoderWeaklyReferencedKey];
    _countedRelease = [aDecoder decodeBoolForKey:kEDOObjectReleaseCoderCountedReleaseKey];
  }
  return self;
}

- (void)encodeWithCoder:(NSCoder *)aCoder {
  [super encodeWithCoder:aCoder];
  [aCoder encodeInt64:self.remoteAddress forKey:kEDOObjectReleaseCoderRemoteAddressKey];
  [aCoder encodeBool:self.weaklyReferenced forKey:kEDOObjectReleaseCoderWeaklyReferencedKey];
  if (self.countedRelease) {
    [aCoder encodeBool:YES forKey:kEDOObjectReleaseCoderCountedReleaseKey];
  }
}

+ (EDORequestHandler)requestHandler {
  return ^(EDOServiceRequest *request, EDOHostService *service) {
    if (service.restricted) {
      return [[EDOServiceResponse alloc] initWithMessageID:request.messageID];
    }
    EDOObjectReleaseRequest *releaseRequest = (EDOObjectReleaseRequest *)request;
    EDOPointerType edoRemoteAddress = releaseRequest.remoteAddress;
    if (releaseRequest.weaklyReferenced) {
      [service removeWeakObjectWithAddress:edoRemoteAddress];
    } else if (releaseRequest.countedRelease) {
      [service releaseObjectWithAddress:edoRemoteAddress];
    } else {
      [service removeObjectWithAddress:edoRemoteAddress];
    }
    // The return response from the call is not being needed. So we return a generic message.
    return [[EDOServiceResponse alloc] initWithMessageID:request.messageID];
  };
}

@end
