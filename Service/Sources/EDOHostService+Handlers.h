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

NS_ASSUME_NONNULL_BEGIN

/** The internal use for the default request handlers. */
@interface EDOHostService (Handlers)

/** The default handlers for the service requests. */
@property(class, readonly) NSDictionary *handlers;

/** The set of request classes accepted by an unrestricted service. */
@property(class, readonly) NSSet<Class> *requestClasses;

/** The set of request classes accepted by a restricted service. */
@property(class, readonly) NSSet<Class> *restrictedRequestClasses;

@end

NS_ASSUME_NONNULL_END
