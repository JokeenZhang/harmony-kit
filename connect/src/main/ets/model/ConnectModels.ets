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

/** 端点配置角色：库层不区分公网域名或局域网 IP，仅按配置角色与优先级编排。 */
export enum ConnectEndpointRole {
  Default = 'default',
  Optional = 'optional',
  Candidate = 'candidate'
}

/** 触发连接或重新评估的来源。 */
export enum ConnectTriggerReason {
  Startup = 'startup',
  Manual = 'manual',
  NetworkChange = 'networkChange',
  Foreground = 'foreground',
  Failover = 'failover'
}

/** 端点选择与切换策略。 */
export enum ConnectStrategy {
  /** 双端点兼容策略：冷启动/手动优先连默认，成功后后台探可选并按需升级。 */
  DefaultThenUpgrade = 'defaultThenUpgrade',
  /** 按候选优先级顺序逐一探测，首个可用即单次提交。 */
  PriorityFirst = 'priorityFirst',
  /** Happy Eyeballs 并发竞速：高优候选在宽限窗内成功则胜出，单次提交消除抖动。 */
  ParallelRace = 'parallelRace',
  /** 粘性策略：切网/前台优先探测当前活跃端点，仍健康则原地保持，失效后再按优先级切换。 */
  Sticky = 'sticky'
}

/** 协调器连接生命周期状态。 */
export enum ConnectState {
  Idle = 'idle',
  Connecting = 'connecting',
  Connected = 'connected',
  Degraded = 'degraded',
  Offline = 'offline'
}

/** 探测失败与连接错误的可编程分类，供策略层决定快失败或故障转移。 */
export enum ConnectErrorCategory {
  None = 'none',
  NetworkUnreachable = 'networkUnreachable',
  Timeout = 'timeout',
  ServerUnavailable = 'serverUnavailable',
  AuthFailed = 'authFailed',
  TlsError = 'tlsError',
  RedirectBlocked = 'redirectBlocked',
  HttpStatus = 'httpStatus',
  Cancelled = 'cancelled',
  Unknown = 'unknown'
}

/** connect HAR 统一错误码。 */
export enum ConnectErrorCode {
  Disposed = 'DISPOSED',
  NoEndpoints = 'NO_ENDPOINTS',
  Superseded = 'SUPERSEDED',
  AllUnreachable = 'ALL_UNREACHABLE',
  AuthFailed = 'AUTH_FAILED',
  Cancelled = 'CANCELLED'
}

/** connect HAR 类型化错误，避免外部消费方依赖中文错误文案匹配。 */
export class ConnectError extends Error {
  readonly code: ConnectErrorCode;
  readonly category: ConnectErrorCategory;
  readonly causeError?: Error;

  constructor(
    code: ConnectErrorCode,
    message: string,
    category: ConnectErrorCategory = ConnectErrorCategory.Unknown,
    causeError?: Error
  ) {
    super(message);
    this.name = 'ConnectError';
    this.code = code;
    this.category = category;
    this.causeError = causeError;
  }
}

/** 候选端点选项对象，替代长位置参数构造。 */
export interface ConnectEndpointCandidateOptions {
  role?: ConnectEndpointRole;
  priority?: number;
  id?: string;
  probeTimeoutMs?: number;
  probePath?: string;
  headers?: Record<string, string>;
  caPath?: string;
  maxRedirects?: number;
  label?: string;
}

/** 单个候选端点定义，支持端点级超时、健康检查路径、请求头、CA 证书与重定向策略。 */
export class ConnectEndpointCandidate {
  id: string;
  url: string;
  role: ConnectEndpointRole;
  priority: number;
  probeTimeoutMs?: number;
  probePath?: string;
  headers?: Record<string, string>;
  caPath?: string;
  maxRedirects?: number;
  label?: string;

  constructor(
    url: string,
    role: ConnectEndpointRole = ConnectEndpointRole.Candidate,
    priority: number = 0,
    id?: string,
    probeTimeoutMs?: number,
    probePath?: string,
    headers?: Record<string, string>,
    caPath?: string,
    maxRedirects?: number,
    label?: string
  ) {
    this.url = url.trim();
    const trimmedId: string = id !== undefined ? id.trim() : '';
    this.id = trimmedId.length > 0 ? trimmedId : this.url;
    this.role = role;
    this.priority = ConnectEndpointCandidate.clampFinite(priority, Number.NEGATIVE_INFINITY, 0);
    this.probeTimeoutMs = (probeTimeoutMs !== undefined && Number.isFinite(probeTimeoutMs)) ?
      Math.max(200, probeTimeoutMs) : undefined;
    this.probePath = probePath;
    this.headers = ConnectEndpointCandidate.cloneHeaders(headers);
    this.caPath = caPath;
    this.maxRedirects = maxRedirects !== undefined ?
      ConnectEndpointCandidate.clampFinite(maxRedirects, 0, 0) : undefined;
    this.label = label;
  }

