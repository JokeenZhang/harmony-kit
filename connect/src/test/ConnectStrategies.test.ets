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
  ConnectEndpointCandidate,
  ConnectEndpointConfig,
  ConnectEndpointProber,
  ConnectEndpointRole,
  ConnectError,
  ConnectErrorCategory,
  ConnectErrorCode,
  ConnectNetworkMonitor,
  ConnectNetworkSnapshot,
  ConnectProbeCancelToken,
  ConnectProbeReport,
  ConnectProbeResult,
  ConnectResolution,
  ConnectState,
  ConnectStrategy,
  ConnectSwitchIntent,
  ConnectTriggerReason,
  EndpointConnectionCoordinator
} from '../../Index';

function waitMs(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void) => {
    setTimeout(() => resolve(), ms);
  });
}

class StrategyFakeProber implements ConnectEndpointProber<string> {
  available: Set<string> = new Set<string>();
  calls: Array<string> = [];
  timeoutsSeen: Map<string, number> = new Map<string, number>();
  candidatesSeen: Map<string, ConnectEndpointCandidate | undefined> = new Map<string, ConnectEndpointCandidate | undefined>();
  hook?: (
    endpoint: string,
    role: ConnectEndpointRole,
    timeoutMs: number,
    cancelToken: ConnectProbeCancelToken,
    candidate?: ConnectEndpointCandidate
  ) => Promise<ConnectProbeResult<string>>;

  async probe(
    endpoint: string,
    role: ConnectEndpointRole,
    timeoutMs: number,
    cancelToken: ConnectProbeCancelToken,
    candidate?: ConnectEndpointCandidate
  ): Promise<ConnectProbeResult<string>> {
    this.calls.push(candidate !== undefined ? candidate.id : endpoint);
    this.timeoutsSeen.set(endpoint, timeoutMs);
    this.candidatesSeen.set(endpoint, candidate);
    if (this.hook !== undefined) {
      return this.hook(endpoint, role, timeoutMs, cancelToken, candidate);
    }
    const ok: boolean = this.available.has(endpoint);
    return new ConnectProbeResult<string>(
      endpoint,
      role,
      ok,
      5,
      ok ? `ok:${endpoint}` : undefined,
      ok ? undefined : new Error(`不可达：${endpoint}`),
      ok ? ConnectErrorCategory.None : ConnectErrorCategory.NetworkUnreachable,
      candidate !== undefined ? candidate.id : endpoint
    );
  }
}

class StrategyFakeMonitor implements ConnectNetworkMonitor {
  snapshot: ConnectNetworkSnapshot = new ConnectNetworkSnapshot(true, 'net-1');
  private listener?: (snapshot: ConnectNetworkSnapshot) => void;

  start(listener: (snapshot: ConnectNetworkSnapshot) => void): void {
    this.listener = listener;
  }

  stop(): void {
    this.listener = undefined;
  }

  currentSnapshot(): ConnectNetworkSnapshot {
    return this.snapshot;
  }

  emit(available: boolean, fingerprint: string): void {
    this.snapshot = new ConnectNetworkSnapshot(available, fingerprint);
    this.listener?.(this.snapshot);
  }
}

