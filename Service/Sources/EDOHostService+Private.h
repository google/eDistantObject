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

#import "Service/Sources/EDOHostService.h"
#import "Service/Sources/EDOObject+Private.h"
#import "Service/Sources/EDOObject.h"

NS_ASSUME_NONNULL_BEGIN

@class EDOExecutor;
@class EDOHostPort;
@protocol EDOChannel;

/** The internal use for sending and receiving EDOObject. */
@interface EDOHostService (Private)
/** The underlying root object. */
@property(readonly) id rootLocalObject;
/** The executor to handle the request. */
@property(readonly) EDOExecutor *executor;
/**
 * Whether the service is restricted to an explicit selector allowlist, see
 * +[EDOHostService serviceWithPort:rootObject:queue:allowedSelectorNames:].
 */
@property(readonly, getter=isRestricted) BOOL restricted;
/**
 * Whether the service answers class requests. A restricted service does not, see
 * +[EDOHostService serviceWithPort:rootObject:queue:allowedSelectorNames:].
 */
@property(readonly) BOOL allowsClassRequests;

/** Gets the @c EDOHostService for the current running queue as an executing queue. */
+ (nullable instancetype)serviceForCurrentExecutingQueue;

/**
 * Gets the active in-process @c EDOHostService matching @c port, if any.
 *
 * @param port The service port to match against active services.
 * @return The matching @c EDOHostService, or @c nil if no active service matches @c port.
 */
+ (nullable instancetype)serviceForPort:(nullable EDOServicePort *)port;

/**
 * @return The temporary @c EDOHostService for the current thread.
 *
 * @note This is the fallback approach of fetching a host service when it's
 * infeasible to create the service using the current running queue. A temporary
 * host service is able to handle incoming remote calls while waiting for an
 * outgoing remote call. It is an error if an incoming remote call is sent to a
 * temporary service after the outgoing remote call has completed.
 */
+ (instancetype)temporaryServiceForCurrentThread;

/**
 * Wraps a distant object for the given local object and host port.
 *
 * @param object   The object to be wrapped as a remote object.
 * @param hostPort The port that the remote object connects to. If nil, the default host port from
 *                the service will be used.
 * @return The remote object that proxies the given object.
 */
- (EDOObject *)distantObjectForLocalObject:(id)object hostPort:(nullable EDOHostPort *)hostPort;

/**
 * Resolves the local object for the given address and service port if it belongs to this service.
 *
 * @param remoteAddress The address of the remote object.
 * @param port          The port of the remote object.
 * @return The tracked local object if this service has not been invalidated, @c port matches this
 *         service, and @c remoteAddress is tracked; @c nil otherwise (including after
 *         @c -invalidate, even for same-queue unwraps).
 */
- (nullable id)localObjectForRemoteAddress:(EDOPointerType)remoteAddress
                                      port:(nullable EDOServicePort *)port;

/**
 * Resolves the local object that this service has previously vended or holds as
 * @c self.rootLocalObject for the given address.
 *
 * The address is treated purely as an opaque lookup key against @c self.rootLocalObject and the
 * service's tracked-object table; it is never dereferenced.
 *
 * @param remoteAddress The address that was previously returned to the client in an @c EDOObject.
 * @return The tracked local object (or @c self.rootLocalObject), or @c nil if @c remoteAddress is
 *         not known to this service.
 */
- (nullable id)localObjectForRemoteAddress:(EDOPointerType)remoteAddress;

/**
 * Returns whether a remote client may invoke the selector named @c selectorName, or fetch its
 * method signature, on an object vended by this service.
 *
 * @param selectorName The selector name decoded from a remote request, or @c nil for a block
 *                     invocation.
 * @return @c YES for any name if the service is not restricted. If it is restricted, @c YES only
 *         if @c selectorName is a string and one of the allowed selector names.
 */
- (BOOL)allowsSelectorName:(nullable NSString *)selectorName;

/**
 * Decrements the per-vend reference count for the object at @c remoteAddress and removes it from
 * the host cache when the count reaches zero.
 *
 * @param remoteAddress The @c EDOPointerType containing the object address.
 * @return @c YES if a tracked entry existed (and was decremented or removed); @c NO otherwise.
 */
- (BOOL)releaseObjectWithAddress:(EDOPointerType)remoteAddress;

/**
 * Unconditionally removes an EDOObject with the specified address in the host cache, clearing
 * any outstanding per-vend reference count.
 *
 * @param remoteAddress The @c EDOPointerType containing the object address.
 * @return @c YES if an object was removed; @c NO otherwise.
 */
- (BOOL)removeObjectWithAddress:(EDOPointerType)remoteAddress;

/**
 * Removes a weak EDOObject with the specified address in the host cache for weak objects.
 *
 * @param remoteAddress The @c EDOPointerType containing the object address.
 * @return @c YES if an object was removed; @c NO otherwise.
 */
- (BOOL)removeWeakObjectWithAddress:(EDOPointerType)remoteAddress;

/**
 * Adds a weak EDOObject to the host cache for weak objects, so that it gets retained and will not
 * be released immediately.
 *
 * @param object The @c EDOObject containing the underlying object address.
 * @return @c YES if the weak EDOObject is owned by the weak object cache.
 */
- (BOOL)addWeakObject:(EDOObject *)object;

/**
 * Starts receiving requests and handling them from @c channel.
 *
 * This will properly handle all incoming requests for the given channel, which will be strongly
 * referenced in the method by an internal handler block until the channel or the host service is
 * invalidated.
 *
 * @param channel The channel to schedule receiving requests from clients.
 */
- (void)startReceivingRequestsForChannel:(id<EDOChannel>)channel;

@end

NS_ASSUME_NONNULL_END
