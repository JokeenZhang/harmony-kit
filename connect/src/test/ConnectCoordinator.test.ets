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

import { describe, it, expect } from '@ohos/hypium';
import {
  ConnectDualProbeReport,
  ConnectEndpointConfig,
  ConnectEndpointProber,
  ConnectEndpointRole,
  ConnectErrorCategory,
  ConnectNetworkMonitor,
  ConnectNetworkSnapshot,
  ConnectProbeCancelToken,
  ConnectProbeResult,
  ConnectResolution,
  ConnectState,
  ConnectTriggerReason,
  EndpointConnectionCoordinator
} from '../../Index';

class FakeProber implements ConnectEndpointProber<string> {
  availableEndpoints: Set<string> = new Set<string>();
  probeSequence: Array<string> = [];
  hook?: (endpoint: string, role: ConnectEndpointRole, cancelToken: ConnectProbeCancelToken) => Promise<boolean>;

  async probe(
    endpoint: string,
    role: ConnectEndpointRole,
    _timeoutMs: number,
    cancelToken: ConnectProbeCancelToken
  ): Promise<ConnectProbeResult<string>> {
    this.probeSequence.push(`${role}:${endpoint}`);
    if (this.hook !== undefined) {
      const ok: boolean = await this.hook(endpoint, role, cancelToken);
      return new ConnectProbeResult<string>(endpoint, role, ok, 5, ok ? `ok:${endpoint}` : undefined,
        ok ? undefined : new Error(`不可达：${endpoint}`));
    }
    const ok: boolean = this.availableEndpoints.has(endpoint);
    return new ConnectProbeResult<string>(endpoint, role, ok, 5, ok ? `ok:${endpoint}` : undefined,
      ok ? undefined : new Error(`不可达：${endpoint}`));
  }
}

class FakeNetworkMonitor implements ConnectNetworkMonitor {
  started: boolean = false;
  startCount: number = 0;
  snapshot: ConnectNetworkSnapshot = new ConnectNetworkSnapshot(true, 'initial');
  private listener?: (snapshot: ConnectNetworkSnapshot) => void;
  private onError?: (error: Error) => void;

  start(listener: (snapshot: ConnectNetworkSnapshot) => void, onError?: (error: Error) => void): void {
    this.started = true;
    this.startCount += 1;
    this.listener = listener;
    this.onError = onError;
  }

  stop(): void {
    this.started = false;
    this.listener = undefined;
    this.onError = undefined;
  }

  currentSnapshot(): ConnectNetworkSnapshot {
    return this.snapshot;
  }

  emit(available: boolean, fingerprint: string): void {
    this.snapshot = new ConnectNetworkSnapshot(available, fingerprint);
    if (this.listener !== undefined) {
      this.listener(this.snapshot);
    }
  }

  emitError(error: Error): void {
    if (this.onError !== undefined) {
      this.onError(error);
    }
  }
}

function delayMs(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void) => {
    setTimeout(() => resolve(), ms);
  });
}

