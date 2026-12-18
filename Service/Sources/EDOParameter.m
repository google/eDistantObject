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

#import "Service/Sources/EDOParameter.h"

#import "Service/Sources/EDOBlockObject.h"
#import "Service/Sources/EDOObject.h"
#import "Service/Sources/EDOProtocolObject.h"
#import "Service/Sources/EDORuntimeUtils.h"
#import "Service/Sources/EDOServiceException.h"
#import "Service/Sources/NSKeyedUnarchiver+EDOAdditions.h"

static NSString *const kObjCIdType = @"@";
static NSString *const kObjCSelectorType = @":";
static NSString *const kEDOParameterCoderValueKey = @"value";
static NSString *const kEDOParameterCoderTypeKey = @"type";

const char *EDOUnqualifiedTypeEncoding(const char *_Nullable ctype) {
  if (!ctype) {
    return "";
  }
  // Intentionally omit _C_COMPLEX ('j'), which alters the value type and size (e.g., "jd" vs "d")
  // rather than qualifying a pointer, object, selector, or aggregate encoding.
  while (*ctype == _C_CONST || *ctype == _C_IN || *ctype == _C_INOUT || *ctype == _C_OUT ||
         *ctype == _C_BYCOPY || *ctype == _C_BYREF || *ctype == _C_ONEWAY || *ctype == _C_ATOMIC) {
    ++ctype;
  }
  return ctype;
}

BOOL EDOIsClassType(const char *ctype) {
  const char *unqualified = EDOUnqualifiedTypeEncoding(ctype);
  return unqualified[0] == _C_CLASS && unqualified[1] == '\0';
}

BOOL EDOIsObjectPointerType(const char *ctype) {
  const char *unqualified = EDOUnqualifiedTypeEncoding(ctype);
  if (unqualified[0] != _C_PTR) {
    return NO;
  }
  const char *pointee = EDOUnqualifiedTypeEncoding(unqualified + 1);
  return pointee[0] == _C_ID && pointee[1] == '\0';
}

BOOL EDOIsPointerReturnType(const char *ctype) {
  const char *unqualified = EDOUnqualifiedTypeEncoding(ctype);
  return unqualified[0] == _C_PTR || unqualified[0] == _C_CHARPTR;
}

BOOL EDOIsRawPointerType(const char *ctype) {
  return !EDOIsObjectPointerType(ctype) && EDOIsPointerReturnType(ctype);
}

BOOL EDOAggregateContainsUnsafeField(const char *_Nullable ctype) {
  const char *cursor = EDOUnqualifiedTypeEncoding(ctype);
  if (*cursor != _C_STRUCT_B && *cursor != _C_UNION_B && *cursor != _C_ARY_B) {
    return NO;
  }
  BOOL inQuotes = NO;
  BOOL inTagName = NO;
  for (; *cursor != '\0'; ++cursor) {
    char ch = *cursor;
    if (inQuotes) {
      if (ch == '"') {
        inQuotes = NO;
      }
      continue;
    }
    if (ch == '"') {
      inQuotes = YES;
      continue;
    }
    if (inTagName) {
      if (ch == '=' || ch == _C_STRUCT_E || ch == _C_UNION_E) {
        inTagName = NO;
      }
      continue;
    }
    if (ch == _C_STRUCT_B || ch == _C_UNION_B) {
      inTagName = YES;
      continue;
    }
    if (ch == _C_PTR || ch == _C_CHARPTR || ch == _C_ID || ch == _C_CLASS || ch == _C_SEL) {
      return YES;
    }
  }
  return NO;
}

#pragma mark -

/** The placeholder type to save the NULL pointer that points to an object. */
@interface EDONull : NSObject <NSSecureCoding>
@end

@implementation EDONull

+ (BOOL)supportsSecureCoding {
  return YES;
}

/// TODO(haowoo): This will not be needed if use EDOParameter.
- (void)encodeWithCoder:(NSCoder *)aCoder {
}

- (instancetype)initWithCoder:(NSCoder *)aDecoder {
  self = [super init];
  return self;
}

@end

#pragma mark -

@implementation EDOParameter

+ (BOOL)supportsSecureCoding {
  return YES;
}

+ (instancetype)parameterWithValue:(id<NSCoding>)value objCType:(NSString *)objCType {
  return [[self alloc] initWithValue:value objCType:objCType];
}

+ (instancetype)parameterWithBytes:(void *)bytes objCType:(const char *)objCType {
  if (EDO_IS_OBJECT_OR_CLASS(objCType)) {
    id<NSCoding> __strong *value = (id<NSCoding> __strong *)bytes;
    return [self parameterWithValue:*(value) objCType:kObjCIdType];
  } else if (EDO_IS_SELECTOR(objCType)) {
    SEL selector = *(SEL *)bytes;
    return [self parameterWithValue:NSStringFromSelector(selector) objCType:kObjCSelectorType];
  } else {
    NSUInteger typeSize = 0L;
    NSGetSizeAndAlignment(objCType, &typeSize, NULL);
    return [self parameterWithValue:(bytes ? [NSData dataWithBytes:bytes length:typeSize] : nil)
                           objCType:[NSString stringWithUTF8String:objCType]];
  }
}

+ (instancetype)parameterWithObject:(id<NSCoding>)object {
  return [self parameterWithValue:object objCType:@"@"];
}

+ (instancetype)parameterForNilValue {
  static EDOParameter *kNilValue;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    kNilValue = [self parameterWithValue:nil objCType:kObjCIdType];
  });
  return kNilValue;
}

