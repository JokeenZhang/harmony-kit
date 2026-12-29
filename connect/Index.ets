/*
 * Copyright (c) 2026 JokeenZhang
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
 *
 * SPDX-License-Identifier: Apache-2.0
 */

export {
  ConnectDualProbeReport,
  ConnectEndpointCandidate,
  ConnectEndpointCandidateOptions,
  ConnectEndpointConfig,
  ConnectEndpointRole,
  ConnectError,
  ConnectErrorCategory,
  ConnectErrorCode,
  ConnectNetworkSnapshot,
  ConnectProbeReport,
  ConnectProbeResult,
  ConnectResolution,
  ConnectState,
  ConnectStrategy,
  ConnectSwitchIntent,
  ConnectTriggerReason
} from './src/main/ets/model/ConnectModels';
export {
  ConnectEndpointProber,
  ConnectLogger,
  ConnectNetworkMonitor,
  ConnectProbeCancelToken,
  SimpleConnectCancelToken
} from './src/main/ets/ports/ConnectPorts';
export {
  HttpEndpointProber,
  HttpEndpointProberOptions
} from './src/main/ets/network/HttpEndpointProber';
export { SystemNetworkMonitor } from './src/main/ets/network/SystemNetworkMonitor';
export { EndpointUrlRebaser } from './src/main/ets/util/EndpointUrlRebaser';
export {
  EndpointChangedHandler,
  EndpointConnectionCoordinator,
  ProbeFailedHandler,
  StateChangedHandler,
  WillSwitchHandler
} from './src/main/ets/core/EndpointConnectionCoordinator';
