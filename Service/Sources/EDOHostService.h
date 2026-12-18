//
// Copyright 2018 Google LLC.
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

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class EDOServicePort;

/**
 * The EDOHostService is a service hosting remote objects for remote process.
 *
 * The service manages the distant objects and its life cycles. The distant object is always
 * associated with a service, and any inherited objects will share the same attributes (i.e.
 * another distant object returned by the method). If a local object is passed as a parameter to
 * a remote invocation, it is converted to a distant object from the service associate with the
 * current execution queue; If none exists, an exception is raised.
 */
@interface EDOHostService : NSObject

/** The port to identify the service. */
@property(readonly, nonatomic) EDOServicePort *port;

/** Whether the host service is up and running. */
@property(readonly, nonatomic, getter=isValid) BOOL valid;

/**
 * The dispatch queues associated to remote invocations for wrapping parameters to remote objects.
 *
 * The originating queue is the queue where the client makes a remote invocation and wraps local
 * objects into remote objects. If the queue doesn't have a service, a temporary service is created
 * to wrap objects. However, as this temporary service goes out of scope after the remote call
 * returns, those wrapped objects cannot be re-used again remotely. In order to have the automatic
 * wrapped objects outlive the method scope, a user must add the queue to a service's
 * @c originatingQueues.
 *
 * One queue can only have one service, the latter one will override the previous assigned one.
 */
@property(nonatomic, null_resettable) NSArray<dispatch_queue_t> *originatingQueues;

/**
 * The dispatch queue that the remote invocation will be dispatched to run on.
 *
 * TODO(haowoo): The queue currently holds a strong reference of the service due to early design.
 *               The queue should not hold the strong reference.
 */
@property(nonatomic, readonly, nullable) dispatch_queue_t executingQueue;

/**
 * Creates a service with the object and its associated execution queue.
 *
 * @note Once the service is up and running, @c EDOClientService can be used to retrieve the root
 *       object or the remote class. A generated UUID will be used as the unique service name.
 *
 * @param port   The port the service will listen on. If 0 is given, the port will be automatically
 *               assigned.
 * @param object The root object.
 * @param queue  The dispatch queue that the invocation will be executed on.
 *
 * @return An instance of EDOHostService that starts listening on the given port.
 */
+ (instancetype)serviceWithPort:(UInt16)port
                     rootObject:(nullable id)object
                          queue:(nullable dispatch_queue_t)queue;

/**
 * Creates a service with the service name, the root object and its associated execution queue.
 *
 * @note Once the service is up and running, @c EDOClientService can be used to retrieve the root
 *       object or the remote class.
 *
 * @param name   The service name of the @c EDOHostService. It is used to identify the service.
 * @param object The root object.
 * @param queue  The dispatch queue that the invocation will be executed on.
 *
 * @return An instance of EDOHostService that starts listening on an auto-assigned port.
 */
+ (instancetype)serviceWithRegisteredName:(NSString *)name
                               rootObject:(nullable id)object
                                    queue:(nullable dispatch_queue_t)queue;

/**
 * Creates a restricted service with the object and its associated execution queue.
 *
 * A restricted service still gives remote clients its root object, but limits what they can do
 * with it and with every other object the service vends to them:
 *
 *  - Clients can invoke, and fetch the method signature of, only the selectors named in
 *    @c allowedSelectorNames. Any other selector is rejected with a remote exception before the
 *    target object receives it. Remote blocks cannot be invoked.
 *  - Clients cannot fetch a class by name (a class request is answered as if the class did not
 *    exist), cannot probe tracked addresses with object-alive requests, and cannot evict tracked
 *    objects with object-release requests.
 *  - Wire payloads are decoded with secure coding and a restricted value-type allowlist; remote
 *    object and block proxies (@c EDOObject / @c EDOBlockObject) are rejected as arguments.
 *
 * @note The restriction covers which requests and parameter classes are accepted, not application
 *       semantics. Value arguments are still passed to allowed methods, so those methods must
 *       validate them.
 *
 * @param port                 The port the service will listen on. If 0 is given, the port will be
 *                             automatically assigned.
 * @param object               The root object.
 * @param queue                The dispatch queue that the invocation will be executed on.
 * @param allowedSelectorNames The names of the selectors that remote clients may invoke, as
 *                             returned by @c NSStringFromSelector.
 *
 * @return An instance of EDOHostService that starts listening on the given port, or @c nil if
 *         @c allowedSelectorNames is empty.
 */
+ (nullable instancetype)serviceWithPort:(UInt16)port
                              rootObject:(nullable id)object
                                   queue:(nullable dispatch_queue_t)queue
                    allowedSelectorNames:(NSSet<NSString *> *)allowedSelectorNames;

/**
 * Gets the @c EDOHostService for the given @c queue.
 *
 * @param queue The originating dispatch queue to wrap a remote object.
 * @return The instance of EDOHostService if it has been set up, or @nil if not.
 */
