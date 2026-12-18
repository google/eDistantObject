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

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/** Extension to unarchive objects from @c NSData. */
@interface NSKeyedUnarchiver (EDOAdditions)

/**
 * Decodes the object from the given archive, previously encoded by
 * -[NSKeyedArchiver edo_archivedDataWithObject].
 *
 * @param data The archived data.
 * @return The decoded object if no error occurs. @c nil for any error and the exception will be
 *         thrown.
 */
+ (id)edo_unarchiveObjectWithData:(NSData *)data;

/**
 * Decodes an object of one of @c allowedClasses from @c data using secure coding for a restricted
 * @c EDOHostService.
 *
 * The unarchiver records @c allowedSelectorNames so request decoders can skip decoding argument
 * graphs for disallowed selectors and restrict decoded parameter classes.
 *
 * @param allowedClasses       The permitted top-level classes.
 * @param data                 The archived data.
 * @param allowedSelectorNames The selector allowlist of the restricted host service.
 * @return The decoded object if no error occurs. Raises an exception on decoding failure.
 */
+ (nullable id)edo_unarchiveObjectOfClasses:(NSSet<Class> *)allowedClasses
                                   fromData:(NSData *)data
                       allowedSelectorNames:(NSSet<NSString *> *)allowedSelectorNames;

@end

/** Accessors on @c NSCoder for decoding requests received by a restricted @c EDOHostService. */
@interface NSCoder (EDORestrictedDecoding)

/** Whether this coder is decoding wire data for a restricted @c EDOHostService. */
@property(nonatomic, readonly, getter=edo_isRestricted) BOOL edo_restricted;

/**
 * Returns whether @c selectorName is permitted by the restricted service associated with this
 * coder, or @c YES if this coder is not restricted.
 */
- (BOOL)edo_allowsSelectorName:(nullable NSString *)selectorName;

@end

NS_ASSUME_NONNULL_END
