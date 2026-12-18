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

#import "Service/Sources/EDOHostService.h"

#include <objc/runtime.h>
#include <stddef.h>
#include <stdlib.h>

#import "Channel/Sources/EDOChannel.h"
#import "Channel/Sources/EDOHostPort.h"
#import "Channel/Sources/EDOSocket.h"
#import "Channel/Sources/EDOSocketChannel.h"
#import "Channel/Sources/EDOSocketPort.h"
#import "Device/Sources/EDODeviceConnector.h"
#import "Service/Sources/EDOBlockObject.h"
#import "Service/Sources/EDOClientService+Private.h"
#import "Service/Sources/EDOClientService.h"
#import "Service/Sources/EDOExecutor.h"
#import "Service/Sources/EDOHostNamingService+Private.h"
#import "Service/Sources/EDOHostNamingService.h"
#import "Service/Sources/EDOHostService+Handlers.h"
#import "Service/Sources/EDOHostService+Private.h"
#import "Service/Sources/EDOObject+Private.h"
#import "Service/Sources/EDOObject.h"
#import "Service/Sources/EDOObjectReleaseMessage.h"
#import "Service/Sources/EDORuntimeUtils.h"
#import "Service/Sources/EDOServiceError.h"
#import "Service/Sources/EDOServicePort.h"
#import "Service/Sources/EDOServiceRequest.h"
#import "Service/Sources/EDOTimingFunctions.h"
#import "Service/Sources/NSKeyedArchiver+EDOAdditions.h"
#import "Service/Sources/NSKeyedUnarchiver+EDOAdditions.h"

/** The context key to save the service to the dispatch queue. This shall be removed later. */
static const char *gServiceKey = "com.google.edo.servicekey";

/** The context key to find the service for the originating queue. */
static const char kEDOOriginatingQueueKey = '\0';

/** The context key to find the service for the executing queue.*/
static const char kEDOExecutingQueueKey = '\0';

/** The context key to find the temporary service for current thread. */
static NSString *const kCacheTemporaryHostServiceKey = @"EDOTemporaryHostService";

/** Release the context saved to the dispatch queue. */
static void ReleaseContext(void *context) { CFBridgingRelease(context); }

#pragma mark - EDODispatchQueueWeakRef

/**
 * The weak object wrapper to hold a weak reference to be saved in a container like NSArray.
 */
@interface EDOWeakReference : NSObject
/** The weak object it holds. */
@property(nonatomic, weak, readonly) id object;
@end

@implementation EDOWeakReference

- (instancetype)initWithObject:(id)object {
  self = [super init];
  if (self) {
    _object = object;
  }
  return self;
}

@end

/** Clears a queue-specific weak-ref entry only when it is dead or still owned by @c owner. */
static void EDOClearQueueSpecificIfOwned(dispatch_queue_t queue, const void *key,
                                         __unsafe_unretained id owner) {
  EDOWeakReference *weakRef = (__bridge EDOWeakReference *)dispatch_queue_get_specific(queue, key);
  id currentOwner = weakRef.object;
  if (!currentOwner || currentOwner == owner) {
    dispatch_queue_set_specific(queue, key, NULL, NULL);
  }
}

#pragma mark - EDOHostService

@interface EDOHostService ()
/** The execution queue for the root object. */
@property(nonatomic, readonly, weak) dispatch_queue_t executionQueue;
/** The executor to handle the request. */
@property(nonatomic, readonly) EDOExecutor *executor;
/** The set to save channel handlers in order to keep channels ready to accept request. */
@property(nonatomic, readonly) NSMutableSet<EDOChannelReceiveHandler> *handlerSet;
/** The queue to update handlerSet atomically. */
@property(nonatomic, readonly) dispatch_queue_t handlerSyncQueue;
/**
 * The tracked objects in the service. The key is the address of a tracked object and the value is
 * the object.
 */
@property(nonatomic, readonly) NSMutableDictionary<NSNumber *, id> *localObjects;
/**
 * Per-vend reference counts for tracked entries in @c localObjects.
 * The key is the object address as an @c NSNumber and the value is the active vend count.
 */
@property(nonatomic, readonly) NSMutableDictionary<NSNumber *, NSNumber *> *localObjectsCounts;
/** The queue to update local objects atomically. */
@property(nonatomic, readonly) dispatch_queue_t localObjectsSyncQueue;
/**
 * The tracked weak objects in the service. The key is the address of a tracked object and the
 * value is the object.
 */
@property(nonatomic, readonly) NSMutableDictionary<NSNumber *, EDOObject *> *localWeakObjects;
/** The queue to update weak local objects atomically. */
@property(nonatomic, readonly) dispatch_queue_t localWeakObjectsSyncQueue;
/** The underlying root object. */
@property(nonatomic, readonly) id rootLocalObject;
/** Internal property of the read-only flag of device registration. */
@property(nonatomic, readonly) BOOL registeredToDevice;
/** Internal property of the target device serial number. */
@property(nonatomic, readonly) NSString *deviceSerial;
/** Internal property of the timeout of device connection. */
@property(nonatomic, readonly) NSTimeInterval deviceConnectionTimeout;
/** Internal property of the error handler of device connection failure. */
@property(nonatomic, readonly) void (^deviceErrorHandler)(NSError *);
/** Internal flag that indicates if reconnection is needed for the device connection. */
@property(atomic, readwrite) BOOL keepDeviceConnection;
@end

