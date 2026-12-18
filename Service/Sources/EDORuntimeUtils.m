#import "Service/Sources/EDORuntimeUtils.h"

#import <objc/runtime.h>

NSMethodSignature *_Nullable EDOGetMethodSignature(id _Nullable target, SEL _Nullable sel) {
  // eDO uses the last object of the -forwardingTargetForSelector: chain to perform
  // -methodSignatureForSelector:.
  id forwardedObject = target;
  id lastObjectInForwardingChain;
  do {
    Class klass = object_getClass(forwardedObject);
    Method method = sel ? class_getInstanceMethod(klass, sel) : nil;
    if (method) {
      return [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    }
    lastObjectInForwardingChain = forwardedObject;
  } while ((forwardedObject = [forwardedObject forwardingTargetForSelector:sel]));
  return [lastObjectInForwardingChain methodSignatureForSelector:sel];
}

BOOL EDOObjectIsInstanceOfClass(id _Nullable object, Class _Nonnull expectedClass) {
  for (Class objectClass = object_getClass(object); objectClass;
       objectClass = class_getSuperclass(objectClass)) {
    if (objectClass == expectedClass) {
      return YES;
    }
  }
  return NO;
}
