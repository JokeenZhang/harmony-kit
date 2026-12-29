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

import {
  ConnectEndpointCandidate,
  ConnectEndpointRole,
  ConnectNetworkSnapshot,
  ConnectProbeResult
} from '../model/ConnectModels';

/** 探测取消令牌：网络再次切换、配置变更或宿主销毁时中止旧探测。 */
export interface ConnectProbeCancelToken {
  isCancelled(): boolean;
  cancel(): void;
  onCancel(listener: () => void): () => void;
}

export class SimpleConnectCancelToken implements ConnectProbeCancelToken {
  private cancelled: boolean = false;
  private listeners: Array<() => void> = [];

  isCancelled(): boolean {
    return this.cancelled;
  }

  cancel(): void {
    if (this.cancelled) {
      return;
    }
    this.cancelled = true;
    const snapshot: Array<() => void> = this.listeners.slice();
    this.listeners = [];
    for (let index: number = 0; index < snapshot.length; index++) {
      try {
        snapshot[index]();
      } catch (_error) {
        // 单个取消回调异常不得阻断其余清理。
      }
    }
  }

  onCancel(listener: () => void): () => void {
    if (this.cancelled) {
      try {
        listener();
      } catch (_error) {
        // 忽略已取消状态下的回调异常。
      }
      return (): void => {};
    }
    this.listeners.push(listener);
    return (): void => {
      const index: number = this.listeners.indexOf(listener);
      if (index >= 0) {
        this.listeners.splice(index, 1);
      }
    };
  }
}

/** 端点可用性探测端口：宿主可注入业务协议探测（如 WebDAV PROPFIND），也可直接使用内置 HttpEndpointProber。 */
export interface ConnectEndpointProber<T = Object> {
  probe(
    endpoint: string,
    role: ConnectEndpointRole,
    timeoutMs: number,
    cancelToken: ConnectProbeCancelToken,
    candidate?: ConnectEndpointCandidate
  ): Promise<ConnectProbeResult<T>>;
}

/** 系统网络切换监听端口，便于在单测中注入可控 Fake。 */
export interface ConnectNetworkMonitor {
  start(listener: (snapshot: ConnectNetworkSnapshot) => void, onError?: (error: Error) => void): void;
  stop(): void;
  currentSnapshot?(): ConnectNetworkSnapshot;
}

/** 轻量日志端口：便于宿主接入自定义日志系统与单测断言。 */
export interface ConnectLogger {
  info(tag: string, message: string): void;
  warn(tag: string, message: string): void;
}