@implementation EDOHostService {
  // Guards _port, _listenSocket, _originatingWeakQueues, and _invalidated under
  // @synchronized(self) before acquiring edo_servicesSyncQueue (lock order: @synchronized(self) ->
  // edo_servicesSyncQueue; never acquire @synchronized(self) inside edo_servicesSyncQueue).
  /** The listen socket, lazily created on @c -port when not initialized with a port or root. */
  EDOSocket *_listenSocket;
  /** The container for the weakly referenced originating queues. */
  NSArray<EDOWeakReference *> *_originatingWeakQueues;
  /** Tracks whether @c -invalidate / teardown has run so lazy @c -port does not re-register. */
  BOOL _invalidated;
  /** Active channels mapped to their receive handlers, guarded by @c @synchronized(self). */
  NSMapTable<id<EDOChannel>, EDOChannelReceiveHandler> *_channelHandlers;
  /** Channels currently processing a request, guarded by @c @synchronized(self). */
  NSMutableSet<id<EDOChannel>> *_inFlightChannels;
  /**
   * The names of the selectors remote clients may invoke, or @c nil if the service is not
   * restricted. It never changes after initialization.
   */
  NSSet<NSString *> *_allowedSelectorNames;
}

@synthesize port = _port;

+ (NSHashTable<EDOHostService *> *)edo_activeServices {
  static NSHashTable<EDOHostService *> *activeServices;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    activeServices = [NSHashTable weakObjectsHashTable];
  });
  return activeServices;
}

+ (dispatch_queue_t)edo_servicesSyncQueue {
  static dispatch_queue_t servicesSyncQueue;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    servicesSyncQueue =
        dispatch_queue_create("com.google.edo.service.activeServices", DISPATCH_QUEUE_SERIAL);
  });
  return servicesSyncQueue;
}

+ (nullable instancetype)serviceForPort:(nullable EDOServicePort *)port {
  if (!port) {
    return nil;
  }
  __block NSArray<EDOHostService *> *candidates = nil;
  // Snapshot active services under edo_servicesSyncQueue, then inspect edo_currentPort and drop
  // strong candidate references outside it to keep @synchronized(self) -> edo_servicesSyncQueue
  // lock order and avoid re-entrant -dealloc inside the queue.
  dispatch_sync([EDOHostService edo_servicesSyncQueue], ^{
    @autoreleasepool {
      candidates = [[EDOHostService edo_activeServices] allObjects];
    }
  });
  EDOHostService *matchedService = nil;
  for (EDOHostService *candidate in candidates) {
    if ([[candidate edo_currentPort] match:port]) {
      matchedService = candidate;
      break;
    }
  }
  candidates = nil;
  return matchedService;
}

+ (instancetype)serviceForCurrentOriginatingQueue {
  EDOWeakReference *weakRef =
      (__bridge EDOWeakReference *)dispatch_get_specific(&kEDOOriginatingQueueKey);
  return weakRef.object;
}

+ (instancetype)serviceForCurrentExecutingQueue {
  EDOWeakReference *weakRef =
      (__bridge EDOWeakReference *)dispatch_get_specific(&kEDOExecutingQueueKey);
  return weakRef.object;
}

+ (instancetype)serviceForOriginatingQueue:(dispatch_queue_t)queue {
  EDOWeakReference *weakRef =
      (__bridge EDOWeakReference *)dispatch_queue_get_specific(queue, &kEDOOriginatingQueueKey);
  return weakRef.object;
}

+ (instancetype)temporaryServiceForCurrentThread {
  NSMutableDictionary<id, id> *threadDictionary = NSThread.currentThread.threadDictionary;
  EDOHostService *service = [threadDictionary[kCacheTemporaryHostServiceKey] object];
  if (!service) {
    service = [EDOHostService serviceWithPort:0 rootObject:nil queue:nil];
    EDOWeakReference *cache = [[EDOWeakReference alloc] initWithObject:service];
    threadDictionary[kCacheTemporaryHostServiceKey] = cache;
  }
  return service;
}

+ (instancetype)serviceWithPort:(UInt16)port rootObject:(id)object queue:(dispatch_queue_t)queue {
  return [[self alloc] initWithPort:port
                         rootObject:object
                        serviceName:nil
                              queue:queue
                       deviceSerial:nil
            deviceConnectionTimeout:0
                 deviceErrorHandler:nil
               allowedSelectorNames:nil];
}

+ (nullable instancetype)serviceWithPort:(UInt16)port
                              rootObject:(id)object
                                   queue:(dispatch_queue_t)queue
                    allowedSelectorNames:(NSSet<NSString *> *)allowedSelectorNames {
  if (allowedSelectorNames.count == 0) {
    return nil;
  }
  return [[self alloc] initWithPort:port
                         rootObject:object
                        serviceName:nil
                              queue:queue
                       deviceSerial:nil
            deviceConnectionTimeout:0
                 deviceErrorHandler:nil
               allowedSelectorNames:allowedSelectorNames];
}

+ (instancetype)serviceWithRegisteredName:(NSString *)name
                               rootObject:(id)object
                                    queue:(dispatch_queue_t)queue {
  return [[self alloc] initWithPort:0
                         rootObject:object
                        serviceName:name
                              queue:queue
                       deviceSerial:nil
            deviceConnectionTimeout:0
                 deviceErrorHandler:nil
               allowedSelectorNames:nil];
}

+ (instancetype)serviceWithName:(NSString *)name
               registerToDevice:(NSString *)deviceSerial
                     rootObject:(id)rootObject
                          queue:(dispatch_queue_t)queue
                        timeout:(NSTimeInterval)seconds {
  return [self serviceWithName:name
              registerToDevice:deviceSerial
                    rootObject:rootObject
                         queue:queue
                       timeout:seconds
                  errorHandler:nil];
}

+ (instancetype)serviceWithName:(NSString *)name
               registerToDevice:(NSString *)deviceSerial
                     rootObject:(nullable id)rootObject
                          queue:(dispatch_queue_t)queue
                        timeout:(NSTimeInterval)seconds
                   errorHandler:(nullable void (^)(NSError *))errorHandler {
  EDOHostService *service = [[self alloc] initWithPort:0
                                            rootObject:rootObject
                                           serviceName:name
                                                 queue:queue
                                          deviceSerial:deviceSerial
                               deviceConnectionTimeout:seconds
                                    deviceErrorHandler:errorHandler
                                  allowedSelectorNames:nil];
  [service edo_registerServiceAsyncOnDevice];
  return service;
}

