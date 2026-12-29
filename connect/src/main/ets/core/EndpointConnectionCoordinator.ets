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

import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  ConnectDualProbeReport,
  ConnectEndpointCandidate,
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
} from '../model/ConnectModels';
import {
  ConnectEndpointProber,
  ConnectLogger,
  ConnectNetworkMonitor,
  ConnectProbeCancelToken,
  SimpleConnectCancelToken
} from '../ports/ConnectPorts';

const DOMAIN: number = 0x0000;
const TAG: string = 'ConnectCoordinator';
const OPTIONAL_GRACE_MAX_MS: number = 250;
const NETWORK_SWITCH_RETRY_DELAY_MS: number = 1500;

export type EndpointChangedHandler<T = Object> = (resolution: ConnectResolution<T>) => void;
export type StateChangedHandler = (state: ConnectState) => void;
export type WillSwitchHandler = (intent: ConnectSwitchIntent) => void;
export type ProbeFailedHandler<T = Object> = (
  failures: Array<ConnectProbeResult<T>>,
  reason: ConnectTriggerReason
) => void;

class HilogConnectLogger implements ConnectLogger {
  info(tag: string, message: string): void {
    hilog.info(DOMAIN, tag, '%{public}s', message);
  }

  warn(tag: string, message: string): void {
    hilog.warn(DOMAIN, tag, '%{public}s', message);
  }
}

class TaggedProbeOutcome<T> {
  readonly isOptional: boolean;
  readonly result: ConnectProbeResult<T>;

  constructor(isOptional: boolean, result: ConnectProbeResult<T>) {
    this.isOptional = isOptional;
    this.result = result;
  }
}

/**
 * 通用多候选端点自动连接与策略可插拔切换协调器。
 * 支持四种策略：
 * 1. DefaultThenUpgrade：兼容双端点模式，先连默认再后台升级可选；
 * 2. PriorityFirst：按优先级顺序探测，首个可用即单次提交，认证/TLS 失败快失败；
 * 3. ParallelRace：Happy Eyeballs 并发竞速，高优端点在宽限窗内成功则胜出，AuthFailed 快失败；
 * 4. Sticky：切网/前台优先测当前活跃端点，仍健康则原地保持（保护 WebSocket/SSE 长连接）。
 */
export class EndpointConnectionCoordinator<T = Object> {
  private readonly prober: ConnectEndpointProber<T>;
  private readonly networkMonitor?: ConnectNetworkMonitor;
  private readonly logger: ConnectLogger;
  private config: ConnectEndpointConfig = new ConnectEndpointConfig();
  private activeEndpoint: string = '';
  private activeRole: ConnectEndpointRole = ConnectEndpointRole.Default;
  private state: ConnectState = ConnectState.Idle;
  private stateBeforeConnect: ConnectState = ConnectState.Idle;
  private lastFailureCategory: ConnectErrorCategory = ConnectErrorCategory.None;
  private lastForegroundReconcileAt: number = 0;
  private lastReconciledFingerprint: string = '';
  private foregroundSkipCheck?: () => boolean;
  private cancelledExplicitly: boolean = false;
  private onEndpointChanged?: EndpointChangedHandler<T>;
  private onStateChanged?: StateChangedHandler;
  private onWillSwitch?: WillSwitchHandler;
  private onProbeFailed?: ProbeFailedHandler<T>;
  private generation: number = 0;
  private activeCancelToken?: SimpleConnectCancelToken;
  private readonly diagnosticCancelTokens: Set<SimpleConnectCancelToken> = new Set<SimpleConnectCancelToken>();
  private debounceTimer?: number;
  private networkRetryTimer?: number;
  private networkRetryCount: number = 0;
  private monitoring: boolean = false;
  private disposed: boolean = false;
  private pendingOptionalPromise?: Promise<void>;
  private pendingReevaluationPromise?: Promise<void>;
  private inFlightFailoverPromise?: Promise<boolean>;
  private inFlightFailoverTarget: string = '';
  private readonly lastFailoverAttemptAt: Map<string, number> = new Map<string, number>();
  private pendingOptionalGeneration: number = -1;
  private pendingOptionalReason: ConnectTriggerReason = ConnectTriggerReason.Startup;

  constructor(
    prober: ConnectEndpointProber<T>,
    networkMonitor?: ConnectNetworkMonitor,
    logger: ConnectLogger = new HilogConnectLogger()
  ) {
    this.prober = prober;
    this.networkMonitor = networkMonitor;
    this.logger = logger;
  }

  configure(config: ConnectEndpointConfig): void {
    const previousConfig: ConnectEndpointConfig = this.config;
    const changed: boolean = !previousConfig.equals(config);
    this.config = config.clone();
    if (changed) {
      this.cancelInFlight();
      this.lastFailoverAttemptAt.clear();
      if (this.activeEndpoint.length > 0 &&
        this.config.findCandidateByUrl(this.activeEndpoint) === undefined) {
        const fallbackCandidate: ConnectEndpointCandidate | undefined =
          previousConfig.defaultEndpoint.length > 0 &&
          previousConfig.defaultEndpoint === this.config.defaultEndpoint ?
          this.config.findCandidateByUrl(this.config.defaultEndpoint) : undefined;
        // 仅编辑或清除可选地址且默认端点未变时，将活跃端点平稳回落至默认端点并维持连接状态，避免被动故障转移失步。
        if (fallbackCandidate !== undefined) {
          this.activeEndpoint = fallbackCandidate.url;
          this.activeRole = fallbackCandidate.role;
          this.restoreStateIfConnecting();
        } else {
          this.activeEndpoint = '';
          this.activeRole = ConnectEndpointRole.Default;
          this.setState(ConnectState.Idle);
        }
      } else {
        this.restoreStateIfConnecting();
      }
    }
  }

  currentConfig(): ConnectEndpointConfig {
    return this.config;
  }

  currentActiveEndpoint(): string {
    return this.activeEndpoint;
  }

  currentActiveRole(): ConnectEndpointRole {
    return this.activeRole;
  }

  currentActiveCandidate(): ConnectEndpointCandidate | undefined {
    if (this.activeEndpoint.length === 0) {
      return undefined;
    }
    return this.config.findCandidateByUrl(this.activeEndpoint);
  }

  currentState(): ConnectState {
    return this.state;
  }

  currentLastFailureCategory(): ConnectErrorCategory {
    return this.lastFailureCategory;
  }

  attachShouldSkipForegroundReconcile(checker: (() => boolean) | undefined): void {
    this.foregroundSkipCheck = checker;
  }

  /** 业务请求成功时调用：清零失败分类并在降级/离线态自动回切 Connected。 */
  reportEndpointSuccess(endpoint: string): void {
    if (this.disposed || endpoint.length === 0 || endpoint !== this.activeEndpoint) {
      return;
    }
    this.lastFailureCategory = ConnectErrorCategory.None;
    this.networkRetryCount = 0;
    this.clearRetryTimer();
    if (this.state === ConnectState.Degraded || this.state === ConnectState.Offline) {
      this.setState(ConnectState.Connected);
    }
  }

  attachOnEndpointChanged(handler: EndpointChangedHandler<T> | undefined): void {
    this.onEndpointChanged = handler;
  }

  attachOnStateChanged(handler: StateChangedHandler | undefined): void {
    this.onStateChanged = handler;
  }

  attachOnWillSwitch(handler: WillSwitchHandler | undefined): void {
    this.onWillSwitch = handler;
  }

  attachOnProbeFailed(handler: ProbeFailedHandler<T> | undefined): void {
    this.onProbeFailed = handler;
  }

  startNetworkMonitoring(): void {
    if (this.disposed || this.monitoring || this.networkMonitor === undefined) {
      return;
    }
    this.monitoring = true;
    this.networkMonitor.start(
      (snapshot: ConnectNetworkSnapshot) => {
        this.onNetworkSnapshot(snapshot);
      },
      (error: Error) => {
        this.monitoring = false;
        this.logger.warn(TAG,
          `network monitor failed, resetting state: ${EndpointConnectionCoordinator.errorMessage(error)}`);
      }
    );
  }

