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

import { BusinessError } from '@kit.BasicServicesKit';
import { connection } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { ConnectNetworkSnapshot } from '../model/ConnectModels';
import { ConnectNetworkMonitor } from '../ports/ConnectPorts';

const DOMAIN: number = 0x0000;
const TAG: string = 'ConnectNetMonitor';
const DEFAULT_NET_RECHECK_DELAY_MS: number = 400;

/** 内部适配器接口，供 SystemNetworkMonitor 解耦系统 API 与单元测试。 */
export interface NetConnectionLike {
  onAvailable(callback: (netHandle: connection.NetHandle) => void): void;
  onCapabilitiesChange(callback: (info: connection.NetCapabilityInfo) => void): void;
  onConnectionPropertiesChange(callback: (info: connection.NetConnectionPropertyInfo) => void): void;
  onLost(callback: (netHandle: connection.NetHandle) => void): void;
  register(callback: (error: BusinessError) => void): void;
  unregister(callback: (error: BusinessError) => void): void;
}

/** 内部系统网络适配器接口，不从 HAR Index 导出。 */
export interface SystemNetworkAdapter {
  createNetConnection(netSpecifier?: connection.NetSpecifier): NetConnectionLike;
  getDefaultNetSync(): connection.NetHandle;
  getAllNetsSync(): Array<connection.NetHandle>;
  getNetCapabilitiesSync(netHandle: connection.NetHandle): connection.NetCapabilities;
  getConnectionPropertiesSync(netHandle: connection.NetHandle): connection.ConnectionProperties;
}

class DefaultNetConnectionWrapper implements NetConnectionLike {
  private readonly raw: connection.NetConnection;

  constructor(raw: connection.NetConnection) {
    this.raw = raw;
  }

  onAvailable(callback: (netHandle: connection.NetHandle) => void): void {
    this.raw.on('netAvailable', callback);
  }

  onCapabilitiesChange(callback: (info: connection.NetCapabilityInfo) => void): void {
    this.raw.on('netCapabilitiesChange', callback);
  }

  onConnectionPropertiesChange(callback: (info: connection.NetConnectionPropertyInfo) => void): void {
    this.raw.on('netConnectionPropertiesChange', callback);
  }

  onLost(callback: (netHandle: connection.NetHandle) => void): void {
    this.raw.on('netLost', callback);
  }

  register(callback: (error: BusinessError) => void): void {
    this.raw.register(callback);
  }

  unregister(callback: (error: BusinessError) => void): void {
    this.raw.unregister(callback);
  }
}

class DefaultSystemNetworkAdapter implements SystemNetworkAdapter {
  createNetConnection(netSpecifier?: connection.NetSpecifier): NetConnectionLike {
    const raw: connection.NetConnection = netSpecifier !== undefined ?
      connection.createNetConnection(netSpecifier) :
      connection.createNetConnection();
    return new DefaultNetConnectionWrapper(raw);
  }

  getDefaultNetSync(): connection.NetHandle {
    return connection.getDefaultNetSync();
  }

  getAllNetsSync(): Array<connection.NetHandle> {
    return connection.getAllNetsSync();
  }

  getNetCapabilitiesSync(netHandle: connection.NetHandle): connection.NetCapabilities {
    return connection.getNetCapabilitiesSync(netHandle);
  }

  getConnectionPropertiesSync(netHandle: connection.NetHandle): connection.ConnectionProperties {
    return connection.getConnectionPropertiesSync(netHandle);
  }
}

/**
 * 基于 @kit.NetworkKit 的系统网络切换监听器。
 * 宿主应用需在 module.json5 中声明 ohos.permission.GET_NETWORK_INFO。
 * 通过默认网 + VPN 复合指纹（含 NET_CAPABILITY_VALIDATED）过滤重复事件、次网卡噪音与 IPv6 临时地址抖动，
 * 并通过独立的 BEARER_VPN 监听感知 Tailscale/WireGuard 等组网隧道开关，同时在双网 netLost 或迟到默认网切换时安排短暂回查。
 */
export class SystemNetworkMonitor implements ConnectNetworkMonitor {
  private readonly adapter: SystemNetworkAdapter;
  private netConnection?: NetConnectionLike;
  private vpnNetConnection?: NetConnectionLike;
  private readonly activeVpnNetIds: Set<number> = new Set<number>();
  private listener?: (snapshot: ConnectNetworkSnapshot) => void;
  private onError?: (error: Error) => void;
  private lastFingerprint: string = '';
  private active: boolean = false;
  private pendingRecheckTimer?: number;