+ (nullable instancetype)serviceWithName:(NSString *)name
                        registerToDevice:(NSString *)deviceSerial
                              rootObject:(nullable id)rootObject
                                   queue:(dispatch_queue_t)queue
                                 timeout:(NSTimeInterval)seconds
                            errorHandler:(nullable void (^)(NSError *))errorHandler
                    allowedSelectorNames:(NSSet<NSString *> *)allowedSelectorNames {
  if (allowedSelectorNames.count == 0) {
    return nil;
  }
  EDOHostService *service = [[self alloc] initWithPort:0
                                            rootObject:rootObject
                                           serviceName:name
                                                 queue:queue
                                          deviceSerial:deviceSerial
                               deviceConnectionTimeout:seconds
                                    deviceErrorHandler:errorHandler
                                  allowedSelectorNames:allowedSelectorNames];
  [service edo_registerServiceAsyncOnDevice];
  return service;
}

- (instancetype)initWithPort:(UInt16)port
                  rootObject:(id)object
                 serviceName:(NSString *)serviceName
                       queue:(dispatch_queue_t)queue
                deviceSerial:(NSString *)deviceSerial
     deviceConnectionTimeout:(NSTimeInterval)deviceConnectionTimeout
          deviceErrorHandler:(nullable void (^)(NSError *))deviceErrorHandler
        allowedSelectorNames:(nullable NSSet<NSString *> *)allowedSelectorNames {
  self = [super init];
  if (self) {
    _registeredToDevice = NO;
    // Set this before the service can receive its first request.
    _allowedSelectorNames = [allowedSelectorNames copy];
    _localObjects = [[NSMutableDictionary alloc] init];
    _localObjectsCounts = [[NSMutableDictionary alloc] init];
    _localObjectsSyncQueue =
        dispatch_queue_create("com.google.edo.service.localObjects", DISPATCH_QUEUE_SERIAL);

    _localWeakObjects = [[NSMutableDictionary alloc] init];
    _localWeakObjectsSyncQueue =
        dispatch_queue_create("com.google.edo.service.localWeakObjects", DISPATCH_QUEUE_SERIAL);

    _handlerSet = [[NSMutableSet alloc] init];
    _handlerSyncQueue =
        dispatch_queue_create("com.google.edo.service.handlers", DISPATCH_QUEUE_SERIAL);
    _channelHandlers = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsStrongMemory |
                                                          NSPointerFunctionsObjectPointerPersonality
                                             valueOptions:NSPointerFunctionsStrongMemory];
    _inFlightChannels = [[NSMutableSet alloc] init];

    _executionQueue = queue;
    _executor = [[EDOExecutor alloc] initWithQueue:queue];

    // Only creates the listen socket when the port is given or the root object is given so we need
    // to serve them at launch.
    if (deviceSerial) {
      _deviceSerial = deviceSerial;
      _deviceConnectionTimeout = deviceConnectionTimeout;
      _deviceErrorHandler = deviceErrorHandler;
      _keepDeviceConnection = YES;
      _port = [EDOServicePort servicePortWithPort:0 serviceName:serviceName];
    } else if (port != 0 || object) {
      _listenSocket = [self edo_createListenSocket:port];
      _port = [EDOServicePort servicePortWithPort:_listenSocket.socketPort.port
                                      serviceName:serviceName];
      [EDOHostNamingService.sharedService addServicePort:_port];
      NSLog(@"The EDOHostService (%p) is created and listening on %d", self, _port.hostPort.port);
    }

    _rootLocalObject = object;

    if (_port) {
      dispatch_sync([EDOHostService edo_servicesSyncQueue], ^{
        [[EDOHostService edo_activeServices] addObject:self];
      });
    }

    // TODO(haowoo): The service should hold the executingQueue, but the executionQueue now still
    //               holds the strong reference of the service, and we keep this behaviour for now
    //               as the client is relying on this behavior.
    if (queue) {
      dispatch_queue_set_specific(queue, gServiceKey, (void *)CFBridgingRetain(self),
                                  ReleaseContext);

      EDOWeakReference *selfRef = [[EDOWeakReference alloc] initWithObject:self];
      dispatch_queue_set_specific(queue, &kEDOExecutingQueueKey, (void *)CFBridgingRetain(selfRef),
                                  ReleaseContext);
    }

    self.originatingQueues = nil;
  }
  return self;
}

- (void)dealloc {
  [self edo_invalidateFromDealloc:YES];
}

- (void)invalidate {
  [self edo_invalidateFromDealloc:NO];
}

- (void)edo_invalidateFromDealloc:(BOOL)fromDealloc {
  self.keepDeviceConnection = NO;
  EDOSocket *listenSocket = nil;
  EDOServicePort *port = nil;
  BOOL shouldTeardown = NO;
  NSMutableArray<id<EDOChannel>> *idleChannels = [[NSMutableArray alloc] init];
  NSMutableArray<EDOChannelReceiveHandler> *idleHandlers = [[NSMutableArray alloc] init];
  @synchronized(self) {
    if (!_invalidated) {
      _invalidated = YES;
      shouldTeardown = YES;
      listenSocket = _listenSocket;
      port = _port;
      for (id<EDOChannel> activeChannel in _channelHandlers) {
        if (![_inFlightChannels containsObject:activeChannel]) {
          [idleChannels addObject:activeChannel];
          EDOChannelReceiveHandler handler = [_channelHandlers objectForKey:activeChannel];
          if (handler) {
            [idleHandlers addObject:handler];
          }
        }
      }
      for (id<EDOChannel> idleChannel in idleChannels) {
        [_channelHandlers removeObjectForKey:idleChannel];
      }
      if (!fromDealloc) {
        // Weak entries in edo_activeServices zero automatically when deallocation begins, so only
        // explicit -invalidate calls remove self from edo_activeServices.
        dispatch_sync([EDOHostService edo_servicesSyncQueue], ^{
          [[EDOHostService edo_activeServices] removeObject:self];
        });
      }
    }
  }
  if (!shouldTeardown) {
    return;
  }
  if (!fromDealloc && idleHandlers.count > 0) {
    dispatch_queue_t handlerSyncQueue = self.handlerSyncQueue;
    if (handlerSyncQueue) {
      dispatch_sync(handlerSyncQueue, ^{
        for (EDOChannelReceiveHandler handler in idleHandlers) {
          [self.handlerSet removeObject:handler];
        }
      });
    }
  }
  for (id<EDOChannel> idleChannel in idleChannels) {
    [idleChannel invalidate];
  }
  if (listenSocket.valid) {
    [EDOHostNamingService.sharedService removeServicePort:port];
    [listenSocket invalidate];
    NSLog(@"The EDOHostService (%p) is invalidated on port %d", self, port.hostPort.port);
  }

  [self edo_removeServiceFromOriginatingQueues];

  // Remove the service from the executing queue if this service still owns the key.
  dispatch_queue_t strongExecutionQueue = self.executionQueue;
  if (strongExecutionQueue) {
    EDOClearQueueSpecificIfOwned(strongExecutionQueue, &kEDOExecutingQueueKey, self);
  }
}