  stopNetworkMonitoring(): void {
    this.clearDebounceTimer();
    this.clearRetryTimer();
    if (!this.monitoring) {
      return;
    }
    this.monitoring = false;
    this.networkMonitor?.stop();
  }

  /** 主动取消所有在途连接/探测、诊断探测与待触发的可选探测。 */
  cancelPending(): void {
    this.cancelledExplicitly = true;
    this.clearDebounceTimer();
    this.cancelInFlight();
    this.cancelDiagnostics();
    this.restoreStateIfConnecting();
  }

  /**
   * 按当前配置的策略执行连接。
   * @param deferOptionalProbe 仅对 DefaultThenUpgrade 生效：为 true 时在默认连接成功后暂不立即探测可选地址，
   *        待宿主完成会话落盘/首屏初始化后调用 triggerOptionalProbe() 再启动可选探测。
   */
  async connect(
    reason: ConnectTriggerReason = ConnectTriggerReason.Startup,
    deferOptionalProbe: boolean = false
  ): Promise<ConnectResolution<T>> {
    if (this.disposed) {
      throw new ConnectError(ConnectErrorCode.Disposed, '连接协调器已释放', ConnectErrorCategory.Cancelled);
    }
    const config: ConnectEndpointConfig = this.config;
    const candidates: Array<ConnectEndpointCandidate> = config.resolvedCandidates();
    if (candidates.length === 0) {
      throw new ConnectError(ConnectErrorCode.NoEndpoints, '未配置默认连接地址', ConnectErrorCategory.Unknown);
    }
    this.lastFailoverAttemptAt.clear();
    if (this.state !== ConnectState.Connecting) {
      this.stateBeforeConnect = this.state;
    }
    const generation: number = this.nextGeneration();
    const cancelToken: SimpleConnectCancelToken = this.createCancelToken();
    this.pendingOptionalGeneration = -1;
    this.setState(ConnectState.Connecting);

    if (config.strategy === ConnectStrategy.DefaultThenUpgrade) {
      return this.connectDefaultThenUpgrade(config, generation, cancelToken, reason, deferOptionalProbe);
    }
    if (config.strategy === ConnectStrategy.ParallelRace) {
      return this.connectParallelRace(config, candidates, generation, cancelToken, reason);
    }
    // PriorityFirst 与 Sticky 在首次连接时均按优先级顺序探测。
    return this.connectPriorityFirst(config, candidates, generation, cancelToken, reason);
  }

  /** 在宿主完成默认连接初始化后，启动被延迟的可选端点后台探测。 */
  triggerOptionalProbe(): void {
    if (this.disposed || this.pendingOptionalGeneration !== this.generation) {
      return;
    }
    const config: ConnectEndpointConfig = this.config;
    const defaultCandidate: ConnectEndpointCandidate | undefined = this.resolveDefaultCandidate(config);
    const optionalCandidate: ConnectEndpointCandidate | undefined =
      defaultCandidate !== undefined ? this.resolveOptionalCandidate(config, defaultCandidate.url) : undefined;
    if (optionalCandidate === undefined) {
      this.pendingOptionalGeneration = -1;
      return;
    }
    const generation: number = this.pendingOptionalGeneration;
    const reason: ConnectTriggerReason = this.pendingOptionalReason;
    this.pendingOptionalGeneration = -1;
    this.scheduleOptionalUpgrade(generation, config, optionalCandidate, reason);
  }

  /** 在已连接会话动态更新可选端点后，立即触发一次后台可选端点探测与自动切换。 */
  probeOptionalNow(reason: ConnectTriggerReason = ConnectTriggerReason.Manual): void {
    if (this.disposed) {
      return;
    }
    const config: ConnectEndpointConfig = this.config;
    const defaultCandidate: ConnectEndpointCandidate | undefined = this.resolveDefaultCandidate(config);
    const optionalCandidate: ConnectEndpointCandidate | undefined =
      defaultCandidate !== undefined ? this.resolveOptionalCandidate(config, defaultCandidate.url) : undefined;
    if (optionalCandidate === undefined) {
      return;
    }
    const generation: number = this.nextGeneration();
    this.restoreStateIfConnecting();
    this.scheduleOptionalUpgrade(generation, config, optionalCandidate, reason);
  }

  /** 同时探测默认地址与可选地址（双端点兼容接口），不被主连接代际打断。 */
  async probeAll(): Promise<ConnectDualProbeReport<T>> {
    if (this.disposed) {
      throw new ConnectError(ConnectErrorCode.Disposed, '连接协调器已释放', ConnectErrorCategory.Cancelled);
    }
    const config: ConnectEndpointConfig = this.config;
    const defaultCandidate: ConnectEndpointCandidate | undefined = this.resolveDefaultCandidate(config);
    if (defaultCandidate === undefined) {
      throw new ConnectError(ConnectErrorCode.NoEndpoints, '未配置默认连接地址', ConnectErrorCategory.Unknown);
    }
    const cancelToken: SimpleConnectCancelToken = new SimpleConnectCancelToken();
    this.diagnosticCancelTokens.add(cancelToken);
    try {
      const defaultPromise: Promise<ConnectProbeResult<T>> = this.safeProbe(
        defaultCandidate.url, defaultCandidate.role, config.effectiveTimeoutFor(defaultCandidate),
        cancelToken, defaultCandidate);
      const optionalCandidate: ConnectEndpointCandidate | undefined =
        this.resolveOptionalCandidate(config, defaultCandidate.url);
      if (optionalCandidate === undefined) {
        const defaultRes: ConnectProbeResult<T> = await defaultPromise;
        return new ConnectDualProbeReport<T>(defaultRes);
      }
      const optionalPromise: Promise<ConnectProbeResult<T>> = this.safeProbe(
        optionalCandidate.url, optionalCandidate.role, config.effectiveTimeoutFor(optionalCandidate),
        cancelToken, optionalCandidate);
      const results: [ConnectProbeResult<T>, ConnectProbeResult<T>] = await Promise.all([
        defaultPromise, optionalPromise
      ]);
      return new ConnectDualProbeReport<T>(results[0], results[1]);
    } finally {
      this.diagnosticCancelTokens.delete(cancelToken);
    }
  }

  /** 并发探测全部候选端点（支持 N >= 1），独立于主连接代际。 */
  async probeAllCandidates(): Promise<ConnectProbeReport<T>> {
    if (this.disposed) {
      throw new ConnectError(ConnectErrorCode.Disposed, '连接协调器已释放', ConnectErrorCategory.Cancelled);
    }
    const config: ConnectEndpointConfig = this.config;
    const candidates: Array<ConnectEndpointCandidate> = config.resolvedCandidates();
    if (candidates.length === 0) {
      throw new ConnectError(ConnectErrorCode.NoEndpoints, '未配置默认连接地址', ConnectErrorCategory.Unknown);
    }
    const cancelToken: SimpleConnectCancelToken = new SimpleConnectCancelToken();
    this.diagnosticCancelTokens.add(cancelToken);
    try {
      const promises: Array<Promise<ConnectProbeResult<T>>> = candidates.map(
        (candidate: ConnectEndpointCandidate): Promise<ConnectProbeResult<T>> => {
          return this.safeProbe(
            candidate.url, candidate.role, config.effectiveTimeoutFor(candidate), cancelToken, candidate);
        }
      );
      const results: Array<ConnectProbeResult<T>> = await Promise.all(promises);
      return new ConnectProbeReport<T>(results);
    } finally {
      this.diagnosticCancelTokens.delete(cancelToken);
    }
  }

  /** 等待当前已启动的切网重评估、后台可选地址探测与被动故障转移全部收尾。 */
  async waitForPendingOptionalProbe(): Promise<void> {
    while (this.pendingReevaluationPromise !== undefined ||
      this.pendingOptionalPromise !== undefined ||
      this.inFlightFailoverPromise !== undefined) {
      const reeval: Promise<void> | undefined = this.pendingReevaluationPromise;
      if (reeval !== undefined) {
        await reeval;
        continue;
      }
      const failover: Promise<boolean> | undefined = this.inFlightFailoverPromise;
      if (failover !== undefined) {
        await failover;
        continue;
      }
      const optionalTask: Promise<void> | undefined = this.pendingOptionalPromise;
      if (optionalTask !== undefined) {
        await optionalTask;
      }
    }
  }