  constructor(adapter: SystemNetworkAdapter = new DefaultSystemNetworkAdapter()) {
    this.adapter = adapter;
  }

  start(listener: (snapshot: ConnectNetworkSnapshot) => void, onError?: (error: Error) => void): void {
    this.stop();
    this.listener = listener;
    this.onError = onError;
    this.active = true;
    this.lastFingerprint = this.readCurrentFingerprint();
    hilog.info(DOMAIN, TAG, 'start monitoring (initial=%{public}s)', this.lastFingerprint);
    let createdMainConn: NetConnectionLike | undefined;
    try {
      const netCon: NetConnectionLike = this.adapter.createNetConnection();
      createdMainConn = netCon;
      this.netConnection = netCon;
      netCon.onAvailable((netHandle: connection.NetHandle) => {
        if (!this.isCurrentConnection(netCon)) {
          return;
        }
        hilog.info(DOMAIN, TAG, 'netAvailable netId=%{public}d', netHandle.netId);
        this.emitForHandle(netHandle, true, undefined, undefined, true);
      });
      netCon.onCapabilitiesChange((info: connection.NetCapabilityInfo) => {
        if (!this.isCurrentConnection(netCon)) {
          return;
        }
        this.emitForHandle(info.netHandle, true, info.netCap);
      });
      netCon.onConnectionPropertiesChange((info: connection.NetConnectionPropertyInfo) => {
        if (!this.isCurrentConnection(netCon)) {
          return;
        }
        this.emitForHandle(info.netHandle, true, undefined, info.connectionProperties);
      });
      netCon.onLost((lostHandle: connection.NetHandle) => {
        if (!this.isCurrentConnection(netCon)) {
          return;
        }
        hilog.info(DOMAIN, TAG, 'netLost netId=%{public}d', lostHandle.netId);
        this.handleNetLost(lostHandle);
      });
      netCon.register((error: BusinessError) => {
        if (!this.isCurrentConnection(netCon)) {
          return;
        }
        if (error !== undefined && error !== null) {
          hilog.warn(DOMAIN, TAG, 'register NetConnection failed: %{public}s', JSON.stringify(error));
          const errCallback: ((err: Error) => void) | undefined = this.onError;
          this.active = false;
          this.listener = undefined;
          this.onError = undefined;
          this.netConnection = undefined;
          const vpnConn: NetConnectionLike | undefined = this.vpnNetConnection;
          this.vpnNetConnection = undefined;
          this.activeVpnNetIds.clear();
          this.unregisterConnection(vpnConn, 'VPN ');
          this.clearRecheckTimer();
          if (errCallback !== undefined) {
            errCallback(new Error(`网络监听注册失败：${JSON.stringify(error)}`));
          }
          return;
        }
        hilog.info(DOMAIN, TAG, 'register NetConnection succeeded');
      });
      this.startVpnMonitoring();
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'start SystemNetworkMonitor failed: %{public}s', JSON.stringify(error));
      const errCallback: ((err: Error) => void) | undefined = this.onError;
      this.active = false;
      this.listener = undefined;
      this.onError = undefined;
      this.netConnection = undefined;
      const vpnConn: NetConnectionLike | undefined = this.vpnNetConnection;
      this.vpnNetConnection = undefined;
      this.activeVpnNetIds.clear();
      this.unregisterConnection(createdMainConn, '');
      this.unregisterConnection(vpnConn, 'VPN ');
      this.clearRecheckTimer();
      if (errCallback !== undefined) {
        const err: Error = error instanceof Error ? error : new Error(JSON.stringify(error));
        errCallback(err);
      }
    }
  }

  stop(): void {
    this.active = false;
    this.listener = undefined;
    this.onError = undefined;
    this.clearRecheckTimer();
    const current: NetConnectionLike | undefined = this.netConnection;
    const currentVpn: NetConnectionLike | undefined = this.vpnNetConnection;
    this.netConnection = undefined;
    this.vpnNetConnection = undefined;
    this.activeVpnNetIds.clear();
    this.unregisterConnection(current, '');
    this.unregisterConnection(currentVpn, 'VPN ');
  }

  currentSnapshot(): ConnectNetworkSnapshot {
    const defaultHandle: connection.NetHandle | undefined = this.safeGetDefaultNet();
    if (defaultHandle === undefined || defaultHandle.netId <= 0) {
      const vpnSuffix: string = this.buildVpnSuffix();
      if (vpnSuffix.length > 0) {
        return new ConnectNetworkSnapshot(true, `none|${vpnSuffix}`);
      }
      return new ConnectNetworkSnapshot(false, 'none');
    }
    return new ConnectNetworkSnapshot(true, this.buildCompositeFingerprint(defaultHandle));
  }

  private startVpnMonitoring(): void {
    if (!this.active) {
      return;
    }
    const vpnSpecifier: connection.NetSpecifier = {
      netCapabilities: {
        bearerTypes: [connection.NetBearType.BEARER_VPN]
      }
    };
    let createdVpnConn: NetConnectionLike | undefined;
    try {
      const vpnNetCon: NetConnectionLike = this.adapter.createNetConnection(vpnSpecifier);
      createdVpnConn = vpnNetCon;
      this.vpnNetConnection = vpnNetCon;
      vpnNetCon.onAvailable((vpnHandle: connection.NetHandle) => {
        if (!this.isCurrentVpnConnection(vpnNetCon)) {
          return;
        }
        this.activeVpnNetIds.add(vpnHandle.netId);
        hilog.info(DOMAIN, TAG, 'vpn netAvailable netId=%{public}d', vpnHandle.netId);
        this.emitForVpnHandle(vpnHandle, undefined, undefined, true);
      });
      vpnNetCon.onCapabilitiesChange((info: connection.NetCapabilityInfo) => {
        if (!this.isCurrentVpnConnection(vpnNetCon)) {
          return;
        }
        this.emitForVpnHandle(info.netHandle, info.netCap, undefined, false);
      });
      vpnNetCon.onConnectionPropertiesChange((info: connection.NetConnectionPropertyInfo) => {
        if (!this.isCurrentVpnConnection(vpnNetCon)) {
          return;
        }
        this.emitForVpnHandle(info.netHandle, undefined, info.connectionProperties, false);
      });
      vpnNetCon.onLost((lostHandle: connection.NetHandle) => {
        if (!this.isCurrentVpnConnection(vpnNetCon)) {
          return;
        }
        hilog.info(DOMAIN, TAG, 'vpn netLost netId=%{public}d', lostHandle.netId);
        this.handleVpnLost(lostHandle);
      });
      vpnNetCon.register((error: BusinessError) => {
        if (!this.isCurrentVpnConnection(vpnNetCon)) {
          return;
        }
        if (error !== undefined && error !== null) {
          // VPN 监听为尽力增强，失败仅记录告警，不得中断主网络监听。
          hilog.warn(DOMAIN, TAG, 'register VPN NetConnection failed: %{public}s', JSON.stringify(error));
          this.vpnNetConnection = undefined;
          return;
        }
        hilog.info(DOMAIN, TAG, 'register VPN NetConnection succeeded');
      });
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'start VPN NetConnection failed: %{public}s', JSON.stringify(error));
      if (this.vpnNetConnection === createdVpnConn) {
        this.vpnNetConnection = undefined;
      }
      this.unregisterConnection(createdVpnConn, 'VPN ');
    }
  }

  private unregisterConnection(conn: NetConnectionLike | undefined, label: string): void {
    if (conn === undefined) {
      return;
    }
    try {
      conn.unregister((error: BusinessError) => {
        if (error !== undefined && error !== null) {
          hilog.warn(DOMAIN, TAG, 'unregister %{public}sNetConnection failed: %{public}s',
            label, JSON.stringify(error));
        }
      });
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'unregister %{public}sNetConnection failed: %{public}s',
        label, JSON.stringify(error));
    }
  }

  private isCurrentConnection(netCon: NetConnectionLike): boolean {
    return this.active && this.netConnection === netCon;
  }

  private isCurrentVpnConnection(netCon: NetConnectionLike): boolean {
    return this.active && this.vpnNetConnection === netCon;
  }

  private handleNetLost(lostHandle: connection.NetHandle): void {
    // 联合检查已记录的活跃 VPN ID，避免内核已销毁句柄导致 getNetCapabilitiesSync 抛错漏走 VPN 清理。
    if (this.activeVpnNetIds.has(lostHandle.netId) || this.isVpnHandle(lostHandle)) {
      this.handleVpnLost(lostHandle);
      return;
    }
    const defaultHandle: connection.NetHandle | undefined = this.safeGetDefaultNet();
    // 多网并存时若仍有其他有效默认网络，则直接上报新默认网指纹，避免漏切或污染 lastFingerprint。
    if (defaultHandle !== undefined && defaultHandle.netId > 0 && defaultHandle.netId !== lostHandle.netId) {
      const nextFingerprint: string = this.buildCompositeFingerprint(defaultHandle);
      this.emitSnapshot(new ConnectNetworkSnapshot(true, nextFingerprint));
      return;
    }
    // 无默认网但仍有活跃 VPN 时保持在线，同时安排回查以捕捉迟到升格的新物理默认网络。
    const vpnSuffix: string = this.buildVpnSuffix();
    if (vpnSuffix.length > 0) {
      this.emitSnapshot(new ConnectNetworkSnapshot(true, `none|${vpnSuffix}`));
      this.scheduleDefaultNetRecheck(DEFAULT_NET_RECHECK_DELAY_MS);
      return;
    }
    this.emitSnapshot(new ConnectNetworkSnapshot(false, 'lost'));
    // 双网交接瞬间 defaultNet 可能短暂为 0，延时回查以捕捉迟到升格的新默认网络。
    this.scheduleDefaultNetRecheck(DEFAULT_NET_RECHECK_DELAY_MS);
  }

  private handleVpnLost(lostHandle: connection.NetHandle): void {
    this.activeVpnNetIds.delete(lostHandle.netId);
    const defaultHandle: connection.NetHandle | undefined = this.safeGetDefaultNet();
    // 若默认网络自身就是刚断开的 VPN，不得误判在线。
    const hasOtherDefault: boolean = defaultHandle !== undefined &&
      defaultHandle.netId > 0 &&
      defaultHandle.netId !== lostHandle.netId;
    if (hasOtherDefault) {
      const nextFingerprint: string = this.buildCompositeFingerprint(
        defaultHandle, undefined, undefined, undefined, undefined, undefined, lostHandle.netId);
      this.emitSnapshot(new ConnectNetworkSnapshot(true, nextFingerprint));
      return;
    }
    const excludedIds: Set<number> = new Set<number>([lostHandle.netId]);
    const vpnSuffix: string = this.buildVpnSuffix(undefined, undefined, undefined, excludedIds, false);
    if (vpnSuffix.length > 0) {
      this.emitSnapshot(new ConnectNetworkSnapshot(true, `none|${vpnSuffix}`));
      // 无物理默认网仅剩 VPN 时继续保留回查，防止双 VPN 断其一清掉物理默认网升格检测。
      this.scheduleDefaultNetRecheck(DEFAULT_NET_RECHECK_DELAY_MS);
      return;
    }
    this.emitSnapshot(new ConnectNetworkSnapshot(false, 'lost'));
    this.scheduleDefaultNetRecheck(DEFAULT_NET_RECHECK_DELAY_MS);
  }

  private emitForHandle(
    netHandle: connection.NetHandle,
    available: boolean,
    netCap?: connection.NetCapabilities,
    props?: connection.ConnectionProperties,
    isAvailableEvent: boolean = false
  ): void {
    if (!this.active) {
      return;
    }
    // 兼容部分机型主连接也会投递 VPN 网络事件的场景，统一委托 emitForVpnHandle 保证 isVpnStillLive 拦截生效。
    if (this.isVpnHandle(netHandle, netCap)) {
      if (isAvailableEvent) {
        this.activeVpnNetIds.add(netHandle.netId);
      }
      this.emitForVpnHandle(netHandle, netCap, props, isAvailableEvent);
      return;
    }
    const defaultHandle: connection.NetHandle | undefined = this.safeGetDefaultNet();
    if (defaultHandle !== undefined && defaultHandle.netId > 0 && defaultHandle.netId !== netHandle.netId) {
      hilog.info(DOMAIN, TAG, 'ignoring non-default netId=%{public}d (default=%{public}d), scheduling recheck',
        netHandle.netId, defaultHandle.netId);
      // 新网络先到达、系统稍后才将其升格为默认网时可能不再补发 netAvailable，安排短暂复查。
      this.scheduleDefaultNetRecheck(DEFAULT_NET_RECHECK_DELAY_MS);
      return;
    }
    const fingerprint: string = this.buildCompositeFingerprint(netHandle, netCap, props);
    this.emitSnapshot(new ConnectNetworkSnapshot(available, fingerprint));
  }

  private emitForVpnHandle(
    vpnHandle: connection.NetHandle,
    netCap?: connection.NetCapabilities,
    props?: connection.ConnectionProperties,
    isAvailableEvent: boolean = false
  ): void {
    if (!this.active) {
      return;
    }
    // 先拦截已断开 VPN 的迟到能力/属性回调，封堵默认 VPN 断开瞬间 getDefaultNetSync 尚未清空的复活竞态。
    if (!isAvailableEvent && !this.isVpnStillLive(vpnHandle.netId)) {
      return;
    }
    const defaultHandle: connection.NetHandle | undefined = this.safeGetDefaultNet();
    // VPN 自身即为默认网络时直接透传能力与属性给 base，避免重复计入且防止重读过期快照。
    if (defaultHandle !== undefined && defaultHandle.netId === vpnHandle.netId) {
      const fingerprint: string = this.buildCompositeFingerprint(vpnHandle, netCap, props);
      this.emitSnapshot(new ConnectNetworkSnapshot(true, fingerprint));
      return;
    }
    const validDefault: connection.NetHandle | undefined =
      defaultHandle !== undefined && defaultHandle.netId > 0 ? defaultHandle : undefined;
    const fingerprint: string = this.buildCompositeFingerprint(
      validDefault, undefined, undefined, vpnHandle, netCap, props, undefined, isAvailableEvent);
    this.emitSnapshot(new ConnectNetworkSnapshot(true, fingerprint));
  }

  private isVpnStillLive(netId: number): boolean {
    if (this.activeVpnNetIds.has(netId)) {
      return true;
    }
    const allNets: Array<connection.NetHandle> = this.safeGetAllNets();
    for (let index: number = 0; index < allNets.length; index++) {
      if (allNets[index].netId === netId) {
        return true;
      }
    }
    return false;
  }

  private emitSnapshot(snapshot: ConnectNetworkSnapshot): void {
    if (!this.active || this.listener === undefined) {
      return;
    }
    // 先做指纹去重再取消回查定时器，防止同指纹噪音事件抹掉待执行的默认网升格回查。
    if (snapshot.fingerprint === this.lastFingerprint) {
      return;
    }
    if (snapshot.available) {
      this.clearRecheckTimer();
    }
    hilog.info(DOMAIN, TAG, 'emit snapshot available=%{public}s fp=%{public}s (prev=%{public}s)',
      `${snapshot.available}`, snapshot.fingerprint, this.lastFingerprint);
    this.lastFingerprint = snapshot.fingerprint;
    this.listener(snapshot);
  }

  private scheduleDefaultNetRecheck(delayMs: number): void {
    if (!this.active) {
      return;
    }
    this.clearRecheckTimer();
    this.pendingRecheckTimer = setTimeout(() => {
      this.pendingRecheckTimer = undefined;
      if (!this.active) {
        return;
      }
      const defaultHandle: connection.NetHandle | undefined = this.safeGetDefaultNet();
      if (defaultHandle !== undefined && defaultHandle.netId > 0) {
        const fingerprint: string = this.buildCompositeFingerprint(defaultHandle);
        this.emitSnapshot(new ConnectNetworkSnapshot(true, fingerprint));
        return;
      }
      const vpnSuffix: string = this.buildVpnSuffix();
      if (vpnSuffix.length > 0) {
        this.emitSnapshot(new ConnectNetworkSnapshot(true, `none|${vpnSuffix}`));
      }
    }, delayMs);
  }

  private clearRecheckTimer(): void {
    if (this.pendingRecheckTimer !== undefined) {
      clearTimeout(this.pendingRecheckTimer);
      this.pendingRecheckTimer = undefined;
    }
  }

  private safeGetDefaultNet(): connection.NetHandle | undefined {
    try {
      return this.adapter.getDefaultNetSync();
    } catch (_error) {
      return undefined;
    }
  }

  private safeGetAllNets(): Array<connection.NetHandle> {
    try {
      return this.adapter.getAllNetsSync();
    } catch (_error) {
      return [];
    }
  }

  private isVpnHandle(netHandle: connection.NetHandle, netCap?: connection.NetCapabilities): boolean {
    try {
      const resolvedCap: connection.NetCapabilities = netCap ?? this.adapter.getNetCapabilitiesSync(netHandle);
      const bearers: Array<connection.NetBearType> = resolvedCap.bearerTypes ?? [];
      return bearers.includes(connection.NetBearType.BEARER_VPN);
    } catch (_error) {
      return false;
    }
  }

  private readCurrentFingerprint(): string {
    const handle: connection.NetHandle | undefined = this.safeGetDefaultNet();
    if (handle === undefined || handle.netId <= 0) {
      const vpnSuffix: string = this.buildVpnSuffix();
      return vpnSuffix.length > 0 ? `none|${vpnSuffix}` : 'none';
    }
    return this.buildCompositeFingerprint(handle);
  }

  private buildCompositeFingerprint(
    defaultHandle?: connection.NetHandle,
    defaultCap?: connection.NetCapabilities,
    defaultProps?: connection.ConnectionProperties,
    extraVpnHandle?: connection.NetHandle,
    extraVpnCap?: connection.NetCapabilities,
    extraVpnProps?: connection.ConnectionProperties,
    excludedVpnNetId?: number,
    allowInsertExtraVpn: boolean = false
  ): string {
    const excludedIds: Set<number> = new Set<number>();
    if (excludedVpnNetId !== undefined) {
      excludedIds.add(excludedVpnNetId);
    }
    // 当 VPN 自身成为默认网络时，base 已携带 id:<netId>，从 vpnSuffix 中排除以免重复计数。
    if (defaultHandle !== undefined && defaultHandle.netId > 0) {
      excludedIds.add(defaultHandle.netId);
    }
    const base: string = defaultHandle !== undefined && defaultHandle.netId > 0 ?
      this.buildFingerprint(defaultHandle, defaultCap, defaultProps) : 'none';
    const vpnSuffix: string = this.buildVpnSuffix(
      extraVpnHandle, extraVpnCap, extraVpnProps, excludedIds, allowInsertExtraVpn);
    return vpnSuffix.length > 0 ? `${base}|${vpnSuffix}` : base;
  }

  private buildVpnSuffix(
    extraVpnHandle?: connection.NetHandle,
    extraVpnCap?: connection.NetCapabilities,
    extraVpnProps?: connection.ConnectionProperties,
    excludedNetIds?: Set<number>,
    allowInsertExtra: boolean = false
  ): string {
    const vpnHandles: Map<number, connection.NetHandle> = new Map<number, connection.NetHandle>();
    const allNets: Array<connection.NetHandle> = this.safeGetAllNets();
    for (let index: number = 0; index < allNets.length; index++) {
      const handle: connection.NetHandle = allNets[index];
      const isExcluded: boolean = excludedNetIds !== undefined && excludedNetIds.has(handle.netId);
      if (handle.netId <= 0 || isExcluded) {
        continue;
      }
      if (this.isVpnHandle(handle)) {
        vpnHandles.set(handle.netId, handle);
      }
    }
    if (extraVpnHandle !== undefined && extraVpnHandle.netId > 0) {
      const extraExcluded: boolean = excludedNetIds !== undefined && excludedNetIds.has(extraVpnHandle.netId);
      const canInclude: boolean = allowInsertExtra ||
        vpnHandles.has(extraVpnHandle.netId) ||
        this.activeVpnNetIds.has(extraVpnHandle.netId);
      // 仅在 onAvailable 或已知存活时并入 extraVpnHandle，兼顾瞬时未刷新与防迟到回调复活。
      if (!extraExcluded && canInclude) {
        vpnHandles.set(extraVpnHandle.netId, extraVpnHandle);
      }
    }
    if (vpnHandles.size === 0) {
      return '';
    }
    const sortedIds: Array<number> = Array.from(vpnHandles.keys()).sort((a: number, b: number) => a - b);
    const segments: Array<string> = [];
    for (let index: number = 0; index < sortedIds.length; index++) {
      const netId: number = sortedIds[index];
      const handle: connection.NetHandle | undefined = vpnHandles.get(netId);
      if (handle === undefined) {
        continue;
      }
      const isExtra: boolean = extraVpnHandle !== undefined && extraVpnHandle.netId === netId;
      const parts: Array<string> = [`vpn:${netId}`];
      try {
        const resolvedProps: connection.ConnectionProperties = isExtra && extraVpnProps !== undefined ?
          extraVpnProps : this.adapter.getConnectionPropertiesSync(handle);
        if (resolvedProps.interfaceName !== undefined && resolvedProps.interfaceName.length > 0) {
          parts.push(resolvedProps.interfaceName);
        }
        const selectedAddrs: Array<string> = this.extractSelectedAddresses(resolvedProps);
        if (selectedAddrs.length > 0) {
          parts.push(selectedAddrs.join(','));
        }
      } catch (_error) {
        // 忽略 VPN 连接属性读取异常，至少保留 netId 标识。
      }
      try {
        const resolvedCap: connection.NetCapabilities = isExtra && extraVpnCap !== undefined ?
          extraVpnCap : this.adapter.getNetCapabilitiesSync(handle);
        const caps: Array<connection.NetCap> = resolvedCap.networkCap ?? [];
        const validated: boolean = caps.includes(connection.NetCap.NET_CAPABILITY_VALIDATED);
        parts.push(`v${validated ? '1' : '0'}`);
      } catch (_error) {
        // 忽略 VPN 能力读取异常。
      }
      segments.push(parts.join(':'));
    }
    return segments.join('|');
  }

  private buildFingerprint(
    netHandle: connection.NetHandle,
    netCap?: connection.NetCapabilities,
    props?: connection.ConnectionProperties
  ): string {
    const parts: Array<string> = [`id:${netHandle.netId}`];
    try {
      const resolvedCap: connection.NetCapabilities = netCap ?? this.adapter.getNetCapabilitiesSync(netHandle);
      const bearers: Array<number> = (resolvedCap.bearerTypes ?? []).slice().sort((a: number, b: number) => a - b);
      parts.push(`b:${bearers.join(',')}`);
      const caps: Array<connection.NetCap> = resolvedCap.networkCap ?? [];
      const validated: boolean = caps.includes(connection.NetCap.NET_CAPABILITY_VALIDATED);
      parts.push(`v:${validated ? '1' : '0'}`);
    } catch (_error) {
      // 忽略能力读取异常，退化使用 netId 与连接属性。
    }
    try {
      const resolvedProps: connection.ConnectionProperties =
        props ?? this.adapter.getConnectionPropertiesSync(netHandle);
      if (resolvedProps.interfaceName !== undefined && resolvedProps.interfaceName.length > 0) {
        parts.push(`if:${resolvedProps.interfaceName}`);
      }
      const selectedAddrs: Array<string> = this.extractSelectedAddresses(resolvedProps);
      if (selectedAddrs.length > 0) {
        parts.push(`ip:${selectedAddrs.join(',')}`);
      }
    } catch (_error) {
      // 忽略属性读取异常。
    }
    return parts.join('|');
  }

  private extractSelectedAddresses(props: connection.ConnectionProperties): Array<string> {
    const ipv4Set: Set<string> = new Set<string>();
    const ipv6Set: Set<string> = new Set<string>();
    const linkAddresses: Array<connection.LinkAddress> = props.linkAddresses ?? [];
    for (let index: number = 0; index < linkAddresses.length; index++) {
      const item: connection.LinkAddress = linkAddresses[index];
      const rawAddr: string = item.address.address;
      if (rawAddr.length === 0) {
        continue;
      }
      const lowerAddr: string = rawAddr.toLowerCase();
      // 按 RFC 4291 过滤 IPv6 link-local（fe80::/10）；存在 IPv4 时仅使用 IPv4，并去重/小写归一化。
      if (/^fe[89ab][0-9a-f]:/.test(lowerAddr)) {
        continue;
      }
      if (lowerAddr.includes(':')) {
        ipv6Set.add(`${lowerAddr}/${item.prefixLength}`);
      } else {
        ipv4Set.add(`${rawAddr}/${item.prefixLength}`);
      }
    }
    return ipv4Set.size > 0 ? Array.from(ipv4Set).sort() : Array.from(ipv6Set).sort();
  }
}