- (nullable EDOServicePort *)edo_currentPort {
  @synchronized(self) {
    return _invalidated ? nil : _port;
  }
}

- (EDOServicePort *)port {
  // If the listen socket is not created at launch, we create it only when it's being used for the
  // first time and the auto-assigned zero port is used. This is useful for the temporary services.
  @synchronized(self) {
    if (!_port) {
      if (_invalidated) {
        // Return an unbound port-0 sentinel so post-invalidate callers receive a non-nil port
        // without opening a listen socket or registering an invalidated service.
        _port = [EDOServicePort servicePortWithPort:0 serviceName:nil];
      } else {
        _listenSocket = [self edo_createListenSocket:0];
        _port = [EDOServicePort servicePortWithPort:_listenSocket.socketPort.port serviceName:nil];
        dispatch_sync([EDOHostService edo_servicesSyncQueue], ^{
          [[EDOHostService edo_activeServices] addObject:self];
        });
        NSLog(@"The EDOHostService (%p) is created lazily and listening on %d", self,
              _port.hostPort.port);
      }
    }
    return _port;
  }
}

- (BOOL)isValid {
  EDOSocket *listenSocket = nil;
  @synchronized(self) {
    listenSocket = _listenSocket;
  }
  return listenSocket.valid;
}

- (dispatch_queue_t)executingQueue {
  return _executionQueue;
}

- (void)setOriginatingQueues:(NSArray<dispatch_queue_t> *)originatingQueues {
  originatingQueues = originatingQueues ?: [[NSArray alloc] init];

  // TODO(haowoo): Change to executingQueue entirely once we fix the ownership and remove weak.
  dispatch_queue_t executingQueue = _executionQueue;
  if (executingQueue) {
    originatingQueues = [originatingQueues arrayByAddingObject:executingQueue];
  }

  @synchronized(self) {
    [self edo_clearOriginatingQueues:_originatingWeakQueues];
    _originatingWeakQueues = nil;
    if (_invalidated) {
      return;
    }
    NSMutableArray<EDOWeakReference *> *queues =
        [NSMutableArray arrayWithCapacity:originatingQueues.count];
    EDOWeakReference *selfRef = [[EDOWeakReference alloc] initWithObject:self];
    for (dispatch_queue_t queue in originatingQueues) {
      [queues addObject:[[EDOWeakReference alloc] initWithObject:queue]];
      dispatch_queue_set_specific(queue, &kEDOOriginatingQueueKey,
                                  (void *)CFBridgingRetain(selfRef), ReleaseContext);
    }
    _originatingWeakQueues = [queues copy];
  }
}

- (NSArray<dispatch_queue_t> *)originatingQueues {
  NSArray<EDOWeakReference *> *originatingWeakQueues = nil;
  @synchronized(self) {
    originatingWeakQueues = _originatingWeakQueues;
  }
  NSMutableArray<dispatch_queue_t> *queues = [[NSMutableArray alloc] init];
  for (EDOWeakReference *weakQueue in originatingWeakQueues) {
    dispatch_queue_t queue = weakQueue.object;
    if (!queue) {
      continue;
    }
    [queues addObject:queue];
  }
  return [queues copy];
}

#pragma mark - Private

- (void)edo_removeServiceFromOriginatingQueues {
  @synchronized(self) {
    [self edo_clearOriginatingQueues:_originatingWeakQueues];
    _originatingWeakQueues = nil;
  }
}

- (void)edo_clearOriginatingQueues:(NSArray<EDOWeakReference *> *)originatingWeakQueues {
  for (EDOWeakReference *weakQueue in originatingWeakQueues) {
    dispatch_queue_t queue = weakQueue.object;
    if (!queue) {
      continue;
    }
    EDOClearQueueSpecificIfOwned(queue, &kEDOOriginatingQueueKey, self);
  }
}

- (EDOObject *)distantObjectForLocalObject:(id)object hostPort:(EDOHostPort *)hostPort {
  // The edoObject shouldn't be shared across different services, currently there is only one
  // edoObject associated with the underlying object. We need to have a edoObject for each service
  // per object.
  BOOL isObjectBlock = [EDOBlockObject isBlock:object];
  // We need to make a copy for the block object. This will move the stack block to the heap so
  // we can still access it. For other types of blocks, i.e. global and malloc, it may only increase
  // the retain count.
  // Here we let ARC copy the block properly and we can then safely retain the resulting block.
  if (isObjectBlock) {
    object = [object copy];
  }

  NSNumber *objectKey = [NSNumber numberWithLongLong:(EDOPointerType)object];
  BOOL isCountedVend = (object != self.rootLocalObject);
  if (isCountedVend) {
    dispatch_sync(_localObjectsSyncQueue, ^{
      if (![self.localObjects objectForKey:objectKey]) {
        [self.localObjects setObject:object forKey:objectKey];
      }
      NSUInteger count = self.localObjectsCounts[objectKey].unsignedIntegerValue;
      self.localObjectsCounts[objectKey] = @(count + 1);
    });
  }

  hostPort = hostPort ?: self.port.hostPort;
  EDOServicePort *port = [EDOServicePort servicePortWithPort:self.port hostPort:hostPort];

  EDOObject *distantObject = nil;
  if (isObjectBlock) {
    distantObject = [EDOBlockObject edo_remoteProxyFromUnderlyingObject:object withPort:port];
  } else {
    distantObject = [EDOObject edo_remoteProxyFromUnderlyingObject:object withPort:port];
  }
  if (isCountedVend) {
    [distantObject edo_enableHostCountedVend];
  }
  return distantObject;
}