  /** 主动触发一次线路重评估（失败记日志不抛异常）。 */
  async evaluateNetworkChange(reason: ConnectTriggerReason = ConnectTriggerReason.NetworkChange): Promise<void> {
    if (this.disposed || this.config.resolvedCandidates().length === 0) {
      return;
    }
    await this.reevaluateEndpoints(reason);
  }

  /** 应用从后台回到前台时重新对账网络与端点可用性，避免后台切网失败后长期锁死在死端点。 */
  async reconcileOnForeground(): Promise<void> {
    if (this.disposed || this.config.resolvedCandidates().length === 0) {
      return;
    }
    // 监听若曾因注册异常失效，回到前台时尝试自愈重启。
    if (this.networkMonitor !== undefined && !this.monitoring) {
      this.startNetworkMonitoring();
    }
    // 文件选择器往返或活跃传输期间避让前台双端点探测，避免抢占弱网上行并误判降级。
    if (this.foregroundSkipCheck !== undefined && this.foregroundSkipCheck()) {
      this.logger.info(TAG, 'foreground reconcile skipped: caller busy or picking');
      return;
    }
    const snapshot: ConnectNetworkSnapshot | undefined = this.networkMonitor?.currentSnapshot !== undefined ?
      this.networkMonitor.currentSnapshot() : undefined;
    if (snapshot !== undefined && !snapshot.available) {
      this.lastFailureCategory = ConnectErrorCategory.NetworkUnreachable;
      this.setState(ConnectState.Offline);
      this.logger.info(TAG, 'foreground reconcile skipped: network unavailable');
      return;
    }
    const now: number = Date.now();
    if (this.state === ConnectState.Connected &&
      this.config.foregroundCooldownMs > 0 &&
      this.lastForegroundReconcileAt > 0 &&
      now - this.lastForegroundReconcileAt < this.config.foregroundCooldownMs &&
      snapshot !== undefined &&
      snapshot.fingerprint === this.lastReconciledFingerprint) {
      this.logger.info(TAG, 'foreground reconcile skipped: within cooldown window');
      return;
    }
    if (this.pendingReevaluationPromise !== undefined) {
      await this.pendingReevaluationPromise;
      return;
    }
    if (this.inFlightFailoverPromise !== undefined) {
      await this.inFlightFailoverPromise;
      return;
    }
    this.networkRetryCount = 0;
    this.lastForegroundReconcileAt = now;
    if (snapshot !== undefined) {
      this.lastReconciledFingerprint = snapshot.fingerprint;
    }
    await this.reevaluateEndpoints(ConnectTriggerReason.Foreground);
  }

  /** 业务请求遇到网络故障时触发被动故障转移：单端点推进状态闭环，多端点按优先级探测其余候选。 */
  async reportEndpointFailure(
    failedEndpoint: string,
    error?: Error,
    category?: ConnectErrorCategory
  ): Promise<boolean> {
    if (this.disposed || failedEndpoint.length === 0) {
      return false;
    }
    const effectiveCategory: ConnectErrorCategory = category ?? ConnectErrorCategory.NetworkUnreachable;
    const netAvailable: boolean = this.networkMonitor?.currentSnapshot !== undefined ?
      this.networkMonitor.currentSnapshot().available : true;
    // 单端点模式下不尝试切线，但仍同步连接状态与失败分类，避免服务器宕机时界面仍显示已连接。
    if (!this.config.hasMultipleCandidates()) {
      if (failedEndpoint === this.activeEndpoint) {
        this.lastFailureCategory = effectiveCategory;
        this.setState((netAvailable && this.activeEndpoint.length > 0) ?
          ConnectState.Degraded : ConnectState.Offline);
      }
      return false;
    }
    // 认证失败统一快失败，不继续探测其余候选以防触发锁定或误切。
    if (effectiveCategory === ConnectErrorCategory.AuthFailed) {
      if (failedEndpoint === this.activeEndpoint) {
        this.lastFailureCategory = ConnectErrorCategory.AuthFailed;
        this.setState(netAvailable ? ConnectState.Degraded : ConnectState.Offline);
      }
      return false;
    }
    if (this.pendingReevaluationPromise !== undefined) {
      await this.pendingReevaluationPromise;
      return this.activeEndpoint.length > 0 && this.activeEndpoint !== failedEndpoint;
    }
    if (failedEndpoint !== this.activeEndpoint) {
      // 并发请求在故障转移刚完成后到达：若旧端点仍属于当前配置且当前已切至健康端点，允许幂等读重试。
      return this.state === ConnectState.Connected &&
        this.activeEndpoint.length > 0 &&
        this.config.findCandidateByUrl(failedEndpoint) !== undefined;
    }
    if (this.inFlightFailoverPromise !== undefined && this.inFlightFailoverTarget === failedEndpoint) {
      return this.inFlightFailoverPromise;
    }
    const now: number = Date.now();
    const lastAttempt: number = this.lastFailoverAttemptAt.get(failedEndpoint) ?? 0;
    if (this.config.failoverCooldownMs > 0 && lastAttempt > 0 &&
      now - lastAttempt < this.config.failoverCooldownMs) {
      this.logger.info(TAG,
        `failover skipped due to cooldown for ${EndpointConnectionCoordinator.redactEndpoint(failedEndpoint)}`);
      return false;
    }
    this.lastFailoverAttemptAt.set(failedEndpoint, now);
    const config: ConnectEndpointConfig = this.config;
    const alternates: Array<ConnectEndpointCandidate> = config.resolvedCandidates().filter(
      (item: ConnectEndpointCandidate): boolean => item.url !== failedEndpoint);
    if (alternates.length === 0) {
      return false;
    }
    const reasonText: string = error !== undefined ?
      EndpointConnectionCoordinator.errorMessage(error) : 'unknown network error';
    this.logger.info(TAG,
      `passive failover triggered from ${EndpointConnectionCoordinator.redactEndpoint(failedEndpoint)} ` +
      `(${alternates.length} candidate(s), cause: ${reasonText})`);

    const generation: number = this.nextGeneration();
    const cancelToken: SimpleConnectCancelToken = this.createCancelToken();
    let tracked: Promise<boolean>;
    tracked = (async (): Promise<boolean> => {
      const failures: Array<ConnectProbeResult<T>> = [];
      for (let index: number = 0; index < alternates.length; index++) {
        const candidate: ConnectEndpointCandidate = alternates[index];
        const result: ConnectProbeResult<T> = await this.safeProbe(
          candidate.url, candidate.role, config.effectiveTimeoutFor(candidate), cancelToken, candidate);
        if (this.isStale(generation, cancelToken)) {
          return false;
        }
        if (result.available) {
          this.commitActiveEndpoint(
            candidate.url, candidate.role, ConnectTriggerReason.Failover, result.payload, candidate.id);
          return true;
        }
        failures.push(result);
        this.logger.warn(TAG,
          `passive failover target unreachable: ${EndpointConnectionCoordinator.redactEndpoint(candidate.url)} ` +
          `(category=${result.errorCategory})`);
        // 统一仅对认证失败快失败；TlsError 保留回落公网有效证书候选的能力。
        if (result.errorCategory === ConnectErrorCategory.AuthFailed) {
          break;
        }
      }
      this.handleReevaluationAllFailed(failures, ConnectTriggerReason.Failover);
      return false;
    })().finally(() => {
      if (this.inFlightFailoverPromise === tracked) {
        this.inFlightFailoverPromise = undefined;
        this.inFlightFailoverTarget = '';
      }
    });
    this.inFlightFailoverTarget = failedEndpoint;
    this.inFlightFailoverPromise = tracked;
    return tracked;
  }