+ (instancetype)parameterForDoublePointerNullValue {
  static EDOParameter *kNullPointerValue;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    kNullPointerValue = [self parameterWithValue:[[EDONull alloc] init] objCType:kObjCIdType];
  });
  return kNullPointerValue;
}

static NSSet<Class> *RestrictedParameterValueClasses(void) {
  static NSSet<Class> *classes;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    classes = [NSSet setWithObjects:[EDONull class], [EDOProtocolObject class], [NSArray class],
                                    [NSCalendar class], [NSData class], [NSDate class],
                                    [NSDateComponents class], [NSDictionary class], [NSError class],
                                    [NSIndexPath class], [NSIndexSet class], [NSNull class],
                                    [NSNumber class], [NSOrderedSet class], [NSSet class],
                                    [NSString class], [NSTimeZone class], [NSURL class],
                                    [NSUUID class], [NSValue class], nil];
  });
  return classes;
}

- (instancetype)initWithCoder:(NSCoder *)aDecoder {
  self = [super init];
  if (self) {
    NSSet<Class> *allowedClasses;
    if (aDecoder.edo_restricted) {
      allowedClasses = RestrictedParameterValueClasses();
    } else {
      // EDOParameter can carry any type of object as long as it's serializable, so it whitelists
      // all the types inheriting from NSObject. EDOObject and EDOBlockObject are NSProxy's and need
      // to be whitelisted as well.
      allowedClasses =
          [NSSet setWithObjects:[EDOBlockObject class], [EDOObject class], [NSObject class], nil];
    }
    _value = [aDecoder decodeObjectOfClasses:allowedClasses forKey:kEDOParameterCoderValueKey];
    _valueObjCType = [aDecoder decodeObjectOfClass:[NSString class]
                                            forKey:kEDOParameterCoderTypeKey];
  }
  return self;
}

- (instancetype)initWithValue:(id<NSCoding>)value objCType:(NSString *)objCType {
  self = [super init];
  if (self) {
    _value = value;
    _valueObjCType = objCType;
  }
  return self;
}

- (void)encodeWithCoder:(NSCoder *)aCoder {
  [aCoder encodeObject:self.value forKey:kEDOParameterCoderValueKey];
  [aCoder encodeObject:self.valueObjCType forKey:kEDOParameterCoderTypeKey];
}

- (char const *)objCType {
  return self.valueObjCType.UTF8String;
}

- (void)getValue:(void *_Nullable)buffer size:(NSUInteger)size {
  char const *ctype = self.objCType;
  if (!ctype || ctype[0] == '\0') {
    [NSException raise:EDOServiceGenericException
                format:@"The parameter is missing an Objective-C type encoding."];
  }
  if (EDO_IS_OBJECT_OR_CLASS(ctype)) {
    NSAssert(sizeof(id) == sizeof(Class), @"The buffer is not suitable for both Id and Class.");
    if (size != sizeof(id) || !buffer) {
      [NSException raise:EDOServiceGenericException
                  format:@"The destination buffer size (%lu) does not match type (%s) size (%lu).",
                         (unsigned long)size, ctype, (unsigned long)sizeof(id)];
    }
    memcpy(buffer, (void *)&_value, sizeof(id));
  } else if (EDO_IS_SELECTOR(ctype)) {
    if (size != sizeof(SEL) || !buffer) {
      [NSException raise:EDOServiceGenericException
                  format:@"The destination buffer size (%lu) does not match type (%s) size (%lu).",
                         (unsigned long)size, ctype, (unsigned long)sizeof(SEL)];
    }
    if (!self.value) {
      memset(buffer, 0, sizeof(SEL));
      return;
    }
    if (!EDOObjectIsInstanceOfClass(self.value, [NSString class])) {
      [NSException raise:EDOServiceGenericException
                  format:@"The selector parameter value must be a string."];
    }
    SEL selector = NSSelectorFromString((NSString *)self.value);
    memcpy(buffer, (void *)&selector, sizeof(SEL));
  } else {
    NSUInteger typeSize = 0L;
    NSGetSizeAndAlignment(ctype, &typeSize, NULL);
    if (size != typeSize || (typeSize > 0 && !buffer)) {
      [NSException raise:EDOServiceGenericException
                  format:@"The destination buffer size (%lu) does not match type (%s) size (%lu).",
                         (unsigned long)size, ctype, (unsigned long)typeSize];
    }
    if (!self.value) {
      if (typeSize > 0) {
        memset(buffer, 0, typeSize);
      }
      return;
    }
    if (!EDOObjectIsInstanceOfClass(self.value, [NSData class])) {
      [NSException raise:EDOServiceGenericException
                  format:@"The parameter value for type (%s) must be NSData.", ctype];
    }
    NSData *value = (NSData *)self.value;
    if (typeSize != value.length) {
      [NSException raise:EDOServiceGenericException
                  format:@"The buffer size (%lu) does not match type (%s) size (%lu).",
                         (unsigned long)value.length, ctype, (unsigned long)typeSize];
    }
    if (typeSize > 0) {
      [value getBytes:buffer length:typeSize];
    }
  }
}

- (BOOL)isDoublePointerNullValue {
  static Class kNullClass;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    kNullClass = [EDONull class];
  });

  id __unsafe_unretained value;
  [self getValue:&value size:sizeof(value)];
  return [[value class] isEqual:kNullClass];
}

@end