- (id)localObjectForRemoteAddress:(EDOPointerType)remoteAddress
                             port:(nullable EDOServicePort *)port {
  // Read _port via edo_currentPort to avoid lazily creating a listen socket on idle services.
  if (!port || ![[self edo_currentPort] match:port]) {
    return nil;
  }
  return [self localObjectForRemoteAddress:remoteAddress];
}

- (id)localObjectForRemoteAddress:(EDOPointerType)remoteAddress {
  id rootObject = self.rootLocalObject;
  if (rootObject && (EDOPointerType)rootObject == remoteAddress) {
    return rootObject;
  }
  NSNumber *edoKey = [NSNumber numberWithLongLong:remoteAddress];
  __block id object = nil;
  dispatch_sync(_localObjectsSyncQueue, ^{
    object = self.localObjects[edoKey];
  });
  return object;
}

- (BOOL)isRestricted {
  return _allowedSelectorNames != nil;
}

- (BOOL)allowsClassRequests {
  return _allowedSelectorNames == nil;
}

- (BOOL)allowsSelectorName:(NSString *)selectorName {
  if (!_allowedSelectorNames) {
    return YES;
  }
  // Check the runtime class directly so SEL parameter values or in-memory impersonators that
  // answer -hash and -isEqual: like a string cannot match the allowlist.
  return EDOObjectIsInstanceOfClass(selectorName, [NSString class]) &&
         [_allowedSelectorNames containsObject:selectorName];
}

- (BOOL)releaseObjectWithAddress:(EDOPointerType)remoteAddress {
  NSNumber *edoKey = [NSNumber numberWithLongLong:remoteAddress];
  __block id removedObject = nil;
  __block BOOL found = NO;

  dispatch_sync(_localObjectsSyncQueue, ^{
    id trackedObject = self.localObjects[edoKey];
    if (!trackedObject) {
      return;
    }
    found = YES;
    NSUInteger count = self.localObjectsCounts[edoKey].unsignedIntegerValue;
    if (count > 1) {
      self.localObjectsCounts[edoKey] = @(count - 1);
    } else {
      removedObject = trackedObject;
      [self.localObjects removeObjectForKey:edoKey];
      [self.localObjectsCounts removeObjectForKey:edoKey];
    }
  });
  // Release outside the sync queue so object dealloc cannot re-enter localObjectsSyncQueue.
  removedObject = nil;
  return found;
}

- (BOOL)removeObjectWithAddress:(EDOPointerType)remoteAddress {
  NSNumber *edoKey = [NSNumber numberWithLongLong:remoteAddress];
  __block id removedObject = nil;
  __block BOOL found = NO;

  dispatch_sync(_localObjectsSyncQueue, ^{
    id trackedObject = self.localObjects[edoKey];
    if (trackedObject) {
      found = YES;
      removedObject = trackedObject;
      [self.localObjects removeObjectForKey:edoKey];
    }
    [self.localObjectsCounts removeObjectForKey:edoKey];
  });
  // Release outside the sync queue so object dealloc cannot re-enter localObjectsSyncQueue.
  removedObject = nil;
  return found;
}

- (BOOL)removeWeakObjectWithAddress:(EDOPointerType)remoteAddress {
  NSNumber *edoKey = [NSNumber numberWithLongLong:remoteAddress];
  dispatch_sync(_localWeakObjectsSyncQueue, ^{
    [self.localWeakObjects removeObjectForKey:edoKey];
  });
  return YES;
}

- (BOOL)addWeakObject:(EDOObject *)object {
  NSNumber *edoKey = [NSNumber numberWithLongLong:object.remoteAddress];
  dispatch_sync(_localWeakObjectsSyncQueue, ^{
    [self.localWeakObjects setObject:object forKey:edoKey];
  });
  return YES;
}