  dispose(): void {
    this.disposed = true;
    this.stopNetworkMonitoring();
    this.cancelInFlight();
    this.cancelDiagnostics();
    this.foregroundSkipCheck = undefined;
    this.onEndpointChanged = undefined;
    this.onStateChanged = undefined;
    this.onWillSwitch = undefined;
    this.onProbeFailed = undefined;
  }

  private async connectDefaultThenUpgrade(
    config: ConnectEndpointConfig,
    generation: number,
    cancelToken: SimpleConnectCancelToken,
    reason: ConnectTriggerReason,
    deferOptionalProbe: boolean
  ): Promise<ConnectResolution<T>> {
    const defaultCandidate: ConnectEndpointCandidate | undefined = this.resolveDefaultCandidate(config);
    if (defaultCandidate === undefined) {
      throw new ConnectError(ConnectErrorCode.NoEndpoints, '未配置默认连接地址', ConnectErrorCategory.Unknown);
    }
    const defaultResult: ConnectProbeResult<T> = await this.safeProbe(
      defaultCandidate.url, ConnectEndpointRole.Default, config.effectiveTimeoutFor(defaultCandidate),
      cancelToken, defaultCandidate);
    if (this.isStale(generation, cancelToken)) {
      throw this.buildCancelledError();
    }

    const optionalCandidate: ConnectEndpointCandidate | undefined =
      this.resolveOptionalCandidate(config, defaultCandidate.url);
    if (defaultResult.available) {
      const resolution: ConnectResolution<T> = this.commitActiveEndpoint(
        defaultCandidate.url, ConnectEndpointRole.Default, reason, defaultResult.payload, defaultCandidate.id);
      if (optionalCandidate !== undefined) {
        if (deferOptionalProbe) {
          this.pendingOptionalGeneration = generation;
          this.pendingOptionalReason = reason;
        } else {
          this.scheduleOptionalUpgrade(generation, config, optionalCandidate, reason);
        }
      }
      return resolution;
    }

    // 统一仅对认证失败快失败；TlsError 保留回落公网有效证书候选的能力。
    if (defaultResult.errorCategory === ConnectErrorCategory.AuthFailed) {
      this.lastFailureCategory = ConnectErrorCategory.AuthFailed;
      this.setState(ConnectState.Offline);
      this.notifyProbeFailed([defaultResult], reason);
      throw EndpointConnectionCoordinator.buildFailureError([defaultResult]);
    }

    if (optionalCandidate !== undefined) {
      const optionalResult: ConnectProbeResult<T> = await this.safeProbe(
        optionalCandidate.url, ConnectEndpointRole.Optional, config.effectiveTimeoutFor(optionalCandidate),
        cancelToken, optionalCandidate);
      if (this.isStale(generation, cancelToken)) {
        throw this.buildCancelledError();
      }
      if (optionalResult.available) {
        return this.commitActiveEndpoint(
          optionalCandidate.url, ConnectEndpointRole.Optional, reason, optionalResult.payload, optionalCandidate.id);
      }
      const failures: Array<ConnectProbeResult<T>> = [defaultResult, optionalResult];
      this.lastFailureCategory = EndpointConnectionCoordinator.pickPrimaryFailure(failures)?.errorCategory ??
        ConnectErrorCategory.NetworkUnreachable;
      this.setState(ConnectState.Offline);
      this.notifyProbeFailed(failures, reason);
      throw EndpointConnectionCoordinator.buildFailureError(failures);
    }

    this.lastFailureCategory = defaultResult.errorCategory;
    this.setState(ConnectState.Offline);
    this.notifyProbeFailed([defaultResult], reason);
    throw EndpointConnectionCoordinator.buildFailureError([defaultResult]);
  }

  private async connectPriorityFirst(
    config: ConnectEndpointConfig,
    candidates: Array<ConnectEndpointCandidate>,
    generation: number,
    cancelToken: SimpleConnectCancelToken,
    reason: ConnectTriggerReason
  ): Promise<ConnectResolution<T>> {
    const outcome: ConnectProbeResult<T> | Array<ConnectProbeResult<T>> | undefined =
      await this.probePrioritySequential(config, candidates, generation, cancelToken);
    if (this.isStale(generation, cancelToken) || outcome === undefined) {
      throw this.buildCancelledError();
    }
    if (outcome instanceof ConnectProbeResult) {
      return this.commitActiveEndpoint(
        outcome.endpoint, outcome.role, reason, outcome.payload, outcome.candidateId);
    }
    this.lastFailureCategory = EndpointConnectionCoordinator.pickPrimaryFailure(outcome)?.errorCategory ??
      ConnectErrorCategory.NetworkUnreachable;
    this.setState(ConnectState.Offline);
    this.notifyProbeFailed(outcome, reason);
    throw EndpointConnectionCoordinator.buildFailureError(outcome);
  }

  private async connectParallelRace(
    config: ConnectEndpointConfig,
    candidates: Array<ConnectEndpointCandidate>,
    generation: number,
    cancelToken: SimpleConnectCancelToken,
    reason: ConnectTriggerReason
  ): Promise<ConnectResolution<T>> {
    const failures: Array<ConnectProbeResult<T>> = [];
    const winner: ConnectProbeResult<T> | undefined =
      await this.raceCandidates(config, candidates, cancelToken, failures);
    if (this.isStale(generation, cancelToken)) {
      throw this.buildCancelledError();
    }
    if (winner !== undefined) {
      return this.commitActiveEndpoint(winner.endpoint, winner.role, reason, winner.payload, winner.candidateId);
    }
    this.lastFailureCategory = EndpointConnectionCoordinator.pickPrimaryFailure(failures)?.errorCategory ??
      ConnectErrorCategory.NetworkUnreachable;
    this.setState(ConnectState.Offline);
    this.notifyProbeFailed(failures, reason);
    throw EndpointConnectionCoordinator.buildFailureError(failures);
  }

  private async runPriorityAndCommit(
    config: ConnectEndpointConfig,
    candidates: Array<ConnectEndpointCandidate>,
    generation: number,
    cancelToken: SimpleConnectCancelToken,
    reason: ConnectTriggerReason,
    priorFailures: Array<ConnectProbeResult<T>> = []
  ): Promise<void> {
    const outcome: ConnectProbeResult<T> | Array<ConnectProbeResult<T>> | undefined =
      await this.probePrioritySequential(config, candidates, generation, cancelToken);
    if (this.isStale(generation, cancelToken) || outcome === undefined) {
      return;
    }
    if (outcome instanceof ConnectProbeResult) {
      this.commitActiveEndpoint(outcome.endpoint, outcome.role, reason, outcome.payload, outcome.candidateId);
      return;
    }
    const allFailures: Array<ConnectProbeResult<T>> =
      priorFailures.length > 0 ? priorFailures.concat(outcome) : outcome;
    this.handleReevaluationAllFailed(allFailures, reason);
  }

  private async probePrioritySequential(
    config: ConnectEndpointConfig,
    candidates: Array<ConnectEndpointCandidate>,
    generation: number,
    cancelToken: SimpleConnectCancelToken
  ): Promise<ConnectProbeResult<T> | Array<ConnectProbeResult<T>> | undefined> {
    const failures: Array<ConnectProbeResult<T>> = [];
    for (let index: number = 0; index < candidates.length; index++) {
      const candidate: ConnectEndpointCandidate = candidates[index];
      const result: ConnectProbeResult<T> = await this.safeProbe(
        candidate.url, candidate.role, config.effectiveTimeoutFor(candidate), cancelToken, candidate);
      if (this.isStale(generation, cancelToken)) {
        return undefined;
      }
      if (result.available) {
        return result;
      }
      failures.push(result);
      // 统一仅对认证失败快失败；TlsError 保留回落公网有效证书候选的能力。
      if (result.errorCategory === ConnectErrorCategory.AuthFailed) {
        return failures;
      }
    }
    return failures;
  }