+ (nullable instancetype)serviceForOriginatingQueue:(dispatch_queue_t)queue;

/**
 * Gets the @c EDOHostService for the current running dispatch queue.
 *
 * @return The instance of EDOHostService if it has been set up, or @c nil if not.
 */
+ (nullable instancetype)serviceForCurrentOriginatingQueue;

- (instancetype)init NS_UNAVAILABLE;

/**
 * Invalidates the service and releases all the associated objects.
 *
 * @note Idle connections are closed immediately, active connections are closed after any in-flight
 *       reply finishes, and the service will not accept new connections or decode further frames.
 */
- (void)invalidate;

@end

/** The device support methods for @c EDOHostService. */
@interface EDOHostService (Device)

/** The flag indicating whether the host is successfully registered to the device. */
@property(readonly) BOOL registeredToDevice;

/**
 * Convenience method for +serviceWithName:registerToDevice:rootObject:queue:timeout:errorHandler:.
 */
+ (instancetype)serviceWithName:(NSString *)name
               registerToDevice:(NSString *)deviceSerial
                     rootObject:(nullable id)rootObject
                          queue:(dispatch_queue_t)queue
                        timeout:(NSTimeInterval)seconds;

/**
 * Creates an @c EDOHostService on host machine and registers the service @c name to the connected
 * iOS device with the provided @c deviceSerial.
 *
 * Only the process on the device with naming service started is reachable by this method. If the
 * naming service is not started yet, this method will still return a service and keep trying to
 * register the name until it times out. The naming registration process happens asynchronously in
 * a background queue.
 *
 * @param name         The name of the service.
 * @param deviceSerial The device serial of the connected device. After registration, the channel
 *                     to communicate with the service will be available on the device.
 * @param rootObject   The root object of the service. @c nil for temporary services.
 * @param queue        The dispatch queue that the invocation will be executed on.
 * @param seconds      The seconds to wait to successfully register the service name to the device.
 * @param errorHandler The callback being invoked when the service fails to connect to the target
 *                     device.
 *
 * @return An instance of EDOHostService that starts listening on the given port.
 *
 * TODO(ynzhang): In the future we will move the EDOObject generation process from host side to
 * client side. Then we will be able to register multiple devices for a single host service.
 */
+ (instancetype)serviceWithName:(NSString *)name
               registerToDevice:(NSString *)deviceSerial
                     rootObject:(nullable id)rootObject
                          queue:(dispatch_queue_t)queue
                        timeout:(NSTimeInterval)seconds
                   errorHandler:(nullable void (^)(NSError *))errorHandler;

/**
 * Creates a restricted @c EDOHostService on host machine and registers the service @c name to the
 * connected iOS device with the provided @c deviceSerial.
 *
 * The service registers to the device as described in
 * +serviceWithName:registerToDevice:rootObject:queue:timeout:errorHandler:, and it is restricted
 * as described in +serviceWithPort:rootObject:queue:allowedSelectorNames:.
 *
 * @param name                 The name of the service.
 * @param deviceSerial         The device serial of the connected device.
 * @param rootObject           The root object of the service.
 * @param queue                The dispatch queue that the invocation will be executed on.
 * @param seconds              The seconds to wait to successfully register the service name to the
 *                             device.
 * @param errorHandler         The callback being invoked when the service fails to connect to the
 *                             target device.
 * @param allowedSelectorNames The names of the selectors that remote clients may invoke, as
 *                             returned by @c NSStringFromSelector.
 *
 * @return An instance of EDOHostService that registers the service name to the device, or @c nil if
 *         @c allowedSelectorNames is empty.
 */
+ (nullable instancetype)serviceWithName:(NSString *)name
                        registerToDevice:(NSString *)deviceSerial
                              rootObject:(nullable id)rootObject
                                   queue:(dispatch_queue_t)queue
                                 timeout:(NSTimeInterval)seconds
                            errorHandler:(nullable void (^)(NSError *))errorHandler
                    allowedSelectorNames:(NSSet<NSString *> *)allowedSelectorNames;

@end

/**
 * Returns the names of all selectors declared on @c protocol and any protocols it inherits from,
 * excluding @c NSObject.
 *
 * Includes required and optional instance and class methods (including property accessors). Callers
 * that also want specific @c NSObject selectors such as @c conformsToProtocol: can add them
 * explicitly before passing the set to a restricted @c EDOHostService factory.
 *
 * @param protocol The protocol to inspect.
 * @return A set of selector names as returned by @c NSStringFromSelector, or an empty set if
 *         @c protocol is @c nil or @c NSObject.
 */
FOUNDATION_EXTERN NSSet<NSString *> *EDOSelectorNamesFromProtocol(Protocol *_Nullable protocol);

NS_ASSUME_NONNULL_END