- (void)startReceivingRequestsForChannel:(id<EDOChannel>)channel {
  __block __weak EDOChannelReceiveHandler weakHandlerBlock;
  __weak EDOHostService *weakSelf = self;

  // This handler block will be executed recursively by calling itself at the end of the
  // block in order to accept new request after last one is executed.
  // It is the strong reference of @c weakHandlerBlock above.
  EDOChannelReceiveHandler receiveHandler = ^(id<EDOChannel> targetChannel, NSData *data,
                                              NSError *error) {
    EDOChannelReceiveHandler strongHandlerBlock = weakHandlerBlock;
    EDOHostService *strongSelf = weakSelf;
    BOOL isInvalidated = NO;
    if (strongSelf) {
      @synchronized(strongSelf) {
        isInvalidated = strongSelf->_invalidated;
      }
    }
    NSException *exception;
    // TODO(haowoo): Add the proper error handler.
    if (strongSelf && !isInvalidated && !strongSelf.restricted) {
      NSCAssert(error == nil, @"Failed to receive the data (%d) for %@.",
                strongSelf.port.hostPort.port, error);
    }

    // There are 3 situations this branch is entered:
    // 1. The client side close the connection.
    // 2. This host is invalidated.
    // 3. (For TCP socket channel) the client side doesn't send correct header, which is considered
    //    compatibility issue or security attack.
    if (data == nil) {
      // the client socket is closed.
      NSLog(@"[eDistantObject] The channel (%@) with port %d and name %@ is closed", targetChannel,
            strongSelf.port.hostPort.port, strongSelf.port.hostPort.name);
      if (error) {
        NSLog(@"[eDistantObject] The channel is closed with the error: %@", error);
      } else {
        NSLog(@"[eDistantObject] The channel is closed from the other side.");
      }
      if (strongSelf) {
        @synchronized(strongSelf) {
          [strongSelf->_channelHandlers removeObjectForKey:targetChannel];
        }
        dispatch_queue_t handlerSyncQueue = strongSelf.handlerSyncQueue;
        if (handlerSyncQueue) {
          dispatch_sync(handlerSyncQueue, ^{
            [strongSelf.handlerSet removeObject:strongHandlerBlock];
          });
        }
      }

      // This branch only happens to the eDO host that runs on OSX host and acceepts connection from
      // an iOS device. The host of this kind only has at most one connection, unlike the general
      // host that accepts multiple connections. When the only connection is disconnected, this host
      // will automatically reconnect to the same device, unless the host is invalidated.
      if (strongSelf.keepDeviceConnection && strongSelf.registeredToDevice) {
        strongSelf->_registeredToDevice = NO;
        [strongSelf edo_registerServiceAsyncOnDevice];
      }
      return;
    }

    // Never decode wire data after the service has been deallocated or invalidated; in
    // particular, a nil strongSelf must not fall back to unrestricted unarchiving.
    BOOL shouldAccept = NO;
    if (strongSelf) {
      @synchronized(strongSelf) {
        if (!strongSelf->_invalidated) {
          shouldAccept = YES;
          [strongSelf->_inFlightChannels addObject:targetChannel];
        } else {
          [strongSelf->_channelHandlers removeObjectForKey:targetChannel];
        }
      }
    }
    if (!shouldAccept) {
      dispatch_queue_t handlerSyncQueue = strongSelf.handlerSyncQueue;
      if (handlerSyncQueue) {
        dispatch_sync(handlerSyncQueue, ^{
          [strongSelf.handlerSet removeObject:strongHandlerBlock];
        });
      }
      [targetChannel invalidate];
      return;
    }

    EDOServiceRequest *request;
    BOOL matchesService = NO;
    NSSet<NSString *> *allowedSelectorNames = strongSelf->_allowedSelectorNames;

    @try {
      if (allowedSelectorNames) {
        request =
            [NSKeyedUnarchiver edo_unarchiveObjectOfClasses:EDOHostService.restrictedRequestClasses
                                                   fromData:data
                                       allowedSelectorNames:allowedSelectorNames];
      } else {
        request = [NSKeyedUnarchiver edo_unarchiveObjectWithData:data];
      }
      matchesService = [request matchesService:strongSelf.port];
    } @catch (NSException *e) {
      // TODO(haowoo): Handle exceptions in a better way.
      exception = e;
      request = nil;
    }
    if (!matchesService) {
      @synchronized(strongSelf) {
        [strongSelf->_inFlightChannels removeObject:targetChannel];
        [strongSelf->_channelHandlers removeObjectForKey:targetChannel];
      }
      // TODO(ynzhang): With better error handling, we may not throw exception in this
      // case but return an error response.
      NSError *error;

      if (!request) {
        // Error caused by the unarchiving process.
        NSDictionary<NSErrorUserInfoKey, id> *userInfo =
            exception.reason ? @{NSLocalizedFailureReasonErrorKey : exception.reason} : nil;
        error = [NSError errorWithDomain:EDOServiceErrorDomain
                                    code:EDOServiceErrorRequestNotHandled
                                userInfo:userInfo];
      } else {
        error = [NSError errorWithDomain:NSPOSIXErrorDomain code:0 userInfo:nil];
      }
      EDOServiceResponse *errorResponse = [EDOErrorResponse errorResponse:error forRequest:request];
      NSData *errorData = [NSKeyedArchiver edo_archivedDataWithObject:errorResponse];
      [targetChannel sendData:errorData
          withCompletionHandler:^(id<EDOChannel> _Nonnull _channel, NSError *_Nullable error) {
            dispatch_queue_t handlerSyncQueue = strongSelf.handlerSyncQueue;
            if (handlerSyncQueue) {
              dispatch_sync(handlerSyncQueue, ^{
                [strongSelf.handlerSet removeObject:strongHandlerBlock];
              });
            }
            [targetChannel invalidate];
          }];
    } else {
      // For release request, we don't handle it in executor since response is not needed. On
      // unrestricted services, the request handler processes it in its own queue; restricted
      // services ignore it so remote peers cannot evict tracked objects prematurely.
      if ([request class] == [EDOObjectReleaseRequest class]) {
        if (!allowedSelectorNames) {
          dispatch_queue_t executionQueue = strongSelf.executionQueue;
          if (executionQueue) {
            dispatch_async(executionQueue, ^{
              [EDOObjectReleaseRequest requestHandler](request, weakSelf);
            });
          } else {
            [EDOObjectReleaseRequest requestHandler](request, strongSelf);
          }
        }
        if ([strongSelf edo_finishRequestOnChannel:targetChannel sendError:nil]) {
          [targetChannel receiveDataWithHandler:strongHandlerBlock];
        } else {
          dispatch_queue_t handlerSyncQueue = strongSelf.handlerSyncQueue;
          if (handlerSyncQueue) {
            dispatch_sync(handlerSyncQueue, ^{
              [strongSelf.handlerSet removeObject:strongHandlerBlock];
            });
          }
          [targetChannel invalidate];
        }
      } else {
        // Health check for the channel.
        [targetChannel sendData:EDOClientService.pingMessageData withCompletionHandler:nil];
        NSString *requestClassName = NSStringFromClass([request class]);
        EDORequestHandler handler = EDOHostService.handlers[requestClassName];
        __block EDOServiceResponse *response = nil;
        NSError *error;
        if (handler) {
          __weak EDOServiceRequest *weakRequest = request;
          void (^requestHandler)(void) = ^{
            uint64_t currentTime = mach_absolute_time();
            response = handler(weakRequest, weakSelf);
            response.duration = EDOGetMillisecondsSinceMachTime(currentTime);
          };
          BOOL isHandled = [strongSelf.executor handleBlock:requestHandler error:&error];
          if (!isHandled) {
            response = [EDOErrorResponse errorResponse:error forRequest:request];
          }
        }

        response = response ?: [EDOErrorResponse unhandledErrorResponseForRequest:request];
        NSData *responseData = nil;
        @try {
          responseData = [NSKeyedArchiver edo_archivedDataWithObject:response];
        } @catch (NSException *archiveException) {
          NSDictionary<NSErrorUserInfoKey, id> *userInfo =
              archiveException.reason
                  ? @{NSLocalizedFailureReasonErrorKey : archiveException.reason}
                  : nil;
          NSError *archiveError = [NSError errorWithDomain:EDOServiceErrorDomain
                                                      code:EDOServiceErrorRequestNotHandled
                                                  userInfo:userInfo];
          EDOServiceResponse *errorResponse = [EDOErrorResponse errorResponse:archiveError
                                                                   forRequest:request];
          responseData = [NSKeyedArchiver edo_archivedDataWithObject:errorResponse];
        }
        // Keep targetChannel in _inFlightChannels until sendData: finishes so a concurrent
        // -invalidate cannot close the channel before the reply is written.
        [targetChannel sendData:responseData
            withCompletionHandler:^(id<EDOChannel> _Nonnull _channel,
                                    NSError *_Nullable sendError) {
              EDOHostService *completionSelf = weakSelf;
              if (completionSelf && [completionSelf edo_finishRequestOnChannel:targetChannel
                                                                     sendError:sendError]) {
                [targetChannel receiveDataWithHandler:strongHandlerBlock];
              } else {
                dispatch_queue_t handlerSyncQueue = completionSelf.handlerSyncQueue;
                if (handlerSyncQueue) {
                  dispatch_sync(handlerSyncQueue, ^{
                    [completionSelf.handlerSet removeObject:strongHandlerBlock];
                  });
                }
                [targetChannel invalidate];
              }
            }];
      }
    }
    // Channel will be released and invalidated if service becomes invalid. So the
    // recursive block will eventually finish after service is invalid.
  };
  // Move the receiveHandler block to the heap by explicitly copying before assigning it to the
  // weak pointer as in the latest clang compiler, it's possible the weak pointer can be invalid if
  // the block hasn't been moved to the heap in time.
  // https://reviews.llvm.org/D58514
  receiveHandler = [receiveHandler copy];
  weakHandlerBlock = receiveHandler;

  dispatch_sync(self.handlerSyncQueue, ^{
    [self.handlerSet addObject:receiveHandler];
  });

  BOOL invalidated = NO;
  @synchronized(self) {
    invalidated = _invalidated;
    if (!invalidated) {
      [_channelHandlers setObject:receiveHandler forKey:channel];
    }
  }
  if (invalidated) {
    dispatch_sync(self.handlerSyncQueue, ^{
      [self.handlerSet removeObject:receiveHandler];
    });
    [channel invalidate];
    return;
  }

  // The channel is strongly referenced in receiveHandler until the channel or the host service is
  // invalidated.
  [channel receiveDataWithHandler:receiveHandler];
}