  private async raceCandidates(
    config: ConnectEndpointConfig,
    candidates: Array<ConnectEndpointCandidate>,
    cancelToken: ConnectProbeCancelToken,
    outFailures: Array<ConnectProbeResult<T>>
  ): Promise<ConnectProbeResult<T> | undefined> {
    if (candidates.length === 0 || cancelToken.isCancelled()) {
      return undefined;
    }
    if (candidates.length === 1) {
      const single: ConnectEndpointCandidate = candidates[0];
      const singleRes: ConnectProbeResult<T> = await this.safeProbe(
        single.url, single.role, config.effectiveTimeoutFor(single), cancelToken, single);
      if (singleRes.available) {
        return singleRes;
      }
      outFailures.push(singleRes);
      return undefined;
    }

    const childTokens: Array<SimpleConnectCancelToken> = [];
    const unsubs: Array<() => void> = [];
    const settled: Array<boolean> = [];
    const results: Array<ConnectProbeResult<T> | undefined> = [];
    for (let index: number = 0; index < candidates.length; index++) {
      const child: SimpleConnectCancelToken = new SimpleConnectCancelToken();
      childTokens.push(child);
      unsubs.push(cancelToken.onCancel(() => child.cancel()));
      settled.push(false);
      results.push(undefined);
    }

    let resolved: boolean = false;
    let graceTimer: number | undefined;
    const clearGrace = (): void => {
      if (graceTimer !== undefined) {
        clearTimeout(graceTimer);
        graceTimer = undefined;
      }
    };
    const cancelAll = (): void => {
      for (let index: number = 0; index < childTokens.length; index++) {
        childTokens[index].cancel();
      }
    };
    const highestAvailableIndex = (): number => {
      for (let index: number = 0; index < results.length; index++) {
        const item: ConnectProbeResult<T> | undefined = results[index];
        if (item !== undefined && item.available) {
          return index;
        }
      }
      return -1;
    };
    const allHigherSettled = (targetIndex: number): boolean => {
      for (let index: number = 0; index < targetIndex; index++) {
        if (!settled[index]) {
          return false;
        }
      }
      return true;
    };
    const allSettled = (): boolean => {
      for (let index: number = 0; index < settled.length; index++) {
        if (!settled[index]) {
          return false;
        }
      }
      return true;
    };

    try {
      const winner: ConnectProbeResult<T> | undefined = await new Promise<ConnectProbeResult<T> | undefined>(
        (resolve: (value: ConnectProbeResult<T> | undefined) => void) => {
          const finish = (index: number): void => {
            if (resolved) {
              return;
            }
            resolved = true;
            clearGrace();
            cancelAll();
            resolve(index >= 0 ? results[index] : undefined);
          };

          unsubs.push(cancelToken.onCancel(() => {
            if (!resolved) {
              finish(-1);
            }
          }));

          for (let index: number = 0; index < candidates.length; index++) {
            if (resolved || cancelToken.isCancelled()) {
              break;
            }
            const candidateIndex: number = index;
            const candidate: ConnectEndpointCandidate = candidates[candidateIndex];
            this.safeProbe(
              candidate.url,
              candidate.role,
              config.effectiveTimeoutFor(candidate),
              childTokens[candidateIndex],
              candidate
            ).then((res: ConnectProbeResult<T>) => {
              if (resolved) {
                return;
              }
              settled[candidateIndex] = true;
              results[candidateIndex] = res;
              if (res.available) {
                // 已有候选成功：立刻中止所有更低优先级的在途探测。
                for (let lower: number = candidateIndex + 1; lower < childTokens.length; lower++) {
                  childTokens[lower].cancel();
                }
                const best: number = highestAvailableIndex();
                if (allHigherSettled(best)) {
                  finish(best);
                  return;
                }
                if (graceTimer === undefined) {
                  if (config.parallelGraceMs <= 0) {
                    finish(best);
                    return;
                  }
                  graceTimer = setTimeout(() => {
                    graceTimer = undefined;
                    const currentBest: number = highestAvailableIndex();
                    if (currentBest >= 0) {
                      finish(currentBest);
                    }
                  }, config.parallelGraceMs);
                }
                return;
              }
              // ParallelRace 下认证失败立即中止其余探测防锁定；TlsError 保留回落公网有效证书候选的能力。
              if (res.errorCategory === ConnectErrorCategory.AuthFailed && highestAvailableIndex() < 0) {
                finish(-1);
                return;
              }
              const best: number = highestAvailableIndex();
              if (best >= 0 && allHigherSettled(best)) {
                finish(best);
                return;
              }
              if (allSettled()) {
                finish(-1);
              }
            }).catch((error: Error) => {
              if (resolved) {
                return;
              }
              settled[candidateIndex] = true;
              results[candidateIndex] = new ConnectProbeResult<T>(
                candidate.url, candidate.role, false, 0, undefined, error,
                ConnectErrorCategory.Unknown, candidate.id);
              const best: number = highestAvailableIndex();
              if (best >= 0 && allHigherSettled(best)) {
                finish(best);
                return;
              }
              if (allSettled()) {
                finish(-1);
              }
            });
          }
        }
      );

      if (winner === undefined) {
        for (let index: number = 0; index < results.length; index++) {
          const item: ConnectProbeResult<T> | undefined = results[index];
          if (item !== undefined && !item.available) {
            outFailures.push(item);
          }
        }
      }
      return winner;
    } finally {
      clearGrace();
      for (let index: number = 0; index < unsubs.length; index++) {
        unsubs[index]();
      }
    }
  }

  private onNetworkSnapshot(snapshot: ConnectNetworkSnapshot): void {
    if (this.disposed || this.config.resolvedCandidates().length === 0) {
      return;
    }
    if (!snapshot.available) {
      this.clearDebounceTimer();
      this.clearRetryTimer();
      this.cancelInFlight();
      this.lastFailureCategory = ConnectErrorCategory.NetworkUnreachable;
      this.stateBeforeConnect = ConnectState.Offline;
      this.setState(ConnectState.Offline);
      return;
    }
    this.networkRetryCount = 0;
    this.clearDebounceTimer();
    this.clearRetryTimer();
    const delay: number = this.config.networkSwitchDebounceMs;
    if (delay <= 0) {
      this.evaluateNetworkChange().catch((error: Error) => {
        this.logger.warn(TAG, `network reevaluation failed: ${EndpointConnectionCoordinator.errorMessage(error)}`);
      });
      return;
    }
    this.debounceTimer = setTimeout(() => {
      this.debounceTimer = undefined;
      this.evaluateNetworkChange().catch((error: Error) => {
        this.logger.warn(TAG,
          `debounced network reevaluation failed: ${EndpointConnectionCoordinator.errorMessage(error)}`);
      });
    }, delay);
  }

  private reevaluateEndpoints(reason: ConnectTriggerReason): Promise<void> {
    const config: ConnectEndpointConfig = this.config;
    this.lastFailoverAttemptAt.clear();
    const generation: number = this.nextGeneration();
    const cancelToken: SimpleConnectCancelToken = this.createCancelToken();
    let tracked: Promise<void>;
    tracked = this.runReevaluation(generation, config, reason, cancelToken).finally(() => {
      if (this.pendingReevaluationPromise === tracked) {
        this.pendingReevaluationPromise = undefined;
      }
    });
    this.pendingReevaluationPromise = tracked;
    return tracked;
  }

  private async runReevaluation(
    generation: number,
    config: ConnectEndpointConfig,
    reason: ConnectTriggerReason,
    cancelToken: SimpleConnectCancelToken
  ): Promise<void> {
    if (config.strategy === ConnectStrategy.DefaultThenUpgrade) {
      await this.runDualReevaluation(generation, config, reason, cancelToken);
      return;
    }
    const candidates: Array<ConnectEndpointCandidate> = config.resolvedCandidates();
    if (candidates.length === 0) {
      return;
    }
    if (config.strategy === ConnectStrategy.Sticky) {
      await this.runStickyReevaluation(generation, config, candidates, reason, cancelToken);
      return;
    }
    if (config.strategy === ConnectStrategy.ParallelRace) {
      const failures: Array<ConnectProbeResult<T>> = [];
      const winner: ConnectProbeResult<T> | undefined =
        await this.raceCandidates(config, candidates, cancelToken, failures);
      if (this.isStale(generation, cancelToken)) {
        return;
      }
      if (winner !== undefined) {
        this.commitActiveEndpoint(winner.endpoint, winner.role, reason, winner.payload, winner.candidateId);
        return;
      }
      this.handleReevaluationAllFailed(failures, reason);
      return;
    }
    await this.runPriorityAndCommit(config, candidates, generation, cancelToken, reason);
  }