  /** 使用选项对象创建候选端点，避免长位置参数错位。 */
  static create(url: string, options?: ConnectEndpointCandidateOptions): ConnectEndpointCandidate {
    return new ConnectEndpointCandidate(
      url,
      options?.role ?? ConnectEndpointRole.Candidate,
      options?.priority ?? 0,
      options?.id,
      options?.probeTimeoutMs,
      options?.probePath,
      options?.headers,
      options?.caPath,
      options?.maxRedirects,
      options?.label
    );
  }

  clone(): ConnectEndpointCandidate {
    return new ConnectEndpointCandidate(
      this.url,
      this.role,
      this.priority,
      this.id,
      this.probeTimeoutMs,
      this.probePath,
      this.headers,
      this.caPath,
      this.maxRedirects,
      this.label
    );
  }

  equals(other: ConnectEndpointCandidate): boolean {
    return this.id === other.id &&
      this.url === other.url &&
      this.role === other.role &&
      this.priority === other.priority &&
      this.probeTimeoutMs === other.probeTimeoutMs &&
      this.probePath === other.probePath &&
      this.caPath === other.caPath &&
      this.maxRedirects === other.maxRedirects &&
      this.label === other.label &&
      ConnectEndpointCandidate.headersEqual(this.headers, other.headers);
  }

  private static clampFinite(value: number, min: number, fallback: number): number {
    if (!Number.isFinite(value)) {
      return fallback;
    }
    return value < min ? min : value;
  }

  private static cloneHeaders(source?: Record<string, string>): Record<string, string> | undefined {
    if (source === undefined) {
      return undefined;
    }
    const copy: Record<string, string> = {};
    const keys: Array<string> = Object.keys(source);
    for (let index: number = 0; index < keys.length; index++) {
      const key: string = keys[index];
      copy[key] = source[key];
    }
    return copy;
  }

  private static headersEqual(left?: Record<string, string>, right?: Record<string, string>): boolean {
    if (left === undefined && right === undefined) {
      return true;
    }
    if (left === undefined || right === undefined) {
      return false;
    }
    const leftKeys: Array<string> = Object.keys(left);
    const rightKeys: Array<string> = Object.keys(right);
    if (leftKeys.length !== rightKeys.length) {
      return false;
    }
    for (let index: number = 0; index < leftKeys.length; index++) {
      const key: string = leftKeys[index];
      if (left[key] !== right[key]) {
        return false;
      }
    }
    return true;
  }
}

class IndexedCandidate {
  readonly index: number;
  readonly candidate: ConnectEndpointCandidate;

  constructor(index: number, candidate: ConnectEndpointCandidate) {
    this.index = index;
    this.candidate = candidate;
  }
}

/** 默认 + 可选双端点或有序多候选端点配置。 */
export class ConnectEndpointConfig {
  defaultEndpoint: string;
  optionalEndpoint: string;
  probeTimeoutMs: number;
  networkSwitchDebounceMs: number;
  failoverCooldownMs: number;
  strategy: ConnectStrategy;
  parallelGraceMs: number;
  foregroundCooldownMs: number;
  candidates: Array<ConnectEndpointCandidate>;

  constructor(
    defaultEndpoint: string = '',
    optionalEndpoint: string = '',
    probeTimeoutMs: number = 3000,
    networkSwitchDebounceMs: number = 600,
    failoverCooldownMs: number = 5000,
    strategy: ConnectStrategy = ConnectStrategy.DefaultThenUpgrade,
    parallelGraceMs: number = 250,
    candidates: Array<ConnectEndpointCandidate> = [],
    foregroundCooldownMs: number = 5000
  ) {
    this.defaultEndpoint = defaultEndpoint.trim();
    this.optionalEndpoint = optionalEndpoint.trim();
    this.probeTimeoutMs = ConnectEndpointConfig.clampMinFinite(probeTimeoutMs, 200, 3000);
    this.networkSwitchDebounceMs = ConnectEndpointConfig.clampMinFinite(networkSwitchDebounceMs, 0, 600);
    this.failoverCooldownMs = ConnectEndpointConfig.clampMinFinite(failoverCooldownMs, 0, 5000);
    this.strategy = strategy;
    this.parallelGraceMs = ConnectEndpointConfig.clampMinFinite(parallelGraceMs, 0, 250);
    this.candidates = candidates.map((item: ConnectEndpointCandidate): ConnectEndpointCandidate => item.clone());
    this.foregroundCooldownMs = ConnectEndpointConfig.clampMinFinite(foregroundCooldownMs, 0, 5000);
  }