- (EDOSocket *)edo_createListenSocket:(UInt16)port {
  __weak EDOHostService *weakSelf = self;
  return [EDOSocket listenWithTCPPort:port
                                queue:nil
                       connectedBlock:^(EDOSocket *socket, NSError *error) {
                         EDOHostService *strongSelf = weakSelf;
                         if (!strongSelf) {
                           // TODO(haowoo): Add more info to the response when the service becomes
                           // invalid.
                           [socket invalidate];
                           return;
                         }

                         dispatch_queue_t handlerQueue = nil;
                         dispatch_queue_t executionQueue = strongSelf.executionQueue;
                         if (executionQueue) {
                           dispatch_queue_attr_t queueAttributes =
                               dispatch_queue_attr_make_with_qos_class(
                                   DISPATCH_QUEUE_SERIAL,
                                   dispatch_queue_get_qos_class(executionQueue, nil), 0);
                           handlerQueue = dispatch_queue_create(
                               "com.google.edo.socketChannel.handler", queueAttributes);
                         }
                         id<EDOChannel> clientChannel =
                             [EDOSocketChannel channelWithSocket:socket handlerQueue:handlerQueue];
                         [strongSelf startReceivingRequestsForChannel:clientChannel];
                       }];
}

- (void)edo_registerServiceAsyncOnDevice {
  __block NSTimeInterval secondsLeft = self.deviceConnectionTimeout;
  // The time interval of registration retry interval.
  const NSTimeInterval retryInterval = 1;
  __block NSUInteger retryAttempts = 0;
  dispatch_queue_t backgroundQueue = dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0);

  // Keep trying to register the service before timeout. Using dispatch_after instead of CFRunloop
  // since there is no source/timer by default for runloop of a background thread.
  __block __weak void (^weakServiceRegistrationBlock)(void);
  void (^serviceRegistrationBlock)(void) = serviceRegistrationBlock = ^void(void) {
    if (!self.keepDeviceConnection) {
      return;
    }

    NSError *error;
    BOOL success = [self edo_registerServiceOnDevice:self.deviceSerial error:&error];
    if (!success && secondsLeft > 0) {
      // Prints logs of failed connection every 10 seconds.
      if (retryAttempts % 10 == 0) {
        NSLog(@"[eDistantObject] The EDOHostService %@ still fails to register to device %@, "
              @"retrying... error is %@",
              self->_port.hostPort.name, self.deviceSerial, error);
      }
      retryAttempts += 1;
      secondsLeft -= retryInterval;
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW, retryInterval * NSEC_PER_SEC),
                     backgroundQueue, weakServiceRegistrationBlock);
    } else {
      if (success) {
        NSLog(@"[eDistantObject] The EDOHostService %@ is registered to device %@",
              self->_port.hostPort.name, self.deviceSerial);
        self->_registeredToDevice = YES;
      } else {
        NSLog(@"[eDistantObject] Timeout: unable to register service %@ on device %@.",
              self->_port.hostPort.name, self.deviceSerial);
        if (self.deviceErrorHandler) {
          NSError *deviceConnectionError = [NSError errorWithDomain:EDOServiceErrorDomain
                                                               code:EDOServiceErrorConnectTimeout
                                                           userInfo:nil];
          self.deviceErrorHandler(deviceConnectionError);
        }
      }
    }
  };
  // See the comment above about https://reviews.llvm.org/D58514.
  serviceRegistrationBlock = [serviceRegistrationBlock copy];
  weakServiceRegistrationBlock = serviceRegistrationBlock;

  NSLog(@"The EDOHostService %@ starts to register to device %@", self->_port.hostPort.name,
        self.deviceSerial);
  dispatch_async(backgroundQueue, serviceRegistrationBlock);
}