  private async runStickyReevaluation(
    generation: number,
    config: ConnectEndpointConfig,
    candidates: Array<ConnectEndpointCandidate>,
    reason: ConnectTriggerReason,
    cancelToken: SimpleConnectCancelToken
  ): Promise<void> {
    const activeCandidate: ConnectEndpointCandidate | undefined = this.activeEndpoint.length > 0 ?
      config.findCandidateByUrl(this.activeEndpoint) : undefined;
    if (activeCandidate === undefined) {
      await this.runPriorityAndCommit(config, candidates, generation, cancelToken, reason);
      return;
    }

    const activeRes: ConnectProbeResult<T> = await this.safeProbe(
      activeCandidate.url, activeCandidate.role, config.effectiveTimeoutFor(activeCandidate),
      cancelToken, activeCandidate);
    if (this.isStale(generation, cancelToken)) {
      return;
    }
    if (activeRes.available) {
      this.setState(ConnectState.Connected);
      return;
    }
    // 统一仅对认证失败快失败；TlsError 保留回落公网有效证书候选的能力。
    if (activeRes.errorCategory === ConnectErrorCategory.AuthFailed) {
      this.handleReevaluationAllFailed([activeRes], reason);
      return;
    }
    const remaining: Array<ConnectEndpointCandidate> = candidates.filter(
      (item: ConnectEndpointCandidate): boolean => item.url !== activeCandidate.url);
    await this.runPriorityAndCommit(config, remaining, generation, cancelToken, reason, [activeRes]);
  }

  private async runDualReevaluation(
    generation: number,
    config: ConnectEndpointConfig,
    reason: ConnectTriggerReason,
    cancelToken: SimpleConnectCancelToken
  ): Promise<void> {
    const defaultCandidate: ConnectEndpointCandidate | undefined = this.resolveDefaultCandidate(config);
    if (defaultCandidate === undefined) {
      return;
    }
    const optionalCandidate: ConnectEndpointCandidate | undefined =
      this.resolveOptionalCandidate(config, defaultCandidate.url);
    if (optionalCandidate === undefined) {
      const singleResult: ConnectProbeResult<T> = await this.safeProbe(
        defaultCandidate.url, ConnectEndpointRole.Default, config.effectiveTimeoutFor(defaultCandidate),
        cancelToken, defaultCandidate);
      if (this.isStale(generation, cancelToken)) {
        return;
      }
      if (singleResult.available) {
        this.commitActiveEndpoint(
          defaultCandidate.url, ConnectEndpointRole.Default, reason, singleResult.payload, defaultCandidate.id);
      } else {
        this.handleReevaluationAllFailed([singleResult], reason);
      }
      return;
    }

    const defaultToken: SimpleConnectCancelToken = new SimpleConnectCancelToken();
    const optionalToken: SimpleConnectCancelToken = new SimpleConnectCancelToken();
    const unsubDefault: () => void = cancelToken.onCancel(() => defaultToken.cancel());
    const unsubOptional: () => void = cancelToken.onCancel(() => optionalToken.cancel());
    let optionalUnsubTransferred: boolean = false;
    try {
      const defaultPromise: Promise<ConnectProbeResult<T>> = this.safeProbe(
        defaultCandidate.url, ConnectEndpointRole.Default, config.effectiveTimeoutFor(defaultCandidate),
        defaultToken, defaultCandidate);
      const optionalPromise: Promise<ConnectProbeResult<T>> = this.safeProbe(
        optionalCandidate.url, ConnectEndpointRole.Optional, config.effectiveTimeoutFor(optionalCandidate),
        optionalToken, optionalCandidate);

      const first: TaggedProbeOutcome<T> = await Promise.race([
        defaultPromise.then((res: ConnectProbeResult<T>): TaggedProbeOutcome<T> =>
          new TaggedProbeOutcome<T>(false, res)),
        optionalPromise.then((res: ConnectProbeResult<T>): TaggedProbeOutcome<T> =>
          new TaggedProbeOutcome<T>(true, res))
      ]);
      if (this.isStale(generation, cancelToken)) {
        return;
      }

      if (!first.result.available && first.result.errorCategory === ConnectErrorCategory.AuthFailed) {
        if (first.isOptional) {
          defaultToken.cancel();
        } else {
          optionalToken.cancel();
        }
        this.handleReevaluationAllFailed([first.result], reason);
        return;
      }

      if (first.isOptional) {
        if (first.result.available) {
          defaultToken.cancel();
          this.commitActiveEndpoint(
            optionalCandidate.url, ConnectEndpointRole.Optional, reason, first.result.payload, optionalCandidate.id);
          return;
        }
        const defaultRes: ConnectProbeResult<T> = await defaultPromise;
        if (this.isStale(generation, cancelToken)) {
          return;
        }
        if (defaultRes.available) {
          this.commitActiveEndpoint(
            defaultCandidate.url, ConnectEndpointRole.Default, reason, defaultRes.payload, defaultCandidate.id);
        } else {
          this.handleReevaluationAllFailed([defaultRes, first.result], reason);
        }
        return;
      }

      if (!first.result.available) {
        const optionalRes: ConnectProbeResult<T> = await optionalPromise;
        if (this.isStale(generation, cancelToken)) {
          return;
        }
        if (optionalRes.available) {
          this.commitActiveEndpoint(
            optionalCandidate.url, ConnectEndpointRole.Optional, reason, optionalRes.payload, optionalCandidate.id);
        } else {
          this.handleReevaluationAllFailed([first.result, optionalRes], reason);
        }
        return;
      }

      // 默认已先连通：若当前本就在默认线路则立即恢复 Connected，并静默等待可选探测避免无效切线。
      if (this.activeEndpoint === defaultCandidate.url) {
        this.setState(ConnectState.Connected);
        const optionalRes: ConnectProbeResult<T> = await optionalPromise;
        if (!this.isStale(generation, cancelToken) && optionalRes.available) {
          this.commitActiveEndpoint(
            optionalCandidate.url, ConnectEndpointRole.Optional, reason, optionalRes.payload, optionalCandidate.id);
        }
        return;
      }

      // 若当前处于可能失效的可选线路，先给可选探测短宽限窗；超时未回则迅速切到默认线路，随后继续等待可选结果。
      const graceMs: number = Math.min(config.effectiveTimeoutFor(optionalCandidate), OPTIONAL_GRACE_MAX_MS);
      const graceOutcome: ConnectProbeResult<T> | undefined =
        await this.waitOptionalWithGrace(optionalPromise, graceMs, cancelToken);
      if (this.isStale(generation, cancelToken)) {
        return;
      }
      if (graceOutcome !== undefined) {
        if (graceOutcome.available) {
          this.commitActiveEndpoint(
            optionalCandidate.url, ConnectEndpointRole.Optional, reason, graceOutcome.payload, optionalCandidate.id);
        } else {
          this.commitActiveEndpoint(
            defaultCandidate.url, ConnectEndpointRole.Default, reason, first.result.payload, defaultCandidate.id);
        }
        return;
      }

      this.commitActiveEndpoint(
        defaultCandidate.url, ConnectEndpointRole.Default, reason, first.result.payload, defaultCandidate.id);
      optionalUnsubTransferred = true;
      this.trackDeferredOptionalResult(
        generation, optionalCandidate, reason, optionalPromise, cancelToken, unsubOptional);
    } finally {
      unsubDefault();
      if (!optionalUnsubTransferred) {
        unsubOptional();
      }
    }
  }

  private resolveDefaultCandidate(config: ConnectEndpointConfig): ConnectEndpointCandidate | undefined {
    if (config.defaultEndpoint.length > 0) {
      return config.findCandidateByUrl(config.defaultEndpoint) ??
        new ConnectEndpointCandidate(config.defaultEndpoint, ConnectEndpointRole.Default, 0, config.defaultEndpoint);
    }
    const candidates: Array<ConnectEndpointCandidate> = config.resolvedCandidates();
    return candidates.length > 0 ? candidates[0] : undefined;
  }