export default function connectCoordinatorTest() {
  describe('connectCoordinatorUnitTest', () => {
    it('connectsDefaultFirstThenUpgradesToOptionalWhenAvailable', 0, async () => {
      const prober: FakeProber = new FakeProber();
      const defaultUrl: string = 'https://dav.example.com/';
      const lanUrl: string = 'http://192.168.1.10:6065/';
      prober.availableEndpoints.add(defaultUrl);
      prober.availableEndpoints.add(lanUrl);

      const events: Array<string> = [];
      const coordinator: EndpointConnectionCoordinator<string> = new EndpointConnectionCoordinator<string>(prober);
      coordinator.configure(new ConnectEndpointConfig(defaultUrl, lanUrl, 1000, 0));
      coordinator.attachOnEndpointChanged((res: ConnectResolution<string>) => {
        events.push(`${res.activeRole}:${res.activeEndpoint}:switched=${res.switched}`);
      });

      const first: ConnectResolution<string> = await coordinator.connect(ConnectTriggerReason.Startup);
      expect(first.activeEndpoint).assertEqual(defaultUrl);
      expect(first.activeRole).assertEqual(ConnectEndpointRole.Default);
      expect(first.switched).assertFalse();

      await coordinator.waitForPendingOptionalProbe();
      expect(coordinator.currentActiveEndpoint()).assertEqual(lanUrl);
      expect(coordinator.currentActiveRole()).assertEqual(ConnectEndpointRole.Optional);
      expect(prober.probeSequence.join(',')).assertEqual(`default:${defaultUrl},optional:${lanUrl}`);
      expect(events.length).assertEqual(2);
      expect(events[1]).assertEqual(`optional:${lanUrl}:switched=true`);
      coordinator.dispose();
    });

    it('staysOnDefaultWhenOptionalUnavailableAndFallsBackWhenDefaultFails', 0, async () => {
      const prober: FakeProber = new FakeProber();
      const defaultUrl: string = 'http://192.168.1.10:6065/';
      const optionalUrl: string = 'https://dav.example.com/';
      prober.availableEndpoints.add(defaultUrl);

      const coordinator: EndpointConnectionCoordinator<string> = new EndpointConnectionCoordinator<string>(prober);
      coordinator.configure(new ConnectEndpointConfig(defaultUrl, optionalUrl, 1000, 0));

      const res1: ConnectResolution<string> = await coordinator.connect(ConnectTriggerReason.Startup);
      expect(res1.activeEndpoint).assertEqual(defaultUrl);
      await coordinator.waitForPendingOptionalProbe();
      expect(coordinator.currentActiveEndpoint()).assertEqual(defaultUrl);
      expect(coordinator.currentActiveRole()).assertEqual(ConnectEndpointRole.Default);

      // 默认不可达时，自动回退探测可选地址
      prober.availableEndpoints.delete(defaultUrl);
      prober.availableEndpoints.add(optionalUrl);
      const res2: ConnectResolution<string> = await coordinator.connect(ConnectTriggerReason.Startup);
      expect(res2.activeEndpoint).assertEqual(optionalUrl);
      expect(res2.activeRole).assertEqual(ConnectEndpointRole.Optional);
      expect(res2.switched).assertTrue();

      // 默认与可选均不可达时抛出错误
      prober.availableEndpoints.delete(optionalUrl);
      let failed: boolean = false;
      try {
        await coordinator.connect(ConnectTriggerReason.Manual);
      } catch (_error) {
        failed = true;
      }
      expect(failed).assertTrue();
      coordinator.dispose();
    });

    it('reEvaluatesDefaultThenOptionalOnNetworkSwitchAndDiscardsStaleProbe', 0, async () => {
      const prober: FakeProber = new FakeProber();
      const monitor: FakeNetworkMonitor = new FakeNetworkMonitor();
      const defaultUrl: string = 'https://dav.example.com/';
      const optionalUrl: string = 'http://192.168.1.10:6065/';
      prober.availableEndpoints.add(defaultUrl);
      prober.availableEndpoints.add(optionalUrl);

      const coordinator: EndpointConnectionCoordinator<string> =
        new EndpointConnectionCoordinator<string>(prober, monitor);
      coordinator.configure(new ConnectEndpointConfig(defaultUrl, optionalUrl, 1000, 0));
      coordinator.startNetworkMonitoring();
      expect(monitor.started).assertTrue();

      // 初始在家 Wi-Fi：默认连上后升级到可选
      await coordinator.connect(ConnectTriggerReason.Startup);
      await coordinator.waitForPendingOptionalProbe();
      expect(coordinator.currentActiveEndpoint()).assertEqual(optionalUrl);

      // 切换到蜂窝网：可选不可达，切回默认
      prober.availableEndpoints.delete(optionalUrl);
      monitor.emit(true, 'cellular-1');
      await Promise.resolve();
      await Promise.resolve();
      await coordinator.waitForPendingOptionalProbe();
      expect(coordinator.currentActiveEndpoint()).assertEqual(defaultUrl);
      expect(coordinator.currentActiveRole()).assertEqual(ConnectEndpointRole.Default);

      // 回到局域网：先连默认，再探可选并切换过去
      prober.availableEndpoints.add(optionalUrl);
      monitor.emit(true, 'wifi-home');
      await Promise.resolve();
      await Promise.resolve();
      await coordinator.waitForPendingOptionalProbe();
      expect(coordinator.currentActiveEndpoint()).assertEqual(optionalUrl);
      expect(coordinator.currentActiveRole()).assertEqual(ConnectEndpointRole.Optional);

      // 同时探测接口返回两条线路报告
      const report: ConnectDualProbeReport<string> = await coordinator.probeAll();
      expect(report.defaultResult.available).assertTrue();
      expect(report.optionalResult?.available ?? false).assertTrue();

      coordinator.dispose();
      expect(monitor.started).assertFalse();
    });

    it('cancelsPendingDebounceTimerWhenConnectOrProbeOptionalNowRuns', 0, async () => {
      const prober: FakeProber = new FakeProber();
      const monitor: FakeNetworkMonitor = new FakeNetworkMonitor();
      const defaultUrl: string = 'https://dav.example.com/';
      const optionalUrl: string = 'http://192.168.1.10:6065/';
      prober.availableEndpoints.add(defaultUrl);
      prober.availableEndpoints.add(optionalUrl);

      let releaseManualConnect: (() => void) | undefined;
      prober.hook = async (endpoint: string, role: ConnectEndpointRole,
        cancelToken: ConnectProbeCancelToken): Promise<boolean> => {
        if (role === ConnectEndpointRole.Default && releaseManualConnect === undefined) {
          await new Promise<void>((resolve: () => void) => {
            releaseManualConnect = resolve;
          });
        }
        return !cancelToken.isCancelled() && prober.availableEndpoints.has(endpoint);
      };

      const coordinator: EndpointConnectionCoordinator<string> =
        new EndpointConnectionCoordinator<string>(prober, monitor);
      coordinator.configure(new ConnectEndpointConfig(defaultUrl, optionalUrl, 1000, 60));
      coordinator.startNetworkMonitoring();

      // 触发切网防抖定时器后立即手动连接，等待防抖窗口过去再放行手动连接，确认不会被旧定时器取消
      monitor.emit(true, 'wifi-new');
      const connectPromise: Promise<ConnectResolution<string>> = coordinator.connect(ConnectTriggerReason.Manual, true);
      await delayMs(90);
      if (releaseManualConnect !== undefined) {
        releaseManualConnect();
      }
      const resolved: ConnectResolution<string> = await connectPromise;
      expect(resolved.activeEndpoint).assertEqual(defaultUrl);

      // 同样验证 probeOptionalNow 也会清理待触发防抖定时器
      prober.hook = async (endpoint: string, _role: ConnectEndpointRole,
        cancelToken: ConnectProbeCancelToken): Promise<boolean> => {
        await delayMs(90);
        return !cancelToken.isCancelled() && prober.availableEndpoints.has(endpoint);
      };
      monitor.emit(true, 'wifi-new-2');
      coordinator.probeOptionalNow(ConnectTriggerReason.Manual);
      await coordinator.waitForPendingOptionalProbe();
      expect(coordinator.currentActiveEndpoint()).assertEqual(optionalUrl);
      expect(coordinator.currentActiveRole()).assertEqual(ConnectEndpointRole.Optional);
      coordinator.dispose();
    });

    it('avoidsOptionalToDefaultJitterAndCancelsSlowDefaultOnNetworkSwitch', 0, async () => {
      const prober: FakeProber = new FakeProber();
      const monitor: FakeNetworkMonitor = new FakeNetworkMonitor();
      const defaultUrl: string = 'https://dav.example.com/';
      const optionalUrl: string = 'http://192.168.1.10:6065/';
      prober.availableEndpoints.add(defaultUrl);
      prober.availableEndpoints.add(optionalUrl);

      const events: Array<string> = [];
      const coordinator: EndpointConnectionCoordinator<string> =
        new EndpointConnectionCoordinator<string>(prober, monitor);
      coordinator.configure(new ConnectEndpointConfig(defaultUrl, optionalUrl, 1000, 0));
      coordinator.attachOnEndpointChanged((res: ConnectResolution<string>) => {
        events.push(`${res.activeRole}:${res.reason}`);
      });
      coordinator.startNetworkMonitoring();

      await coordinator.connect(ConnectTriggerReason.Startup);
      await coordinator.waitForPendingOptionalProbe();
      expect(coordinator.currentActiveRole()).assertEqual(ConnectEndpointRole.Optional);
      events.length = 0;

      // 已在 Optional 线路且默认慢/超时而可选快响应时，切网不产生 Optional -> Default -> Optional 抖动且取消默认探测
      let defaultCancelled: boolean = false;
      prober.hook = async (endpoint: string, role: ConnectEndpointRole,
        cancelToken: ConnectProbeCancelToken): Promise<boolean> => {
        if (role === ConnectEndpointRole.Default) {
          await new Promise<void>((resolve: () => void) => {
            cancelToken.onCancel(() => {
              defaultCancelled = true;
              resolve();
            });
          });
          return false;
        }
        return prober.availableEndpoints.has(endpoint);
      };
      monitor.emit(true, 'wifi-ipv6-refresh');
      await coordinator.waitForPendingOptionalProbe();
      expect(events.length).assertEqual(0);
      expect(defaultCancelled).assertTrue();
      expect(coordinator.currentActiveEndpoint()).assertEqual(optionalUrl);
      coordinator.dispose();
    });

    it('exitsStaleOptionalAfterGraceAndDiscardsStaleSlowProbe', 0, async () => {
      const prober: FakeProber = new FakeProber();
      const monitor: FakeNetworkMonitor = new FakeNetworkMonitor();
      const defaultUrl: string = 'https://dav.example.com/';
      const optionalUrl: string = 'http://192.168.1.10:6065/';
      prober.availableEndpoints.add(defaultUrl);
      prober.availableEndpoints.add(optionalUrl);

      const events: Array<string> = [];
      const coordinator: EndpointConnectionCoordinator<string> =
        new EndpointConnectionCoordinator<string>(prober, monitor);
      coordinator.configure(new ConnectEndpointConfig(defaultUrl, optionalUrl, 1000, 0));
      coordinator.attachOnEndpointChanged((res: ConnectResolution<string>) => {
        events.push(`${res.activeRole}:${res.reason}`);
      });
      coordinator.startNetworkMonitoring();

      await coordinator.connect(ConnectTriggerReason.Startup);
      await coordinator.waitForPendingOptionalProbe();
      expect(coordinator.currentActiveRole()).assertEqual(ConnectEndpointRole.Optional);
      events.length = 0;

      // 模拟切到蜂窝网：默认快速可用，可选黑洞挂起；宽限窗到期后迅速切到 Default，晚到的旧可选探测被下一代切网丢弃
      let releaseStaleOptional: (() => void) | undefined;
      prober.hook = async (endpoint: string, role: ConnectEndpointRole,
        cancelToken: ConnectProbeCancelToken): Promise<boolean> => {
        if (role === ConnectEndpointRole.Optional && releaseStaleOptional === undefined) {
          await new Promise<void>((resolve: () => void) => {
            releaseStaleOptional = resolve;
          });
          return !cancelToken.isCancelled();
        }
        if (role === ConnectEndpointRole.Optional) {
          return false;
        }
        return prober.availableEndpoints.has(endpoint);
      };

      const startedAt: number = Date.now();
      monitor.emit(true, 'cellular-5g');
      await delayMs(320);
      const elapsedMs: number = Date.now() - startedAt;
      expect(coordinator.currentActiveEndpoint()).assertEqual(defaultUrl);
      expect(coordinator.currentActiveRole()).assertEqual(ConnectEndpointRole.Default);
      expect(elapsedMs < 900).assertTrue();

      // 再次切网递增代际，此时放行上一代慢速可选探测，不得覆写当前 Default 活跃端点
      monitor.emit(true, 'cellular-5g-b');
      await coordinator.waitForPendingOptionalProbe();
      if (releaseStaleOptional !== undefined) {
        releaseStaleOptional();
      }
      await delayMs(20);
      expect(coordinator.currentActiveEndpoint()).assertEqual(defaultUrl);
      expect(coordinator.currentActiveRole()).assertEqual(ConnectEndpointRole.Default);
      expect(events.join(',')).assertEqual('default:networkChange');
      coordinator.dispose();
    });

    it('reconcilesOnForegroundAndHandlesPassiveFailoverWithCooldown', 0, async () => {
      const prober: FakeProber = new FakeProber();
      const monitor: FakeNetworkMonitor = new FakeNetworkMonitor();
      const defaultUrl: string = 'https://dav.example.com/';
      const optionalUrl: string = 'http://192.168.1.10:6065/';
      prober.availableEndpoints.add(defaultUrl);
      prober.availableEndpoints.add(optionalUrl);

      const coordinator: EndpointConnectionCoordinator<string> =
        new EndpointConnectionCoordinator<string>(prober, monitor);
      coordinator.configure(new ConnectEndpointConfig(defaultUrl, optionalUrl, 1000, 0, 120));
      coordinator.startNetworkMonitoring();

      // 模拟监听注册失败回调触发后，允许再次调用 startNetworkMonitoring 重试
      monitor.emitError(new Error('register failed'));
      coordinator.startNetworkMonitoring();
      expect(monitor.startCount).assertEqual(2);

      await coordinator.connect(ConnectTriggerReason.Startup);
      await coordinator.waitForPendingOptionalProbe();
      expect(coordinator.currentActiveEndpoint()).assertEqual(optionalUrl);

      // 切网瞬时双端失败被吞，恢复后由前台重对账切回默认线路
      prober.availableEndpoints.clear();
      monitor.emit(true, 'cellular-unstable');
      await coordinator.waitForPendingOptionalProbe();
      expect(coordinator.currentActiveEndpoint()).assertEqual(optionalUrl);
      prober.availableEndpoints.add(defaultUrl);
      await coordinator.reconcileOnForeground();
      expect(coordinator.currentActiveEndpoint()).assertEqual(defaultUrl);
      expect(coordinator.currentActiveRole()).assertEqual(ConnectEndpointRole.Default);

      // 被动故障转移：并发失败合并为一次对端探测，且失败后冷却期内跳过重复探测
      prober.probeSequence.length = 0;
      prober.availableEndpoints.clear();
      prober.availableEndpoints.add(defaultUrl);
      const firstFail: Promise<boolean> = coordinator.reportEndpointFailure(defaultUrl, new Error('timeout'));
      const secondFail: Promise<boolean> = coordinator.reportEndpointFailure(defaultUrl, new Error('timeout'));
      const outcomes: [boolean, boolean] = await Promise.all([firstFail, secondFail]);
      expect(outcomes[0]).assertFalse();
      expect(outcomes[1]).assertFalse();
      expect(prober.probeSequence.length).assertEqual(1);

      // 冷却期内再次上报故障不重复探活
      const cooledDown: boolean = await coordinator.reportEndpointFailure(defaultUrl, new Error('timeout'));
      expect(cooledDown).assertFalse();
      expect(prober.probeSequence.length).assertEqual(1);

      // 切网或等待冷却过期后可成功故障转移到已恢复的可选端点
      prober.availableEndpoints.add(optionalUrl);
      await delayMs(140);
      const switched: boolean = await coordinator.reportEndpointFailure(defaultUrl, new Error('502'));
      expect(switched).assertTrue();
      expect(coordinator.currentActiveEndpoint()).assertEqual(optionalUrl);
      expect(coordinator.currentActiveRole()).assertEqual(ConnectEndpointRole.Optional);
      coordinator.dispose();
    });

    it('retriesOnceAfterTransientNetworkSwitchFailureAndClearsOnDispose', 0, async () => {
      const prober: FakeProber = new FakeProber();
      const monitor: FakeNetworkMonitor = new FakeNetworkMonitor();
      const defaultUrl: string = 'https://dav.example.com/';
      const optionalUrl: string = 'http://192.168.1.10:6065/';
      prober.availableEndpoints.add(defaultUrl);
      prober.availableEndpoints.add(optionalUrl);

      const coordinator: EndpointConnectionCoordinator<string> =
        new EndpointConnectionCoordinator<string>(prober, monitor);
      coordinator.configure(new ConnectEndpointConfig(defaultUrl, optionalUrl, 1000, 0));
      coordinator.startNetworkMonitoring();
      await coordinator.connect(ConnectTriggerReason.Startup);
      await coordinator.waitForPendingOptionalProbe();
      expect(coordinator.currentActiveEndpoint()).assertEqual(optionalUrl);

      // 初次切网双端皆失败 -> 安排一次 1500ms 退避重试，恢复后自动切至 default
      prober.availableEndpoints.clear();
      monitor.emit(true, 'cellular-cold');
      await coordinator.waitForPendingOptionalProbe();
      expect(coordinator.currentActiveEndpoint()).assertEqual(optionalUrl);
      prober.availableEndpoints.add(defaultUrl);
      await delayMs(1700);
      await coordinator.waitForPendingOptionalProbe();
      expect(coordinator.currentActiveEndpoint()).assertEqual(defaultUrl);
      expect(coordinator.currentActiveRole()).assertEqual(ConnectEndpointRole.Default);
      coordinator.dispose();
    });

    it('tracksSingleEndpointFailureAndRecoversOnBusinessSuccess', 0, async () => {
      const prober: FakeProber = new FakeProber();
      const monitor: FakeNetworkMonitor = new FakeNetworkMonitor();
      const defaultUrl: string = 'https://single.example.com/';
      prober.availableEndpoints.add(defaultUrl);

      const coordinator: EndpointConnectionCoordinator<string> =
        new EndpointConnectionCoordinator<string>(prober, monitor);
      coordinator.configure(new ConnectEndpointConfig(defaultUrl, '', 1000, 0));
      coordinator.startNetworkMonitoring();
      await coordinator.connect(ConnectTriggerReason.Startup);
      expect(coordinator.currentState()).assertEqual(ConnectState.Connected);

      // 单端点网络在线时业务故障 -> Degraded；业务恢复成功 -> Connected
      const switched: boolean = await coordinator.reportEndpointFailure(
        defaultUrl, new Error('503'), ConnectErrorCategory.ServerUnavailable);
      expect(switched).assertFalse();
      expect(coordinator.currentState()).assertEqual(ConnectState.Degraded);
      expect(coordinator.currentLastFailureCategory()).assertEqual(ConnectErrorCategory.ServerUnavailable);

      coordinator.reportEndpointSuccess(defaultUrl);
      expect(coordinator.currentState()).assertEqual(ConnectState.Connected);
      expect(coordinator.currentLastFailureCategory()).assertEqual(ConnectErrorCategory.None);

      // 无网络时单端点故障推进为 Offline
      monitor.snapshot = new ConnectNetworkSnapshot(false, 'none');
      await coordinator.reportEndpointFailure(defaultUrl, new Error('offline'), ConnectErrorCategory.NetworkUnreachable);
      expect(coordinator.currentState()).assertEqual(ConnectState.Offline);
      coordinator.dispose();
    });

    it('skipsForegroundReconcileDuringCooldownOrBusyAndHealsMonitor', 0, async () => {
      const prober: FakeProber = new FakeProber();
      const monitor: FakeNetworkMonitor = new FakeNetworkMonitor();
      const defaultUrl: string = 'https://dav.example.com/';
      prober.availableEndpoints.add(defaultUrl);

      let skipFlag: boolean = false;
      const coordinator: EndpointConnectionCoordinator<string> =
        new EndpointConnectionCoordinator<string>(prober, monitor);
      coordinator.configure(new ConnectEndpointConfig(
        defaultUrl, '', 1000, 0, 5000, undefined, 250, [], 5000));
      coordinator.attachShouldSkipForegroundReconcile(() => skipFlag);
      coordinator.startNetworkMonitoring();
      await coordinator.connect(ConnectTriggerReason.Startup);

      // 刚连接成功，冷却期内且网络指纹未变，跳过前台探测
      prober.probeSequence.length = 0;
      await coordinator.reconcileOnForeground();
      expect(prober.probeSequence.length).assertEqual(0);

      // 触发监听异常后回到前台，应自动重注册监听并跳过活跃传输期探测
      const prevStartCount: number = monitor.startCount;
      monitor.emitError(new Error('monitor lost'));
      skipFlag = true;
      monitor.snapshot = new ConnectNetworkSnapshot(true, 'wifi-new');
      await coordinator.reconcileOnForeground();
      expect(monitor.startCount).assertEqual(prevStartCount + 1);
      expect(prober.probeSequence.length).assertEqual(0);
      coordinator.dispose();
    });

    it('prioritizesServerErrorOverTimeoutWhenAllCandidatesFail', 0, async () => {
      const defaultUrl: string = 'http://192.168.1.10:6065/';
      const optionalUrl: string = 'https://dav.example.com/';
      class CategoryProber implements ConnectEndpointProber<string> {
        async probe(endpoint: string, role: ConnectEndpointRole): Promise<ConnectProbeResult<string>> {
          if (endpoint === defaultUrl) {
            return new ConnectProbeResult<string>(
              endpoint, role, false, 10, undefined, new Error('内网超时'), ConnectErrorCategory.Timeout);
          }
          return new ConnectProbeResult<string>(
            endpoint, role, false, 10, undefined, new Error('公网 HTTP 503'), ConnectErrorCategory.ServerUnavailable);
        }
      }
      const coordinator: EndpointConnectionCoordinator<string> =
        new EndpointConnectionCoordinator<string>(new CategoryProber());
      coordinator.configure(new ConnectEndpointConfig(defaultUrl, optionalUrl, 1000, 0));
      let message: string = '';
      try {
        await coordinator.connect(ConnectTriggerReason.Startup);
      } catch (error) {
        message = (error as Error).message;
      }
      expect(message).assertEqual('公网 HTTP 503');
      expect(coordinator.currentLastFailureCategory()).assertEqual(ConnectErrorCategory.ServerUnavailable);
      coordinator.dispose();
    });

    it('retriesOnceAfterTransientForegroundReconcileFailure', 0, async () => {
      const prober: FakeProber = new FakeProber();
      const monitor: FakeNetworkMonitor = new FakeNetworkMonitor();
      const defaultUrl: string = 'https://dav.example.com/';
      prober.availableEndpoints.add(defaultUrl);

      const coordinator: EndpointConnectionCoordinator<string> =
        new EndpointConnectionCoordinator<string>(prober, monitor);
      coordinator.configure(new ConnectEndpointConfig(
        defaultUrl, '', 1000, 0, 5000, undefined, 250, [], 0));
      coordinator.startNetworkMonitoring();
      await coordinator.connect(ConnectTriggerReason.Startup);
      expect(coordinator.currentState()).assertEqual(ConnectState.Connected);

      // 前台首探遇瞬态失败 -> Degraded -> 1500ms 单次退避重试成功后恢复 Connected
      prober.availableEndpoints.clear();
      await coordinator.reconcileOnForeground();
      expect(coordinator.currentState()).assertEqual(ConnectState.Degraded);

      prober.availableEndpoints.add(defaultUrl);
      await delayMs(1700);
      await coordinator.waitForPendingOptionalProbe();
      expect(coordinator.currentState()).assertEqual(ConnectState.Connected);
      coordinator.dispose();
    });
  });
}