- (BOOL)edo_registerServiceOnDevice:(NSString *)deviceSerial error:(NSError **)error {
  __block NSError *connectionError;
  EDOHostNamingService *namingService =
      [EDOClientService namingServiceWithDeviceSerial:deviceSerial error:&connectionError];
  if (!connectionError) {
    UInt16 port = namingService.serviceConnectionPort;
    // dispatch channel connected to the registration service on device.
    dispatch_io_t deviceChannel =
        [EDODeviceConnector.sharedConnector connectToDevice:deviceSerial
                                                     onPort:port
                                                      error:&connectionError];
    NSString *name = _port.hostPort.name;

    if (!connectionError && deviceChannel) {
      // Channel in the host side to receive requests.
      id<EDOChannel> channel = [[EDOSocketChannel alloc] initWithDispatchIO:deviceChannel];
      NSData *data = [name dataUsingEncoding:NSUTF8StringEncoding];
      dispatch_semaphore_t lock = dispatch_semaphore_create(0);
      [channel sendData:data
          withCompletionHandler:^(id<EDOChannel> channel, NSError *channelError) {
            if (channelError) {
              connectionError = channelError;
            } else {
              [self startReceivingRequestsForChannel:channel];
            }
            dispatch_semaphore_signal(lock);
          }];
      dispatch_semaphore_wait(lock, DISPATCH_TIME_FOREVER);
    }
  }
  if (error) {
    *error = connectionError;
  }
  return connectionError == nil;
}

- (BOOL)edo_finishRequestOnChannel:(id<EDOChannel>)channel sendError:(nullable NSError *)sendError {
  BOOL isChannelValid = channel.valid;
  BOOL shouldContinue = NO;
  @synchronized(self) {
    [_inFlightChannels removeObject:channel];
    if (!sendError && !_invalidated && isChannelValid) {
      // When _listenSocket is nil and port is 0, this is a Mac host service registered to an iOS
      // device; keep receiving while the service and channel stay valid.
      if (!_listenSocket && _port.port == 0) {
        shouldContinue = YES;
      } else {
        shouldContinue = _listenSocket.valid;
      }
    }
    if (!shouldContinue) {
      [_channelHandlers removeObjectForKey:channel];
    }
  }
  return shouldContinue;
}

@end

static void EDOCollectSelectorNamesFromProtocol(Protocol *protocol,
                                                NSMutableSet<NSString *> *visitedProtocolNames,
                                                NSMutableSet<NSString *> *selectorNames) {
  if (!protocol || protocol_isEqual(protocol, @protocol(NSObject))) {
    return;
  }
  const char *rawProtocolName = protocol_getName(protocol);
  NSString *protocolName = rawProtocolName ? [NSString stringWithUTF8String:rawProtocolName] : nil;
  if (protocolName.length == 0 || [visitedProtocolNames containsObject:protocolName]) {
    return;
  }
  [visitedProtocolNames addObject:protocolName];

  static const struct {
    BOOL isRequired;
    BOOL isInstance;
  } kMethodBuckets[] = {
      {YES, YES},
      {NO, YES},
      {YES, NO},
      {NO, NO},
  };
  for (size_t i = 0; i < sizeof(kMethodBuckets) / sizeof(kMethodBuckets[0]); ++i) {
    unsigned int methodCount = 0;
    struct objc_method_description *methods = protocol_copyMethodDescriptionList(
        protocol, kMethodBuckets[i].isRequired, kMethodBuckets[i].isInstance, &methodCount);
    if (methods != NULL) {
      for (unsigned int j = 0; j < methodCount; ++j) {
        if (methods[j].name != NULL) {
          NSString *selectorName = NSStringFromSelector(methods[j].name);
          if (selectorName.length > 0) {
            [selectorNames addObject:selectorName];
          }
        }
      }
      free(methods);
    }
  }

  unsigned int adoptedCount = 0;
  Protocol *__unsafe_unretained *adoptedProtocols =
      protocol_copyProtocolList(protocol, &adoptedCount);
  if (adoptedProtocols != NULL) {
    for (unsigned int i = 0; i < adoptedCount; ++i) {
      EDOCollectSelectorNamesFromProtocol(adoptedProtocols[i], visitedProtocolNames, selectorNames);
    }
    free(adoptedProtocols);
  }
}

NSSet<NSString *> *EDOSelectorNamesFromProtocol(Protocol *_Nullable protocol) {
  if (!protocol) {
    return [NSSet set];
  }
  NSMutableSet<NSString *> *visitedProtocolNames = [NSMutableSet set];
  NSMutableSet<NSString *> *selectorNames = [NSMutableSet set];
  EDOCollectSelectorNamesFromProtocol(protocol, visitedProtocolNames, selectorNames);
  return [selectorNames copy];
}