  private resolveOptionalCandidate(
    config: ConnectEndpointConfig,
    defaultUrl: string
  ): ConnectEndpointCandidate | undefined {
    if (config.optionalEndpoint.length > 0 && config.optionalEndpoint !== defaultUrl) {
      return config.findCandidateByUrl(config.optionalEndpoint) ??
        new ConnectEndpointCandidate(
          config.optionalEndpoint, ConnectEndpointRole.Optional, 1, config.optionalEndpoint);
    }
    const candidates: Array<ConnectEndpointCandidate> = config.resolvedCandidates();
    for (let index: number = 0; index < candidates.length; index++) {
      if (candidates[index].url !== defaultUrl) {
        return candidates[index];
      }
    }
    return undefined;
  }

  private restoreStateIfConnecting(): void {
    if (this.state !== ConnectState.Connecting) {
      return;
    }
    if (this.activeEndpoint.length === 0) {
      this.setState(ConnectState.Idle);
      return;
    }
    if (this.stateBeforeConnect === ConnectState.Degraded ||
      this.stateBeforeConnect === ConnectState.Offline) {
      this.setState(this.stateBeforeConnect);
      return;
    }
    this.setState(ConnectState.Connected);
  }

  private buildCancelledError(): ConnectError {
    if (this.cancelledExplicitly) {
      return new ConnectError(ConnectErrorCode.Cancelled, '连接已取消', ConnectErrorCategory.Cancelled);
    }
    return new ConnectError(ConnectErrorCode.Superseded, '连接评估已被新任务替代', ConnectErrorCategory.Cancelled);
  }

  private handleReevaluationAllFailed(failures: Array<ConnectProbeResult<T>>, reason: ConnectTriggerReason): void {
    const netAvailable: boolean = this.networkMonitor?.currentSnapshot !== undefined ?
      this.networkMonitor.currentSnapshot().available : true;
    const primary: ConnectProbeResult<T> | undefined = EndpointConnectionCoordinator.pickPrimaryFailure(failures);
    this.lastFailureCategory = primary !== undefined ?
      primary.errorCategory : ConnectErrorCategory.NetworkUnreachable;
    const nextState: ConnectState = (netAvailable && this.activeEndpoint.length > 0) ?
      ConnectState.Degraded : ConnectState.Offline;
    this.setState(nextState);
    this.logger.warn(TAG, `reevaluation (${reason}) all ${failures.length} endpoint(s) unreachable -> ${nextState}`);
    this.notifyProbeFailed(failures, reason);

    const hasAuthFailure: boolean = failures.some(
      (item: ConnectProbeResult<T>): boolean => item.errorCategory === ConnectErrorCategory.AuthFailed);
    // 切网或前台回切初探可能撞上路由/VPN 刚恢复的空窗：非认证失败时安排一次短退避自动复探。
    if (!this.disposed &&
      (reason === ConnectTriggerReason.NetworkChange || reason === ConnectTriggerReason.Foreground) &&
      netAvailable &&
      !hasAuthFailure &&
      this.networkRetryCount < 1) {
      this.networkRetryCount += 1;
      this.clearRetryTimer();
      this.logger.info(TAG,
        `scheduling single ${reason} reevaluation retry in ${NETWORK_SWITCH_RETRY_DELAY_MS}ms`);
      this.networkRetryTimer = setTimeout(() => {
        this.networkRetryTimer = undefined;
        if (this.disposed) {
          return;
        }
        this.reevaluateEndpoints(reason).catch((error: Error) => {
          this.logger.warn(TAG,
            `retried ${reason} reevaluation failed: ${EndpointConnectionCoordinator.errorMessage(error)}`);
        });
      }, NETWORK_SWITCH_RETRY_DELAY_MS);
    }
  }

  private async waitOptionalWithGrace(
    optionalPromise: Promise<ConnectProbeResult<T>>,
    graceMs: number,
    cancelToken: ConnectProbeCancelToken
  ): Promise<ConnectProbeResult<T> | undefined> {
    let graceTimer: number | undefined;
    let unsubCancel: (() => void) | undefined;
    try {
      const gracePromise: Promise<ConnectProbeResult<T> | undefined> = new Promise<ConnectProbeResult<T> | undefined>(
        (resolve: (value: ConnectProbeResult<T> | undefined) => void) => {
          graceTimer = setTimeout(() => {
            graceTimer = undefined;
            resolve(undefined);
          }, graceMs);
          unsubCancel = cancelToken.onCancel(() => {
            if (graceTimer !== undefined) {
              clearTimeout(graceTimer);
              graceTimer = undefined;
            }
            resolve(undefined);
          });
        }
      );
      return await Promise.race([optionalPromise, gracePromise]);
    } finally {
      if (graceTimer !== undefined) {
        clearTimeout(graceTimer);
      }
      unsubCancel?.();
    }
  }

  private trackDeferredOptionalResult(
    generation: number,
    optionalCandidate: ConnectEndpointCandidate,
    reason: ConnectTriggerReason,
    optionalPromise: Promise<ConnectProbeResult<T>>,
    cancelToken: ConnectProbeCancelToken,
    unsubOptional: () => void
  ): void {
    let tracked: Promise<void>;
    tracked = (async (): Promise<void> => {
      const optionalResult: ConnectProbeResult<T> = await optionalPromise;
      if (this.isStale(generation, cancelToken) || !optionalResult.available) {
        return;
      }
      this.commitActiveEndpoint(
        optionalCandidate.url, ConnectEndpointRole.Optional, reason, optionalResult.payload, optionalCandidate.id);
    })().finally(() => {
      unsubOptional();
      if (this.pendingOptionalPromise === tracked) {
        this.pendingOptionalPromise = undefined;
      }
    });
    this.pendingOptionalPromise = tracked;
  }

  private scheduleOptionalUpgrade(
    generation: number,
    config: ConnectEndpointConfig,
    optionalCandidate: ConnectEndpointCandidate,
    reason: ConnectTriggerReason
  ): void {
    const cancelToken: SimpleConnectCancelToken = new SimpleConnectCancelToken();
    this.activeCancelToken = cancelToken;
    let tracked: Promise<void>;
    tracked = (async (): Promise<void> => {
      const optionalResult: ConnectProbeResult<T> = await this.safeProbe(
        optionalCandidate.url, ConnectEndpointRole.Optional, config.effectiveTimeoutFor(optionalCandidate),
        cancelToken, optionalCandidate);
      if (this.isStale(generation, cancelToken) || !optionalResult.available) {
        return;
      }
      this.commitActiveEndpoint(
        optionalCandidate.url, ConnectEndpointRole.Optional, reason, optionalResult.payload, optionalCandidate.id);
    })().finally(() => {
      if (this.pendingOptionalPromise === tracked) {
        this.pendingOptionalPromise = undefined;
      }
    });
    this.pendingOptionalPromise = tracked;
  }

