/*
 * Copyright 2026 LiveKit, Inc.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

#import "RTCFrameMetadata.h"

@implementation RTC_OBJC_TYPE (RTCFrameMetadata)

@synthesize userTimestampUs = _userTimestampUs;
@synthesize frameId = _frameId;
@synthesize userData = _userData;

- (instancetype)initWithUserTimestampUs:(uint64_t)userTimestampUs
                                frameId:(uint32_t)frameId
                               userData:(nullable NSData *)userData {
  self = [super init];
  if (self) {
    _userTimestampUs = userTimestampUs;
    _frameId = frameId;
    _userData = [userData copy];
  }
  return self;
}

@end