export default function connectStrategiesTest() {
  describe('connectStrategiesUnitTest', () => {
    it('supportsPriorityFirstWithPerCandidateConfigAndAuthFastFail', 0, async () => {
      const prober: StrategyFakeProber = new StrategyFakeProber();
      const lan: ConnectEndpointCandidate = new ConnectEndpointCandidate(
        'http://192.168.1.10:2283/', ConnectEndpointRole.Candidate, 0, 'lan', 400, '/api/server/ping',
        { 'X-Mode': 'lan' });
      const ts: ConnectEndpointCandidate = new ConnectEndpointCandidate(
        'http://100.64.0.10:2283/', ConnectEndpointRole.Candidate, 1, 'tailscale', 800, '/api/server/ping');
      const wan: ConnectEndpointCandidate = new ConnectEndpointCandidate(
        'https://photos.example.com/', ConnectEndpointRole.Candidate, 2, 'wan', 2500, '/api/server/ping',
        { 'CF-Access-Client-Id': 'abc' });

      prober.available.add(wan.url);
      const coordinator: EndpointConnectionCoordinator<string> = new EndpointConnectionCoordinator<string>(prober);
      coordinator.configure(ConnectEndpointConfig.fromCandidates(
        [wan, lan, ts], ConnectStrategy.PriorityFirst, 3000, 0, 100, 80));

      const res: ConnectResolution<string> = await coordinator.connect(ConnectTriggerReason.Startup);
      expect(res.activeEndpoint).assertEqual(wan.url);
      expect(res.candidateId).assertEqual('wan');
      expect(coordinator.currentState()).assertEqual(ConnectState.Connected);
      expect(prober.calls.join(',')).assertEqual('lan,tailscale,wan');
      expect(prober.timeoutsSeen.get(lan.url)).assertEqual(400);
      expect(prober.timeoutsSeen.get(ts.url)).assertEqual(800);
      expect(prober.timeoutsSeen.get(wan.url)).assertEqual(2500);
      expect(prober.candidatesSeen.get(wan.url)?.headers?.['CF-Access-Client-Id']).assertEqual('abc');

      // AuthFailed 快失败：立即中止，不再继续探测 tailscale 与 wan
      prober.calls.length = 0;
      prober.hook = async (endpoint: string, role: ConnectEndpointRole, _t: number, _c: ConnectProbeCancelToken,
        candidate?: ConnectEndpointCandidate): Promise<ConnectProbeResult<string>> => {
        return new ConnectProbeResult<string>(
          endpoint, role, false, 3, undefined, new Error('401 Unauthorized'),
          ConnectErrorCategory.AuthFailed, candidate?.id ?? endpoint);
      };
      let caughtCode: string = '';
      try {
        await coordinator.connect(ConnectTriggerReason.Manual);
      } catch (error) {
        const connectErr: ConnectError = error as ConnectError;
        caughtCode = connectErr.code;
      }
      expect(caughtCode).assertEqual(ConnectErrorCode.AuthFailed);
      expect(prober.calls.join(',')).assertEqual('lan');
      expect(coordinator.currentState()).assertEqual(ConnectState.Offline);
      coordinator.dispose();
    });

    it('supportsParallelRaceWithPriorityGraceAndCancellation', 0, async () => {
      const prober: StrategyFakeProber = new StrategyFakeProber();
      const lan: ConnectEndpointCandidate = new ConnectEndpointCandidate(
        'http://192.168.1.10:8080/', ConnectEndpointRole.Candidate, 0, 'lan');
      const ts: ConnectEndpointCandidate = new ConnectEndpointCandidate(
        'http://100.64.0.10:8080/', ConnectEndpointRole.Candidate, 1, 'tailscale');
      const wan: ConnectEndpointCandidate = new ConnectEndpointCandidate(
        'https://svc.example.com/', ConnectEndpointRole.Candidate, 2, 'wan');

      const coordinator: EndpointConnectionCoordinator<string> = new EndpointConnectionCoordinator<string>(prober);
      coordinator.configure(ConnectEndpointConfig.fromCandidates(
        [lan, ts, wan], ConnectStrategy.ParallelRace, 1000, 0, 100, 120));

      // 低优 wan 先回，高优 lan 在宽限窗（120ms）内成功 -> 最终单次提交 lan（零抖动）
      const changedEvents: Array<string> = [];
      coordinator.attachOnEndpointChanged((res: ConnectResolution<string>) => {
        changedEvents.push(res.candidateId);
      });
      prober.hook = async (endpoint: string, role: ConnectEndpointRole, _t: number, _c: ConnectProbeCancelToken,
        candidate?: ConnectEndpointCandidate): Promise<ConnectProbeResult<string>> => {
        if (candidate?.id === 'lan') {
          await waitMs(40);
          return new ConnectProbeResult<string>(endpoint, role, true, 40, 'lan', undefined,
            ConnectErrorCategory.None, 'lan');
        }
        if (candidate?.id === 'tailscale') {
          await waitMs(300);
          return new ConnectProbeResult<string>(endpoint, role, true, 300, 'ts', undefined,
            ConnectErrorCategory.None, 'tailscale');
        }
        return new ConnectProbeResult<string>(endpoint, role, true, 5, 'wan', undefined,
          ConnectErrorCategory.None, 'wan');
      };
      const winLan: ConnectResolution<string> = await coordinator.connect(ConnectTriggerReason.Startup);
      expect(winLan.candidateId).assertEqual('lan');
      expect(changedEvents.join(',')).assertEqual('lan');

      // 高优 lan 黑洞挂起超过宽限窗 -> 低优 wan 在宽限窗到期后胜出并取消 lan
      let lanCancelled: boolean = false;
      prober.hook = async (endpoint: string, role: ConnectEndpointRole, _t: number,
        cancelToken: ConnectProbeCancelToken,
        candidate?: ConnectEndpointCandidate): Promise<ConnectProbeResult<string>> => {
        if (candidate?.id === 'lan') {
          await new Promise<void>((resolve: () => void) => {
            cancelToken.onCancel(() => {
              lanCancelled = true;
              resolve();
            });
          });
          return new ConnectProbeResult<string>(endpoint, role, false, 120, undefined,
            new Error('cancelled'), ConnectErrorCategory.Cancelled, 'lan');
        }
        if (candidate?.id === 'tailscale') {
          return new ConnectProbeResult<string>(endpoint, role, false, 5, undefined,
            new Error('down'), ConnectErrorCategory.NetworkUnreachable, 'tailscale');
        }
        return new ConnectProbeResult<string>(endpoint, role, true, 5, 'wan', undefined,
          ConnectErrorCategory.None, 'wan');
      };
      const startedAt: number = Date.now();
      const winWan: ConnectResolution<string> = await coordinator.connect(ConnectTriggerReason.Manual);
      const elapsed: number = Date.now() - startedAt;
      expect(winWan.candidateId).assertEqual('wan');
      expect(lanCancelled).assertTrue();
      expect(elapsed < 400).assertTrue();

      // 全候选失败 -> 触发 onProbeFailed、状态转 Offline 并抛出 ConnectError(AllUnreachable)
      const failedReports: Array<number> = [];
      coordinator.attachOnProbeFailed((failures: Array<ConnectProbeResult<string>>) => {
        failedReports.push(failures.length);
      });
      prober.hook = undefined;
      prober.available.clear();
      let allErrCode: string = '';
      try {
        await coordinator.connect(ConnectTriggerReason.Manual);
      } catch (error) {
        allErrCode = (error as ConnectError).code;
      }
      expect(allErrCode).assertEqual(ConnectErrorCode.AllUnreachable);
      expect(coordinator.currentState()).assertEqual(ConnectState.Offline);
      expect(failedReports.length).assertEqual(1);
      expect(failedReports[0]).assertEqual(3);
      coordinator.dispose();
    });

    it('supportsStickyModeMultiCandidateFailoverAndDiagnosticIsolation', 0, async () => {
      const prober: StrategyFakeProber = new StrategyFakeProber();
      const monitor: StrategyFakeMonitor = new StrategyFakeMonitor();
      const c1: ConnectEndpointCandidate = new ConnectEndpointCandidate(
        'http://192.168.1.10:8080/', ConnectEndpointRole.Candidate, 0, 'lan');
      const c2: ConnectEndpointCandidate = new ConnectEndpointCandidate(
        'http://100.64.0.10:8080/', ConnectEndpointRole.Candidate, 1, 'tailscale');
      const c3: ConnectEndpointCandidate = new ConnectEndpointCandidate(
        'https://svc.example.com/', ConnectEndpointRole.Candidate, 2, 'wan');

      const willSwitchLog: Array<string> = [];
      const states: Array<ConnectState> = [];
      const coordinator: EndpointConnectionCoordinator<string> =
        new EndpointConnectionCoordinator<string>(prober, monitor);
      coordinator.configure(ConnectEndpointConfig.fromCandidates(
        [c1, c2, c3], ConnectStrategy.Sticky, 1000, 0, 0));
      coordinator.attachOnWillSwitch((intent: ConnectSwitchIntent) => {
        willSwitchLog.push(`${intent.fromEndpoint}->${intent.toCandidateId}`);
      });
      coordinator.attachOnStateChanged((state: ConnectState) => {
        states.push(state);
      });
      coordinator.startNetworkMonitoring();

      // 首次连接选到 c2（c1 不可用）
      prober.available.add(c2.url);
      prober.available.add(c3.url);
      const first: ConnectResolution<string> = await coordinator.connect(ConnectTriggerReason.Startup);
      expect(first.candidateId).assertEqual('tailscale');

      // 即使 c1 恢复，Sticky 模式下切网时只要 c2 仍健康就原地保持，不触发 onWillSwitch
      prober.available.add(c1.url);
      monitor.emit(true, 'wifi-2');
      await coordinator.waitForPendingOptionalProbe();
      expect(coordinator.currentActiveEndpoint()).assertEqual(c2.url);
      expect(willSwitchLog.length).assertEqual(0);

      // 被动故障转移：c2 故障且 c1 不可用 -> 跳过 c1 切至 c3 并先回调 onWillSwitch
      prober.available.delete(c1.url);
      prober.available.delete(c2.url);
      const failedOver: boolean = await coordinator.reportEndpointFailure(c2.url, new Error('502'));
      expect(failedOver).assertTrue();
      expect(coordinator.currentActiveEndpoint()).assertEqual(c3.url);
      expect(willSwitchLog.length).assertEqual(1);
      expect(willSwitchLog[0]).assertEqual(`${c2.url}->wan`);

      // 全部备选不可用 -> 转入 Degraded
      prober.available.clear();
      const failedAll: boolean = await coordinator.reportEndpointFailure(c3.url, new Error('timeout'));
      expect(failedAll).assertFalse();
      expect(coordinator.currentState()).assertEqual(ConnectState.Degraded);
      expect(states.includes(ConnectState.Connecting)).assertTrue();
      expect(states.includes(ConnectState.Connected)).assertTrue();
      expect(states[states.length - 1]).assertEqual(ConnectState.Degraded);

      // probeAllCandidates 与并发 evaluateNetworkChange 解耦，不被取消
      prober.available.add(c1.url);
      prober.available.add(c3.url);
      prober.hook = async (endpoint: string, role: ConnectEndpointRole, _t: number,
        cancelToken: ConnectProbeCancelToken,
        candidate?: ConnectEndpointCandidate): Promise<ConnectProbeResult<string>> => {
        await waitMs(40);
        const ok: boolean = !cancelToken.isCancelled() && prober.available.has(endpoint);
        return new ConnectProbeResult<string>(endpoint, role, ok, 40, ok ? endpoint : undefined,
          ok ? undefined : new Error('err'),
          ok ? ConnectErrorCategory.None : (cancelToken.isCancelled() ?
            ConnectErrorCategory.Cancelled : ConnectErrorCategory.NetworkUnreachable),
          candidate?.id ?? endpoint);
      };
      const reportPromise: Promise<ConnectProbeReport<string>> = coordinator.probeAllCandidates();
      monitor.emit(true, 'cellular-3');
      const report: ConnectProbeReport<string> = await reportPromise;
      expect(report.results.length).assertEqual(3);
      expect(report.results[0].available).assertTrue();
      expect(report.results[1].available).assertFalse();
      expect(report.results[1].errorCategory).assertEqual(ConnectErrorCategory.NetworkUnreachable);
      expect(report.results[2].available).assertTrue();
      expect(report.firstAvailable()?.candidateId).assertEqual('lan');

      // Sticky 模式下活跃端点返回 AuthFailed 时快失败，不再探测其余候选
      prober.calls.length = 0;
      prober.hook = async (endpoint: string, role: ConnectEndpointRole, _t: number, _c: ConnectProbeCancelToken,
        candidate?: ConnectEndpointCandidate): Promise<ConnectProbeResult<string>> => {
        return new ConnectProbeResult<string>(
          endpoint, role, false, 2, undefined, new Error('401'),
          ConnectErrorCategory.AuthFailed, candidate?.id ?? endpoint);
      };
      monitor.emit(true, 'wifi-auth-fail');
      await coordinator.waitForPendingOptionalProbe();
      expect(prober.calls.length).assertEqual(1);
      coordinator.dispose();
    });

    it('handlesOfflineCleanupConfigureResetCancelCodeAndCandidateOrdering', 0, async () => {
      const prober: StrategyFakeProber = new StrategyFakeProber();
      const monitor: StrategyFakeMonitor = new StrategyFakeMonitor();
      const c1: ConnectEndpointCandidate = ConnectEndpointCandidate.create('http://192.168.1.10:8080/', {
        id: 'lan-low', priority: 10, probeTimeoutMs: 1200
      });
      const c1High: ConnectEndpointCandidate = ConnectEndpointCandidate.create('http://192.168.1.10:8080/', {
        id: 'lan-high', priority: 0, probeTimeoutMs: 400
      });
      const c2: ConnectEndpointCandidate = ConnectEndpointCandidate.create('https://svc.example.com/', {
        id: 'wan', priority: 1, probeTimeoutMs: Number.NaN
      });

      // 逆序重复 URL 先排序再去重 -> 保留高优先 lan-high；NaN 超时回退全局默认
      const dedupConfig: ConnectEndpointConfig = ConnectEndpointConfig.fromCandidates(
        [c1, c2, c1High], ConnectStrategy.ParallelRace, 1500, 60, 0, 0);
      const resolvedList: Array<ConnectEndpointCandidate> = dedupConfig.resolvedCandidates();
      expect(resolvedList.length).assertEqual(2);
      expect(resolvedList[0].id).assertEqual('lan-high');
      expect(dedupConfig.effectiveTimeoutFor(resolvedList[0])).assertEqual(400);
      expect(dedupConfig.effectiveTimeoutFor(resolvedList[1])).assertEqual(1500);

      // DefaultThenUpgrade 仅通过 candidates 构造时仍能正常连接
      const dualOnlyCandidates: ConnectEndpointConfig = new ConnectEndpointConfig(
        '', '', 1000, 0, 0, ConnectStrategy.DefaultThenUpgrade, 0, [c1High, c2]);
      const dualProber: StrategyFakeProber = new StrategyFakeProber();
      dualProber.available.add(c1High.url);
      const dualCoord: EndpointConnectionCoordinator<string> = new EndpointConnectionCoordinator<string>(dualProber);
      dualCoord.configure(dualOnlyCandidates);
      const dualRes: ConnectResolution<string> = await dualCoord.connect(ConnectTriggerReason.Startup);
      expect(dualRes.activeEndpoint).assertEqual(c1High.url);
      dualCoord.dispose();

      // 断网快照清理防抖定时器与在途重评估，保持 Offline 不被回写
      prober.available.add(c1High.url);
      prober.available.add(c2.url);
      const coordinator: EndpointConnectionCoordinator<string> =
        new EndpointConnectionCoordinator<string>(prober, monitor);
      coordinator.configure(dedupConfig);
      coordinator.startNetworkMonitoring();
      await coordinator.connect(ConnectTriggerReason.Startup);
      prober.calls.length = 0;
      monitor.emit(true, 'wifi-bounce');
      monitor.emit(false, 'offline');
      expect(coordinator.currentState()).assertEqual(ConnectState.Offline);
      await waitMs(90);
      expect(prober.calls.length).assertEqual(0);
      expect(coordinator.currentState()).assertEqual(ConnectState.Offline);

      // 在 Offline 态下报告故障失败保持 Offline，不误覆写为 Degraded
      prober.available.clear();
      const offlineFail: boolean = await coordinator.reportEndpointFailure(c1High.url, new Error('offline'));
      expect(offlineFail).assertFalse();
      expect(coordinator.currentState()).assertEqual(ConnectState.Offline);

      // 从 Offline 发起 connect 后主动 cancelPending -> 抛 Cancelled 并回退至 Offline
      let releaseBlocked: (() => void) | undefined;
      prober.hook = async (endpoint: string, role: ConnectEndpointRole, _t: number,
        cancelToken: ConnectProbeCancelToken,
        candidate?: ConnectEndpointCandidate): Promise<ConnectProbeResult<string>> => {
        await new Promise<void>((resolve: () => void) => {
          releaseBlocked = resolve;
          cancelToken.onCancel(() => resolve());
        });
        return new ConnectProbeResult<string>(endpoint, role, false, 5, undefined, new Error('cancelled'),
          ConnectErrorCategory.Cancelled, candidate?.id ?? endpoint);
      };
      const cancellingConnect: Promise<ConnectResolution<string>> = coordinator.connect(ConnectTriggerReason.Manual);
      coordinator.cancelPending();
      if (releaseBlocked !== undefined) {
        releaseBlocked();
      }
      let cancelCode: string = '';
      try {
        await cancellingConnect;
      } catch (error) {
        cancelCode = (error as ConnectError).code;
      }
      expect(cancelCode).assertEqual(ConnectErrorCode.Cancelled);
      expect(coordinator.currentState()).assertEqual(ConnectState.Offline);

      // configure() 取消在途 Connecting 状态后必须复位（不卡死在 Connecting）
      const configuringConnect: Promise<ConnectResolution<string>> = coordinator.connect(ConnectTriggerReason.Manual);
      coordinator.configure(ConnectEndpointConfig.fromCandidates(
        [c1High, c2], ConnectStrategy.ParallelRace, 2000, 0, 0, 0));
      let supersededCode: string = '';
      try {
        await configuringConnect;
      } catch (error) {
        supersededCode = (error as ConnectError).code;
      }
      expect(supersededCode).assertEqual(ConnectErrorCode.Superseded);
      expect(coordinator.currentState() !== ConnectState.Connecting).assertTrue();

      // ParallelRace 单候选快路径与 AuthFailed 快失败
      const singleProber: StrategyFakeProber = new StrategyFakeProber();
      singleProber.available.add(c2.url);
      const singleCoord: EndpointConnectionCoordinator<string> =
        new EndpointConnectionCoordinator<string>(singleProber);
      singleCoord.configure(ConnectEndpointConfig.fromCandidates([c2], ConnectStrategy.ParallelRace, 500, 0, 0, 0));
      expect((await singleCoord.connect(ConnectTriggerReason.Startup)).candidateId).assertEqual('wan');
      singleCoord.dispose();

      // onEndpointChanged 回调抛错不影响 connect() 正常返回
      const throwingProber: StrategyFakeProber = new StrategyFakeProber();
      throwingProber.available.add(c1High.url);
      const throwingCoord: EndpointConnectionCoordinator<string> =
        new EndpointConnectionCoordinator<string>(throwingProber);
      throwingCoord.configure(new ConnectEndpointConfig(c1High.url, c2.url, 500, 0, 0));
      throwingCoord.attachOnEndpointChanged(() => {
        throw new Error('listener boom');
      });
      const safeRes: ConnectResolution<string> = await throwingCoord.connect(ConnectTriggerReason.Startup);
      expect(safeRes.activeEndpoint).assertEqual(c1High.url);
      expect(throwingCoord.currentState()).assertEqual(ConnectState.Connected);
      throwingCoord.dispose();
      coordinator.dispose();
    });

    it('unifiesAuthFastFailAndTlsFallbackAcrossStrategies', 0, async () => {
      const lan: ConnectEndpointCandidate = ConnectEndpointCandidate.create('https://192.168.1.10:8443/', {
        id: 'lan', priority: 0
      });
      const wan: ConnectEndpointCandidate = ConnectEndpointCandidate.create('https://svc.example.com/', {
        id: 'wan', priority: 1
      });

      // ParallelRace：AuthFailed 立即快失败并中止慢候选
      const raceAuthProber: StrategyFakeProber = new StrategyFakeProber();
      let wanCancelled: boolean = false;
      raceAuthProber.hook = async (endpoint: string, role: ConnectEndpointRole, _t: number,
        cancelToken: ConnectProbeCancelToken,
        candidate?: ConnectEndpointCandidate): Promise<ConnectProbeResult<string>> => {
        if (endpoint === lan.url) {
          return new ConnectProbeResult<string>(
            endpoint, role, false, 2, undefined, new Error('401'),
            ConnectErrorCategory.AuthFailed, candidate?.id ?? endpoint);
        }
        await new Promise<void>((resolve: () => void) => {
          const timer: number = setTimeout(() => resolve(), 300);
          cancelToken.onCancel(() => {
            wanCancelled = true;
            clearTimeout(timer);
            resolve();
          });
        });
        return new ConnectProbeResult<string>(endpoint, role, true, 300, endpoint, undefined,
          ConnectErrorCategory.None, candidate?.id ?? endpoint);
      };
      const raceAuthCoord: EndpointConnectionCoordinator<string> =
        new EndpointConnectionCoordinator<string>(raceAuthProber);
      raceAuthCoord.configure(ConnectEndpointConfig.fromCandidates(
        [lan, wan], ConnectStrategy.ParallelRace, 1000, 0, 0, 100));
      let raceAuthCode: string = '';
      try {
        await raceAuthCoord.connect(ConnectTriggerReason.Startup);
      } catch (error) {
        raceAuthCode = (error as ConnectError).code;
      }
      expect(raceAuthCode).assertEqual(ConnectErrorCode.AuthFailed);
      expect(wanCancelled).assertTrue();
      raceAuthCoord.dispose();

      // ParallelRace / PriorityFirst / DefaultThenUpgrade / Failover：LAN TlsError 均回落有效证书 WAN
      const tlsHook = async (endpoint: string, role: ConnectEndpointRole, _t: number,
        _c: ConnectProbeCancelToken,
        candidate?: ConnectEndpointCandidate): Promise<ConnectProbeResult<string>> => {
        if (endpoint === lan.url) {
          return new ConnectProbeResult<string>(
            endpoint, role, false, 3, undefined, new Error('self-signed cert'),
            ConnectErrorCategory.TlsError, candidate?.id ?? endpoint);
        }
        return new ConnectProbeResult<string>(
          endpoint, role, true, 8, endpoint, undefined,
          ConnectErrorCategory.None, candidate?.id ?? endpoint);
      };
      const strategies: Array<ConnectStrategy> = [
        ConnectStrategy.ParallelRace,
        ConnectStrategy.PriorityFirst,
        ConnectStrategy.DefaultThenUpgrade
      ];
      for (let index: number = 0; index < strategies.length; index++) {
        const strategy: ConnectStrategy = strategies[index];
        const tlsProber: StrategyFakeProber = new StrategyFakeProber();
        tlsProber.hook = tlsHook;
        const tlsCoord: EndpointConnectionCoordinator<string> =
          new EndpointConnectionCoordinator<string>(tlsProber);
        tlsCoord.configure(ConnectEndpointConfig.fromCandidates([lan, wan], strategy, 1000, 0, 0, 80));
        const res: ConnectResolution<string> = await tlsCoord.connect(ConnectTriggerReason.Startup);
        expect(res.activeEndpoint).assertEqual(wan.url);
        tlsCoord.dispose();
      }

      // 被动故障转移：当前端点故障且第一备选报 TlsError -> 继续切换至有效 WAN
      const third: ConnectEndpointCandidate = ConnectEndpointCandidate.create('https://active.example.com/', {
        id: 'active', priority: 2
      });
      const foProber: StrategyFakeProber = new StrategyFakeProber();
      foProber.available.add(third.url);
      foProber.available.add(wan.url);
      const foCoord: EndpointConnectionCoordinator<string> =
        new EndpointConnectionCoordinator<string>(foProber);
      foCoord.configure(ConnectEndpointConfig.fromCandidates(
        [lan, wan, third], ConnectStrategy.Sticky, 1000, 0, 0, 0));
      await foCoord.connect(ConnectTriggerReason.Startup);
      expect(foCoord.currentActiveEndpoint()).assertEqual(wan.url);
      foProber.hook = async (endpoint: string, role: ConnectEndpointRole, _t: number,
        _c: ConnectProbeCancelToken,
        candidate?: ConnectEndpointCandidate): Promise<ConnectProbeResult<string>> => {
        if (endpoint === lan.url) {
          return new ConnectProbeResult<string>(
            endpoint, role, false, 3, undefined, new Error('tls fail'),
            ConnectErrorCategory.TlsError, candidate?.id ?? endpoint);
        }
        return new ConnectProbeResult<string>(
          endpoint, role, true, 5, endpoint, undefined,
          ConnectErrorCategory.None, candidate?.id ?? endpoint);
      };
      const foSwitched: boolean = await foCoord.reportEndpointFailure(wan.url, new Error('502'));
      expect(foSwitched).assertTrue();
      expect(foCoord.currentActiveEndpoint()).assertEqual(third.url);
      foCoord.dispose();
    });

    it('handlesManualNoRetryOfflineTransitionProbeOptionalInterruptAndStaleReadRetry', 0, async () => {
      const def: ConnectEndpointCandidate = ConnectEndpointCandidate.create('https://def.example.com/', {
        id: 'def', priority: 0
      });
      const opt: ConnectEndpointCandidate = ConnectEndpointCandidate.create('http://192.168.1.20:8080/', {
        id: 'opt', priority: 1
      });

      // 手动 evaluateNetworkChange(Manual) 全失败不触发 1500ms 后台重试
      const manualProber: StrategyFakeProber = new StrategyFakeProber();
      const manualMonitor: StrategyFakeMonitor = new StrategyFakeMonitor();
      const reasons: Array<ConnectTriggerReason> = [];
      const manualCoord: EndpointConnectionCoordinator<string> =
        new EndpointConnectionCoordinator<string>(manualProber, manualMonitor);
      manualCoord.configure(new ConnectEndpointConfig(def.url, opt.url, 500, 0, 0));
      manualCoord.attachOnProbeFailed((_f: Array<ConnectProbeResult<string>>, r: ConnectTriggerReason) => {
        reasons.push(r);
      });
      await manualCoord.evaluateNetworkChange(ConnectTriggerReason.Manual);
      expect(reasons.length).assertEqual(1);
      expect(reasons[0]).assertEqual(ConnectTriggerReason.Manual);
      manualProber.calls.length = 0;
      await waitMs(1650);
      expect(manualProber.calls.length).assertEqual(0);
      manualCoord.dispose();

      // runDualReevaluation 遇 AuthFailed 快失败且不调度 1500ms 后台重试
      const authProber: StrategyFakeProber = new StrategyFakeProber();
      authProber.hook = async (endpoint: string, role: ConnectEndpointRole, _t: number,
        _c: ConnectProbeCancelToken,
        candidate?: ConnectEndpointCandidate): Promise<ConnectProbeResult<string>> => {
        return new ConnectProbeResult<string>(
          endpoint, role, false, 2, undefined, new Error('401'),
          ConnectErrorCategory.AuthFailed, candidate?.id ?? endpoint);
      };
      const authCoord: EndpointConnectionCoordinator<string> =
        new EndpointConnectionCoordinator<string>(authProber, manualMonitor);
      authCoord.configure(new ConnectEndpointConfig(def.url, opt.url, 500, 0, 0));
      await authCoord.evaluateNetworkChange(ConnectTriggerReason.NetworkChange);
      authProber.calls.length = 0;
      await waitMs(1650);
      expect(authProber.calls.length).assertEqual(0);
      authCoord.dispose();

      // Connecting 态断网直接单次切到 Offline（无 Connected/Idle 幽灵中间态）
      const offProber: StrategyFakeProber = new StrategyFakeProber();
      const offMonitor: StrategyFakeMonitor = new StrategyFakeMonitor();
      const stateHistory: Array<ConnectState> = [];
      offProber.hook = async (endpoint: string, role: ConnectEndpointRole, _t: number,
        cancelToken: ConnectProbeCancelToken,
        candidate?: ConnectEndpointCandidate): Promise<ConnectProbeResult<string>> => {
        await new Promise<void>((resolve: () => void) => {
          const timer: number = setTimeout(() => resolve(), 300);
          cancelToken.onCancel(() => {
            clearTimeout(timer);
            resolve();
          });
        });
        return new ConnectProbeResult<string>(endpoint, role, false, 5, undefined, new Error('cancelled'),
          ConnectErrorCategory.Cancelled, candidate?.id ?? endpoint);
      };
      const offCoord: EndpointConnectionCoordinator<string> =
        new EndpointConnectionCoordinator<string>(offProber, offMonitor);
      offCoord.configure(new ConnectEndpointConfig(def.url, opt.url, 1000, 0, 0));
      offCoord.attachOnStateChanged((s: ConnectState) => stateHistory.push(s));
      offCoord.startNetworkMonitoring();
      const blockedConnect: Promise<ConnectResolution<string>> = offCoord.connect(ConnectTriggerReason.Manual);
      offMonitor.emit(false, 'offline');
      try {
        await blockedConnect;
      } catch (_error) {
        // 预期取消
      }
      expect(stateHistory.join(',')).assertEqual(`${ConnectState.Connecting},${ConnectState.Offline}`);
      offCoord.dispose();

      // probeOptionalNow 打断在途 connect 后，可选探测失败仍复位状态不卡在 Connecting
      const intProber: StrategyFakeProber = new StrategyFakeProber();
      intProber.available.add(def.url);
      const intCoord: EndpointConnectionCoordinator<string> =
        new EndpointConnectionCoordinator<string>(intProber);
      intCoord.configure(new ConnectEndpointConfig(def.url, opt.url, 500, 0, 0));
      await intCoord.connect(ConnectTriggerReason.Startup);
      intProber.available.delete(opt.url);
      intProber.hook = async (endpoint: string, role: ConnectEndpointRole, _t: number,
        cancelToken: ConnectProbeCancelToken,
        candidate?: ConnectEndpointCandidate): Promise<ConnectProbeResult<string>> => {
        if (endpoint === def.url) {
          await new Promise<void>((resolve: () => void) => {
            const timer: number = setTimeout(() => resolve(), 200);
            cancelToken.onCancel(() => {
              clearTimeout(timer);
              resolve();
            });
          });
        }
        return new ConnectProbeResult<string>(
          endpoint, role, false, 2, undefined, new Error('down'),
          ConnectErrorCategory.NetworkUnreachable, candidate?.id ?? endpoint);
      };
      const interrupted: Promise<ConnectResolution<string>> = intCoord.connect(ConnectTriggerReason.Manual);
      intCoord.probeOptionalNow(ConnectTriggerReason.Manual);
      await intCoord.waitForPendingOptionalProbe();
      try {
        await interrupted;
      } catch (_error) {
        // 预期被替代
      }
      expect(intCoord.currentState()).assertEqual(ConnectState.Connected);

      // 并发旧端点故障在切换已完成至健康新端点后返回 true 以允许幂等重试
      intProber.hook = undefined;
      intProber.available.add(opt.url);
      expect(await intCoord.reportEndpointFailure(def.url, new Error('late timeout'))).assertTrue();
      expect(intCoord.currentActiveEndpoint()).assertEqual(opt.url);
      expect(await intCoord.reportEndpointFailure(def.url, new Error('concurrent stale'))).assertTrue();
      expect(await intCoord.reportEndpointFailure('https://unknown.example.com/', new Error('other'))).assertFalse();
      intCoord.dispose();
    });
  });
}