  private commitActiveEndpoint(
    endpoint: string,
    role: ConnectEndpointRole,
    reason: ConnectTriggerReason,
    payload?: T,
    candidateId: string = ''
  ): ConnectResolution<T> {
    const previousEndpoint: string = this.activeEndpoint;
    const switched: boolean = previousEndpoint.length > 0 && previousEndpoint !== endpoint;
    const changed: boolean = previousEndpoint !== endpoint || this.activeRole !== role;
    const resolvedCandidateId: string = candidateId.length > 0 ? candidateId : endpoint;
    if (switched && this.onWillSwitch !== undefined) {
      try {
        this.onWillSwitch(new ConnectSwitchIntent(previousEndpoint, endpoint, role, resolvedCandidateId, reason));
      } catch (error) {
        const err: Error = error instanceof Error ? error : new Error(JSON.stringify(error));
        this.logger.warn(TAG, `onWillSwitch handler error: ${EndpointConnectionCoordinator.errorMessage(err)}`);
      }
    }
    this.activeEndpoint = endpoint;
    this.activeRole = role;
    this.lastFailureCategory = ConnectErrorCategory.None;
    // 被动故障转移刚切走时重置前台对账冷却，确保切回前台能及时重新探测更优线路。
    if (reason === ConnectTriggerReason.Failover) {
      this.lastForegroundReconcileAt = 0;
    } else {
      this.lastForegroundReconcileAt = Date.now();
      if (this.networkMonitor?.currentSnapshot !== undefined) {
        this.lastReconciledFingerprint = this.networkMonitor.currentSnapshot().fingerprint;
      }
    }
    this.networkRetryCount = 0;
    this.clearRetryTimer();
    this.setState(ConnectState.Connected);
    if (changed) {
      this.logger.info(TAG,
        `active endpoint committed: ${EndpointConnectionCoordinator.redactEndpoint(endpoint)} ` +
        `(role=${role}, reason=${reason}, switched=${switched})`);
    }
    const resolution: ConnectResolution<T> = new ConnectResolution<T>(
      endpoint, role, reason, switched, payload, resolvedCandidateId, previousEndpoint);
    if (changed && this.onEndpointChanged !== undefined) {
      try {
        this.onEndpointChanged(resolution);
      } catch (error) {
        const err: Error = error instanceof Error ? error : new Error(JSON.stringify(error));
        this.logger.warn(TAG, `onEndpointChanged handler error: ${EndpointConnectionCoordinator.errorMessage(err)}`);
      }
    }
    return resolution;
  }

  private setState(next: ConnectState): void {
    if (this.state === next || this.disposed) {
      return;
    }
    this.state = next;
    if (this.onStateChanged !== undefined) {
      try {
        this.onStateChanged(next);
      } catch (error) {
        const err: Error = error instanceof Error ? error : new Error(JSON.stringify(error));
        this.logger.warn(TAG, `onStateChanged handler error: ${EndpointConnectionCoordinator.errorMessage(err)}`);
      }
    }
  }

  private notifyProbeFailed(failures: Array<ConnectProbeResult<T>>, reason: ConnectTriggerReason): void {
    if (this.onProbeFailed === undefined) {
      return;
    }
    try {
      this.onProbeFailed(failures.slice(), reason);
    } catch (error) {
      const err: Error = error instanceof Error ? error : new Error(JSON.stringify(error));
      this.logger.warn(TAG, `onProbeFailed handler error: ${EndpointConnectionCoordinator.errorMessage(err)}`);
    }
  }

  private async safeProbe(
    endpoint: string,
    role: ConnectEndpointRole,
    timeoutMs: number,
    cancelToken: ConnectProbeCancelToken,
    candidate?: ConnectEndpointCandidate
  ): Promise<ConnectProbeResult<T>> {
    try {
      return await this.prober.probe(endpoint, role, timeoutMs, cancelToken, candidate);
    } catch (error) {
      const err: Error = error instanceof Error ? error : new Error(JSON.stringify(error));
      return new ConnectProbeResult<T>(
        endpoint,
        role,
        false,
        0,
        undefined,
        err,
        ConnectErrorCategory.Unknown,
        candidate !== undefined ? candidate.id : endpoint
      );
    }
  }

  private nextGeneration(): number {
    this.cancelledExplicitly = false;
    this.cancelInFlight();
    return this.generation;
  }

  private createCancelToken(): SimpleConnectCancelToken {
    const token: SimpleConnectCancelToken = new SimpleConnectCancelToken();
    this.activeCancelToken = token;
    return token;
  }

  private cancelInFlight(): void {
    this.clearDebounceTimer();
    this.clearRetryTimer();
    this.generation += 1;
    this.pendingOptionalGeneration = -1;
    this.pendingOptionalPromise = undefined;
    this.pendingReevaluationPromise = undefined;
    this.inFlightFailoverPromise = undefined;
    this.inFlightFailoverTarget = '';
    if (this.activeCancelToken !== undefined) {
      this.activeCancelToken.cancel();
      this.activeCancelToken = undefined;
    }
  }

  private cancelDiagnostics(): void {
    this.diagnosticCancelTokens.forEach((token: SimpleConnectCancelToken) => {
      token.cancel();
    });
    this.diagnosticCancelTokens.clear();
  }

  private clearDebounceTimer(): void {
    if (this.debounceTimer !== undefined) {
      clearTimeout(this.debounceTimer);
      this.debounceTimer = undefined;
    }
  }

  private clearRetryTimer(): void {
    if (this.networkRetryTimer !== undefined) {
      clearTimeout(this.networkRetryTimer);
      this.networkRetryTimer = undefined;
    }
  }

  private isStale(generation: number, cancelToken: ConnectProbeCancelToken): boolean {
    return this.disposed || generation !== this.generation || cancelToken.isCancelled();
  }

  private static failurePriority(category: ConnectErrorCategory): number {
    switch (category) {
      case ConnectErrorCategory.AuthFailed:
        return 100;
      case ConnectErrorCategory.ServerUnavailable:
        return 80;
      case ConnectErrorCategory.TlsError:
        return 70;
      case ConnectErrorCategory.RedirectBlocked:
        return 60;
      case ConnectErrorCategory.HttpStatus:
        return 50;
      case ConnectErrorCategory.Timeout:
        return 40;
      case ConnectErrorCategory.NetworkUnreachable:
        return 30;
      default:
        return 10;
    }
  }

  private static pickPrimaryFailure<P>(failures: Array<ConnectProbeResult<P>>): ConnectProbeResult<P> | undefined {
    if (failures.length === 0) {
      return undefined;
    }
    let primary: ConnectProbeResult<P> = failures[0];
    let bestScore: number = EndpointConnectionCoordinator.failurePriority(primary.errorCategory);
    for (let index: number = 1; index < failures.length; index++) {
      const candidate: ConnectProbeResult<P> = failures[index];
      const score: number = EndpointConnectionCoordinator.failurePriority(candidate.errorCategory);
      if (score > bestScore) {
        primary = candidate;
        bestScore = score;
      }
    }
    return primary;
  }

  private static buildFailureError<P>(failures: Array<ConnectProbeResult<P>>): ConnectError {
    if (failures.length === 0) {
      return new ConnectError(
        ConnectErrorCode.AllUnreachable, '所有候选地址均不可达', ConnectErrorCategory.NetworkUnreachable);
    }
    const primary: ConnectProbeResult<P> = EndpointConnectionCoordinator.pickPrimaryFailure(failures) ?? failures[0];
    const code: ConnectErrorCode = primary.errorCategory === ConnectErrorCategory.AuthFailed ?
      ConnectErrorCode.AuthFailed : ConnectErrorCode.AllUnreachable;
    const message: string = primary.error?.message ??
      (failures.length > 1 ? '所有候选地址均不可达' : '默认地址不可达');
    return new ConnectError(code, message, primary.errorCategory, primary.error);
  }

  private static errorMessage(error: Error): string {
    return error.message.length > 0 ? error.message : error.name;
  }

  private static redactEndpoint(endpoint: string): string {
    const schemeEnd: number = endpoint.indexOf('://');
    if (schemeEnd <= 0) {
      return endpoint;
    }
    const scheme: string = endpoint.substring(0, schemeEnd);
    const rest: string = endpoint.substring(schemeEnd + 3);
    let authorityEnd: number = rest.length;
    const slashIndex: number = rest.indexOf('/');
    const queryIndex: number = rest.indexOf('?');
    const hashIndex: number = rest.indexOf('#');
    if (slashIndex >= 0 && slashIndex < authorityEnd) {
      authorityEnd = slashIndex;
    }
    if (queryIndex >= 0 && queryIndex < authorityEnd) {
      authorityEnd = queryIndex;
    }
    if (hashIndex >= 0 && hashIndex < authorityEnd) {
      authorityEnd = hashIndex;
    }
    let authority: string = rest.substring(0, authorityEnd);
    const atIndex: number = authority.lastIndexOf('@');
    if (atIndex >= 0) {
      authority = authority.substring(atIndex + 1);
    }
    return `${scheme}://${authority}`;
  }
}