  /** 基于任意数量有序候选端点创建多候选配置（默认使用 ParallelRace 策略）。 */
  static fromCandidates(
    candidates: Array<ConnectEndpointCandidate>,
    strategy: ConnectStrategy = ConnectStrategy.ParallelRace,
    probeTimeoutMs: number = 3000,
    networkSwitchDebounceMs: number = 600,
    failoverCooldownMs: number = 5000,
    parallelGraceMs: number = 250
  ): ConnectEndpointConfig {
    const normalized: Array<ConnectEndpointCandidate> = ConnectEndpointConfig.normalizeCandidates(candidates);
    const defaultUrl: string = normalized.length > 0 ? normalized[0].url : '';
    const optionalUrl: string = normalized.length > 1 ? normalized[1].url : '';
    return new ConnectEndpointConfig(
      defaultUrl,
      optionalUrl,
      probeTimeoutMs,
      networkSwitchDebounceMs,
      failoverCooldownMs,
      strategy,
      parallelGraceMs,
      normalized
    );
  }

  hasOptionalEndpoint(): boolean {
    return this.optionalEndpoint.length > 0 && this.optionalEndpoint !== this.defaultEndpoint;
  }

  /** 返回按 priority 升序稳定排序后再按 URL 去重的生效候选列表（重复 URL 保留最高优先级条目）。 */
  resolvedCandidates(): Array<ConnectEndpointCandidate> {
    if (this.candidates.length > 0) {
      return ConnectEndpointConfig.normalizeCandidates(this.candidates);
    }
    const synthesized: Array<ConnectEndpointCandidate> = [];
    if (this.defaultEndpoint.length > 0) {
      synthesized.push(new ConnectEndpointCandidate(
        this.defaultEndpoint, ConnectEndpointRole.Default, 0, this.defaultEndpoint));
    }
    if (this.hasOptionalEndpoint()) {
      synthesized.push(new ConnectEndpointCandidate(
        this.optionalEndpoint, ConnectEndpointRole.Optional, 1, this.optionalEndpoint));
    }
    return synthesized;
  }

  hasMultipleCandidates(): boolean {
    return this.resolvedCandidates().length > 1;
  }

  findCandidateByUrl(url: string): ConnectEndpointCandidate | undefined {
    const trimmed: string = url.trim();
    if (trimmed.length === 0) {
      return undefined;
    }
    const resolved: Array<ConnectEndpointCandidate> = this.resolvedCandidates();
    for (let index: number = 0; index < resolved.length; index++) {
      if (resolved[index].url === trimmed) {
        return resolved[index];
      }
    }
    return undefined;
  }

  effectiveTimeoutFor(candidate: ConnectEndpointCandidate): number {
    const raw: number = candidate.probeTimeoutMs ?? this.probeTimeoutMs;
    return ConnectEndpointConfig.clampMinFinite(raw, 200, this.probeTimeoutMs);
  }

  clone(): ConnectEndpointConfig {
    return new ConnectEndpointConfig(
      this.defaultEndpoint,
      this.optionalEndpoint,
      this.probeTimeoutMs,
      this.networkSwitchDebounceMs,
      this.failoverCooldownMs,
      this.strategy,
      this.parallelGraceMs,
      this.candidates,
      this.foregroundCooldownMs
    );
  }

  equals(other: ConnectEndpointConfig): boolean {
    if (this.defaultEndpoint !== other.defaultEndpoint ||
      this.optionalEndpoint !== other.optionalEndpoint ||
      this.probeTimeoutMs !== other.probeTimeoutMs ||
      this.networkSwitchDebounceMs !== other.networkSwitchDebounceMs ||
      this.failoverCooldownMs !== other.failoverCooldownMs ||
      this.strategy !== other.strategy ||
      this.parallelGraceMs !== other.parallelGraceMs ||
      this.foregroundCooldownMs !== other.foregroundCooldownMs ||
      this.candidates.length !== other.candidates.length) {
      return false;
    }
    for (let index: number = 0; index < this.candidates.length; index++) {
      if (!this.candidates[index].equals(other.candidates[index])) {
        return false;
      }
    }
    return true;
  }

  private static clampMinFinite(value: number, min: number, fallback: number): number {
    if (!Number.isFinite(value)) {
      return fallback;
    }
    return value < min ? min : value;
  }

  private static normalizeCandidates(candidates: Array<ConnectEndpointCandidate>): Array<ConnectEndpointCandidate> {
    const indexed: Array<IndexedCandidate> = [];
    for (let index: number = 0; index < candidates.length; index++) {
      const cloned: ConnectEndpointCandidate = candidates[index].clone();
      if (cloned.url.length === 0) {
        continue;
      }
      indexed.push(new IndexedCandidate(index, cloned));
    }
    // 先按 priority（同优按原索引）排序，再去重保留高优先级条目及其端点级覆盖配置。
    indexed.sort((left: IndexedCandidate, right: IndexedCandidate): number => {
      if (left.candidate.priority !== right.candidate.priority) {
        return left.candidate.priority - right.candidate.priority;
      }
      return left.index - right.index;
    });
    const seenUrls: Set<string> = new Set<string>();
    const output: Array<ConnectEndpointCandidate> = [];
    for (let index: number = 0; index < indexed.length; index++) {
      const candidate: ConnectEndpointCandidate = indexed[index].candidate;
      if (seenUrls.has(candidate.url)) {
        continue;
      }
      seenUrls.add(candidate.url);
      output.push(candidate);
    }
    return output;
  }
}

/** 单端点探测结果。 */
export class ConnectProbeResult<T = Object> {
  endpoint: string;
  role: ConnectEndpointRole;
  available: boolean;
  latencyMs: number;
  payload?: T;
  error?: Error;
  errorCategory: ConnectErrorCategory;
  candidateId: string;

  constructor(
    endpoint: string,
    role: ConnectEndpointRole,
    available: boolean,
    latencyMs: number = 0,
    payload?: T,
    error?: Error,
    errorCategory: ConnectErrorCategory = ConnectErrorCategory.None,
    candidateId: string = ''
  ) {
    this.endpoint = endpoint;
    this.role = role;
    this.available = available;
    this.latencyMs = Number.isFinite(latencyMs) ? Math.max(0, latencyMs) : 0;
    this.payload = payload;
    this.error = error;
    this.errorCategory = errorCategory;
    this.candidateId = candidateId.length > 0 ? candidateId : endpoint;
  }

  /** 认证或 TLS 校验失败默认应快失败，避免继续尝试其他候选触发锁定或误连。 */
  isFastFail(): boolean {
    return this.errorCategory === ConnectErrorCategory.AuthFailed ||
      this.errorCategory === ConnectErrorCategory.TlsError;
  }
}

/** 同时探测默认与可选端点的汇总结果（双端点兼容）。 */
export class ConnectDualProbeReport<T = Object> {
  defaultResult: ConnectProbeResult<T>;
  optionalResult?: ConnectProbeResult<T>;

  constructor(defaultResult: ConnectProbeResult<T>, optionalResult?: ConnectProbeResult<T>) {
    this.defaultResult = defaultResult;
    this.optionalResult = optionalResult;
  }
}

/** 并发探测全部候选端点的汇总报告（支持 N >= 1）。 */
export class ConnectProbeReport<T = Object> {
  results: Array<ConnectProbeResult<T>>;

  constructor(results: Array<ConnectProbeResult<T>>) {
    this.results = results.slice();
  }

  firstAvailable(): ConnectProbeResult<T> | undefined {
    for (let index: number = 0; index < this.results.length; index++) {
      if (this.results[index].available) {
        return this.results[index];
      }
    }
    return undefined;
  }
}

/** 切换前的意图信息，供宿主在长连接（WebSocket/SSE）切换前执行排空或准备。 */
export class ConnectSwitchIntent {
  readonly fromEndpoint: string;
  readonly toEndpoint: string;
  readonly toRole: ConnectEndpointRole;
  readonly toCandidateId: string;
  readonly reason: ConnectTriggerReason;

  constructor(
    fromEndpoint: string,
    toEndpoint: string,
    toRole: ConnectEndpointRole,
    toCandidateId: string,
    reason: ConnectTriggerReason
  ) {
    this.fromEndpoint = fromEndpoint;
    this.toEndpoint = toEndpoint;
    this.toRole = toRole;
    this.toCandidateId = toCandidateId;
    this.reason = reason;
  }
}

/** 连接或自动切换生效后的端点决议。 */
export class ConnectResolution<T = Object> {
  activeEndpoint: string;
  activeRole: ConnectEndpointRole;
  reason: ConnectTriggerReason;
  switched: boolean;
  payload?: T;
  candidateId: string;
  previousEndpoint: string;

  constructor(
    activeEndpoint: string,
    activeRole: ConnectEndpointRole,
    reason: ConnectTriggerReason,
    switched: boolean,
    payload?: T,
    candidateId: string = '',
    previousEndpoint: string = ''
  ) {
    this.activeEndpoint = activeEndpoint;
    this.activeRole = activeRole;
    this.reason = reason;
    this.switched = switched;
    this.payload = payload;
    this.candidateId = candidateId.length > 0 ? candidateId : activeEndpoint;
    this.previousEndpoint = previousEndpoint;
  }
}

/** 网络环境快照，通过 fingerprint 避免同一网络的重复回调触发无效重探。 */
export class ConnectNetworkSnapshot {
  available: boolean;
  fingerprint: string;

  constructor(available: boolean, fingerprint: string) {
    this.available = available;
    this.fingerprint = fingerprint;
  }
}
