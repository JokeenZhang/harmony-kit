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
import { BusinessError } from '@kit.BasicServicesKit';
import { connection } from '@kit.NetworkKit';
import { ConnectNetworkSnapshot } from '../main/ets/model/ConnectModels';
import { NetConnectionLike, SystemNetworkAdapter, SystemNetworkMonitor } from '../main/ets/network/SystemNetworkMonitor';

class FakeNetHandle {
  netId: number;

  constructor(netId: number) {
    this.netId = netId;
  }
}

class FakeNetAddress {
  address: string;

  constructor(address: string) {
    this.address = address;
  }
}

class FakeLinkAddress {
  address: FakeNetAddress;
  prefixLength: number;

  constructor(address: string, prefixLength: number) {
    this.address = new FakeNetAddress(address);
    this.prefixLength = prefixLength;
  }
}

class FakeNetCapabilities {
  bearerTypes: Array<connection.NetBearType>;
  networkCap: Array<connection.NetCap>;

  constructor(bearerTypes: Array<connection.NetBearType>, networkCap: Array<connection.NetCap> = []) {
    this.bearerTypes = bearerTypes;
    this.networkCap = networkCap;
  }
}

class FakeConnectionProperties {
  interfaceName: string;
  linkAddresses: Array<FakeLinkAddress>;

  constructor(interfaceName: string, linkAddresses: Array<FakeLinkAddress>) {
    this.interfaceName = interfaceName;
    this.linkAddresses = linkAddresses;
  }
}

class FakeBusinessError {
  code: number;
  name: string;
  message: string;

  constructor(code: number, message: string) {
    this.code = code;
    this.name = 'BusinessError';
    this.message = message;
  }
}

class FakeNetConnection implements NetConnectionLike {
  unregisteredCount: number = 0;
  private availableCb?: (netHandle: connection.NetHandle) => void;
  private capCb?: (info: connection.NetCapabilityInfo) => void;
  private propsCb?: (info: connection.NetConnectionPropertyInfo) => void;
  private lostCb?: (netHandle: connection.NetHandle) => void;
  private registerCb?: (error: BusinessError) => void;

  onAvailable(callback: (netHandle: connection.NetHandle) => void): void {
    this.availableCb = callback;
  }

  onCapabilitiesChange(callback: (info: connection.NetCapabilityInfo) => void): void {
    this.capCb = callback;
  }

  onConnectionPropertiesChange(callback: (info: connection.NetConnectionPropertyInfo) => void): void {
    this.propsCb = callback;
  }

  onLost(callback: (netHandle: connection.NetHandle) => void): void {
    this.lostCb = callback;
  }

  register(callback: (error: BusinessError) => void): void {
    this.registerCb = callback;
  }

  unregister(_callback: (error: BusinessError) => void): void {
    this.unregisteredCount += 1;
  }

  fireAvailable(netId: number): void {
    this.availableCb?.(new FakeNetHandle(netId) as Object as connection.NetHandle);
  }

  fireCap(netId: number, bearers: Array<connection.NetBearType>, networkCap: Array<connection.NetCap> = []): void {
    this.capCb?.({
      netHandle: new FakeNetHandle(netId) as Object as connection.NetHandle,
      netCap: new FakeNetCapabilities(bearers, networkCap) as Object as connection.NetCapabilities
    });
  }

  fireProps(netId: number, iface: string, addrs: Array<string>): void {
    const fakeProps: FakeConnectionProperties = new FakeConnectionProperties(
      iface,
      addrs.map((addr: string): FakeLinkAddress => new FakeLinkAddress(addr, addr.includes(':') ? 64 : 24))
    );
    this.propsCb?.({
      netHandle: new FakeNetHandle(netId) as Object as connection.NetHandle,
      connectionProperties: fakeProps as Object as connection.ConnectionProperties
    });
  }

  fireLost(netId: number): void {
    this.lostCb?.(new FakeNetHandle(netId) as Object as connection.NetHandle);
  }

  fireRegisterError(code: number, message: string): void {
    this.registerCb?.(new FakeBusinessError(code, message) as Object as BusinessError);
  }
}

class FakeSystemNetworkAdapter implements SystemNetworkAdapter {
  created: Array<FakeNetConnection> = [];
  defaultConnections: Array<FakeNetConnection> = [];
  vpnConnections: Array<FakeNetConnection> = [];
  allNets: Array<number> = [];
  failVpnCreate: boolean = false;
  defaultNetId: number = 100;
  capsMap: Map<number, Array<connection.NetBearType>> = new Map<number, Array<connection.NetBearType>>();
  throwCapsIds: Set<number> = new Set<number>();
  propsMap: Map<number, connection.ConnectionProperties> = new Map<number, connection.ConnectionProperties>();

  createNetConnection(netSpecifier?: connection.NetSpecifier): NetConnectionLike {
    const isVpn: boolean = netSpecifier !== undefined &&
      netSpecifier.netCapabilities.bearerTypes.includes(connection.NetBearType.BEARER_VPN);
    if (isVpn) {
      if (this.failVpnCreate) {
        throw new Error('vpn specifier unsupported');
      }
      const vpnConn: FakeNetConnection = new FakeNetConnection();
      this.vpnConnections.push(vpnConn);
      return vpnConn;
    }
    const conn: FakeNetConnection = new FakeNetConnection();
    this.defaultConnections.push(conn);
    this.created.push(conn);
    return conn;
  }

  getDefaultNetSync(): connection.NetHandle {
    return new FakeNetHandle(this.defaultNetId) as Object as connection.NetHandle;
  }

  getAllNetsSync(): Array<connection.NetHandle> {
    return this.allNets.map((netId: number): connection.NetHandle => {
      return new FakeNetHandle(netId) as Object as connection.NetHandle;
    });
  }

  getNetCapabilitiesSync(netHandle: connection.NetHandle): connection.NetCapabilities {
    if (this.throwCapsIds.has(netHandle.netId)) {
      throw new Error('net handle already destroyed');
    }
    const bearers: Array<connection.NetBearType> = this.capsMap.get(netHandle.netId) ?? [];
    return new FakeNetCapabilities(bearers) as Object as connection.NetCapabilities;
  }

  getConnectionPropertiesSync(netHandle: connection.NetHandle): connection.ConnectionProperties {
    const props: connection.ConnectionProperties | undefined = this.propsMap.get(netHandle.netId);
    if (props !== undefined) {
      return props;
    }
    return new FakeConnectionProperties('', []) as Object as connection.ConnectionProperties;
  }

  setProps(netId: number, iface: string, addrs: Array<string>): void {
    const fakeProps: FakeConnectionProperties = new FakeConnectionProperties(
      iface,
      addrs.map((addr: string): FakeLinkAddress => new FakeLinkAddress(addr, addr.includes(':') ? 64 : 24))
    );
    this.propsMap.set(netId, fakeProps as Object as connection.ConnectionProperties);
  }
}

export default function systemNetworkMonitorTest() {
  describe('systemNetworkMonitorUnitTest', () => {
    it('queriesDefaultNetOnNetLostAndAvoidsLostFingerprintPollution', 0, () => {
      const adapter: FakeSystemNetworkAdapter = new FakeSystemNetworkAdapter();
      adapter.defaultNetId = 100;
      adapter.capsMap.set(100, [connection.NetBearType.BEARER_WIFI]);
      adapter.setProps(100, 'wlan0', ['192.168.1.10']);
      adapter.capsMap.set(200, [connection.NetBearType.BEARER_CELLULAR]);
      adapter.setProps(200, 'rmnet0', ['10.0.0.2']);

      const events: Array<ConnectNetworkSnapshot> = [];
      const monitor: SystemNetworkMonitor = new SystemNetworkMonitor(adapter);
      monitor.start((snapshot: ConnectNetworkSnapshot) => events.push(snapshot));

      // Wi-Fi 断开且系统默认网已切至蜂窝：必须发出蜂窝可用快照而非 lost
      adapter.defaultNetId = 200;
      adapter.created[0].fireLost(100);
      expect(events.length).assertEqual(1);
      expect(events[0].available).assertTrue();
      expect(events[0].fingerprint.includes('id:200')).assertTrue();

      // netAvailable(蜂窝) 已到达后旧 Wi-Fi 的 netLost 晚到：同指纹去重，不得污染为 lost
      adapter.created[0].fireAvailable(200);
      adapter.created[0].fireLost(100);
      expect(events.length).assertEqual(1);

      // 确实无默认网时才发 lost
      adapter.defaultNetId = 0;
      adapter.created[0].fireLost(200);
      expect(events.length).assertEqual(2);
      expect(events[1].available).assertFalse();
      expect(events[1].fingerprint).assertEqual('lost');
      monitor.stop();
    });

    it('ignoresStaleConnectionCallbacksAndReportsRegisterError', 0, () => {
      const adapter: FakeSystemNetworkAdapter = new FakeSystemNetworkAdapter();
      adapter.defaultNetId = 100;
      adapter.capsMap.set(100, [connection.NetBearType.BEARER_WIFI]);
      adapter.setProps(100, 'wlan0', ['192.168.1.10']);
      adapter.capsMap.set(200, [connection.NetBearType.BEARER_CELLULAR]);
      adapter.setProps(200, 'rmnet0', ['10.0.0.2']);

      const events: Array<ConnectNetworkSnapshot> = [];
      const errors: Array<string> = [];
      const monitor: SystemNetworkMonitor = new SystemNetworkMonitor(adapter);
      monitor.start(
        (snapshot: ConnectNetworkSnapshot) => events.push(snapshot),
        (error: Error) => errors.push(error.message)
      );
      const firstConn: FakeNetConnection = adapter.created[0];
      monitor.stop();
      monitor.start(
        (snapshot: ConnectNetworkSnapshot) => events.push(snapshot),
        (error: Error) => errors.push(error.message)
      );
      const secondConn: FakeNetConnection = adapter.created[1];

      // 快速 stop() -> start() 后旧连接实例回调不得穿透
      adapter.defaultNetId = 200;
      firstConn.fireAvailable(200);
      expect(events.length).assertEqual(0);

      // 异步 register 报错触发 onError 回调
      secondConn.fireRegisterError(2101022, 'too many requests');
      expect(errors.length).assertEqual(1);
      expect(firstConn.unregisteredCount).assertEqual(1);
      monitor.stop();
    });

    it('ignoresIpv6TempChurnAndNonDefaultInterfaceEvents', 0, () => {
      const adapter: FakeSystemNetworkAdapter = new FakeSystemNetworkAdapter();
      adapter.defaultNetId = 100;
      adapter.capsMap.set(100, [connection.NetBearType.BEARER_WIFI]);
      adapter.setProps(100, 'wlan0', ['192.168.1.10', 'fe80::1', '2408:8207::1']);

      const events: Array<ConnectNetworkSnapshot> = [];
      const monitor: SystemNetworkMonitor = new SystemNetworkMonitor(adapter);
      monitor.start((snapshot: ConnectNetworkSnapshot) => events.push(snapshot));

      // IPv4 未变仅 IPv6 临时地址轮换 -> 指纹不变，不产生假切网事件
      adapter.created[0].fireProps(100, 'wlan0', ['192.168.1.10', 'fe80::2', '2408:8207::abcd']);
      expect(events.length).assertEqual(0);

      // 非默认网接口能力变更 -> 忽略噪音
      adapter.created[0].fireCap(999, [connection.NetBearType.BEARER_CELLULAR]);
      expect(events.length).assertEqual(0);

      // 真实 IPv4 变更 -> 触发切网
      adapter.created[0].fireProps(100, 'wlan0', ['192.168.2.25']);
      expect(events.length).assertEqual(1);
      expect(events[0].fingerprint.includes('192.168.2.25')).assertTrue();
      monitor.stop();
    });

    it('emitsOnValidatedChangeAndRechecksLateDefaultNetAfterNetLost', 0, async () => {
      const adapter: FakeSystemNetworkAdapter = new FakeSystemNetworkAdapter();
      adapter.defaultNetId = 100;
      adapter.capsMap.set(100, [connection.NetBearType.BEARER_WIFI]);
      adapter.setProps(100, 'wlan0', ['192.168.1.10']);
      adapter.capsMap.set(200, [connection.NetBearType.BEARER_CELLULAR]);
      adapter.setProps(200, 'rmnet0', ['10.0.0.2']);

      const events: Array<ConnectNetworkSnapshot> = [];
      const monitor: SystemNetworkMonitor = new SystemNetworkMonitor(adapter);
      monitor.start((snapshot: ConnectNetworkSnapshot) => events.push(snapshot));

      // NET_CAPABILITY_VALIDATED 从 0 -> 1 时必须触发新快照，避免初切网未就绪后不再重试
      adapter.created[0].fireCap(100, [connection.NetBearType.BEARER_WIFI],
        [connection.NetCap.NET_CAPABILITY_VALIDATED]);
      expect(events.length).assertEqual(1);
      expect(events[0].fingerprint.includes('v:1')).assertTrue();

      // netLost 当刻 defaultNet 短暂为 0，随后蜂窝升为默认网 -> 迟到回查自动补发蜂窝可用快照
      adapter.defaultNetId = 0;
      adapter.created[0].fireLost(100);
      expect(events.length).assertEqual(2);
      expect(events[1].available).assertFalse();
      adapter.defaultNetId = 200;
      await new Promise<void>((resolve: () => void) => {
        setTimeout(() => resolve(), 500);
      });
      expect(events.length).assertEqual(3);
      expect(events[2].available).assertTrue();
      expect(events[2].fingerprint.includes('id:200')).assertTrue();
      monitor.stop();
    });

    it('detectsVpnLifecycleInitialStateAndIgnoresVpnIpv6LinkLocalChurn', 0, () => {
      const adapter: FakeSystemNetworkAdapter = new FakeSystemNetworkAdapter();
      adapter.defaultNetId = 200;
      adapter.allNets = [200];
      adapter.capsMap.set(200, [connection.NetBearType.BEARER_CELLULAR]);
      adapter.setProps(200, 'rmnet0', ['10.0.0.2']);
      adapter.capsMap.set(300, [connection.NetBearType.BEARER_VPN]);
      adapter.setProps(300, 'tun0', ['100.64.0.5', 'fe80::1']);

      const events: Array<ConnectNetworkSnapshot> = [];
      const monitor: SystemNetworkMonitor = new SystemNetworkMonitor(adapter);
      monitor.start((snapshot: ConnectNetworkSnapshot) => events.push(snapshot));
      expect(adapter.vpnConnections.length).assertEqual(1);

      // 连接 VPN（即使 getAllNetsSync 尚未刷新）-> 必须发出包含默认网与 vpn:300 的可用快照
      adapter.vpnConnections[0].fireAvailable(300);
      expect(events.length).assertEqual(1);
      expect(events[0].available).assertTrue();
      expect(events[0].fingerprint.includes('id:200')).assertTrue();
      expect(events[0].fingerprint.includes('vpn:300:tun0:100.64.0.5/24')).assertTrue();

      // 相同 IPv4 仅 IPv6 link-local 变化 -> 指纹去重不触发
      adapter.allNets = [200, 300];
      adapter.vpnConnections[0].fireProps(300, 'tun0', ['100.64.0.5', 'fe80::99']);
      expect(events.length).assertEqual(1);

      // 断开 VPN（即使 getAllNetsSync 暂未移除 300）-> 保持 available=true 且去掉 vpn:300
      adapter.vpnConnections[0].fireLost(300);
      expect(events.length).assertEqual(2);
      expect(events[1].available).assertTrue();
      expect(events[1].fingerprint.includes('id:200')).assertTrue();
      expect(events[1].fingerprint.includes('vpn:300')).assertFalse();

      // 已连接 VPN 时重新 start() 与 currentSnapshot() 均能识别初始 VPN 状态
      monitor.stop();
      const snapshotWithVpn: ConnectNetworkSnapshot = monitor.currentSnapshot();
      expect(snapshotWithVpn.available).assertTrue();
      expect(snapshotWithVpn.fingerprint.includes('id:200')).assertTrue();
      expect(snapshotWithVpn.fingerprint.includes('vpn:300:tun0:100.64.0.5/24')).assertTrue();

      const restartEvents: Array<ConnectNetworkSnapshot> = [];
      monitor.start((snapshot: ConnectNetworkSnapshot) => restartEvents.push(snapshot));
      adapter.vpnConnections[1].fireAvailable(300);
      expect(restartEvents.length).assertEqual(0);
      monitor.stop();
    });

    it('isolatesVpnRegistrationFailureAndCleansUpBothConnectionsOnStop', 0, () => {
      const adapter: FakeSystemNetworkAdapter = new FakeSystemNetworkAdapter();
      adapter.defaultNetId = 100;
      adapter.allNets = [100];
      adapter.capsMap.set(100, [connection.NetBearType.BEARER_WIFI]);
      adapter.setProps(100, 'wlan0', ['192.168.1.10']);
      adapter.capsMap.set(200, [connection.NetBearType.BEARER_CELLULAR]);
      adapter.setProps(200, 'rmnet0', ['10.0.0.2']);
      adapter.capsMap.set(300, [connection.NetBearType.BEARER_VPN]);
      adapter.setProps(300, 'tun0', ['100.64.0.8']);

      const events: Array<ConnectNetworkSnapshot> = [];
      const errors: Array<string> = [];
      const monitor: SystemNetworkMonitor = new SystemNetworkMonitor(adapter);
      monitor.start(
        (snapshot: ConnectNetworkSnapshot) => events.push(snapshot),
        (error: Error) => errors.push(error.message)
      );
      const firstDefault: FakeNetConnection = adapter.created[0];
      const firstVpn: FakeNetConnection = adapter.vpnConnections[0];

      // VPN 注册失败不得触发 onError，也不影响主网络监听
      firstVpn.fireRegisterError(2101022, 'vpn register failed');
      expect(errors.length).assertEqual(0);
      adapter.defaultNetId = 200;
      firstDefault.fireAvailable(200);
      expect(events.length).assertEqual(1);
      expect(events[0].fingerprint.includes('id:200')).assertTrue();

      // 重新 start 后 stop() 必须同时反注册主连接与 VPN 连接，旧 VPN 回调不得穿透
      monitor.start(
        (snapshot: ConnectNetworkSnapshot) => events.push(snapshot),
        (error: Error) => errors.push(error.message)
      );
      const secondDefault: FakeNetConnection = adapter.created[1];
      const secondVpn: FakeNetConnection = adapter.vpnConnections[1];
      firstVpn.fireAvailable(300);
      expect(events.length).assertEqual(1);

      monitor.stop();
      expect(secondDefault.unregisteredCount).assertEqual(1);
      expect(secondVpn.unregisteredCount).assertEqual(1);
    });

    it('isolatesSyncVpnCreateErrorAndUnregistersVpnOnMainRegisterFailure', 0, () => {
      const adapter: FakeSystemNetworkAdapter = new FakeSystemNetworkAdapter();
      adapter.defaultNetId = 100;
      adapter.allNets = [100];
      adapter.failVpnCreate = true;
      adapter.capsMap.set(100, [connection.NetBearType.BEARER_WIFI]);
      adapter.setProps(100, 'wlan0', ['192.168.1.10']);
      adapter.capsMap.set(200, [connection.NetBearType.BEARER_CELLULAR]);
      adapter.setProps(200, 'rmnet0', ['10.0.0.2']);

      const events: Array<ConnectNetworkSnapshot> = [];
      const errors: Array<string> = [];
      const monitor: SystemNetworkMonitor = new SystemNetworkMonitor(adapter);
      monitor.start(
        (snapshot: ConnectNetworkSnapshot) => events.push(snapshot),
        (error: Error) => errors.push(error.message)
      );
      expect(errors.length).assertEqual(0);
      expect(adapter.vpnConnections.length).assertEqual(0);
      adapter.defaultNetId = 200;
      adapter.created[0].fireAvailable(200);
      expect(events.length).assertEqual(1);
      expect(events[0].fingerprint.includes('id:200')).assertTrue();

      // 主连接异步 register 报错时必须同时反注册已创建的 VPN 连接
      adapter.failVpnCreate = false;
      monitor.start(
        (snapshot: ConnectNetworkSnapshot) => events.push(snapshot),
        (error: Error) => errors.push(error.message)
      );
      const secondDefault: FakeNetConnection = adapter.created[1];
      const vpnConn: FakeNetConnection = adapter.vpnConnections[0];
      secondDefault.fireRegisterError(2101022, 'main register failed');
      expect(errors.length).assertEqual(1);
      expect(vpnConn.unregisteredCount).assertEqual(1);
      monitor.stop();
    });

    it('keepsOnlineWhenOnlyVpnRemainsAndRecoversAfterFullDisconnect', 0, async () => {
      const adapter: FakeSystemNetworkAdapter = new FakeSystemNetworkAdapter();
      adapter.defaultNetId = 100;
      adapter.allNets = [100, 300, 301];
      adapter.capsMap.set(100, [connection.NetBearType.BEARER_WIFI]);
      adapter.setProps(100, 'wlan0', ['192.168.1.10']);
      adapter.capsMap.set(300, [connection.NetBearType.BEARER_VPN]);
      adapter.setProps(300, 'tun0', ['100.64.0.5']);
      adapter.capsMap.set(301, [connection.NetBearType.BEARER_VPN]);
      adapter.setProps(301, 'tun1', ['100.64.0.6']);

      const events: Array<ConnectNetworkSnapshot> = [];
      const monitor: SystemNetworkMonitor = new SystemNetworkMonitor(adapter);
      monitor.start((snapshot: ConnectNetworkSnapshot) => events.push(snapshot));

      // 默认网丢失但两条 VPN 仍在线 -> 保持 available=true 且输出 none|vpn:300...|vpn:301...
      adapter.defaultNetId = 0;
      adapter.allNets = [300, 301];
      adapter.created[0].fireLost(100);
      expect(events.length).assertEqual(1);
      expect(events[0].available).assertTrue();
      expect(events[0].fingerprint.startsWith('none|vpn:300:')).assertTrue();
      expect(events[0].fingerprint.includes('|vpn:301:')).assertTrue();

      // 断开其中一条 VPN -> 仍在线，仅保留 vpn:301
      adapter.allNets = [301];
      adapter.vpnConnections[0].fireLost(300);
      expect(events.length).assertEqual(2);
      expect(events[1].available).assertTrue();
      expect(events[1].fingerprint.includes('vpn:300')).assertFalse();
      expect(events[1].fingerprint.includes('vpn:301')).assertTrue();

      // 最后一条 VPN 断开 -> 发 available=false ('lost')，随后回查发现 VPN 恢复则补发在线
      adapter.allNets = [];
      adapter.vpnConnections[0].fireLost(301);
      expect(events.length).assertEqual(3);
      expect(events[2].available).assertFalse();
      expect(events[2].fingerprint).assertEqual('lost');

      adapter.allNets = [300];
      await new Promise<void>((resolve: () => void) => {
        setTimeout(() => resolve(), 500);
      });
      expect(events.length).assertEqual(4);
      expect(events[3].available).assertTrue();
      expect(events[3].fingerprint.startsWith('none|vpn:300:')).assertTrue();
      monitor.stop();
    });

    it('deduplicatesDefaultVpnAndPreservesRecheckTimerOnSameFingerprintNoise', 0, async () => {
      const adapter: FakeSystemNetworkAdapter = new FakeSystemNetworkAdapter();
      adapter.defaultNetId = 300;
      adapter.allNets = [300];
      adapter.capsMap.set(300, [connection.NetBearType.BEARER_VPN]);
      adapter.setProps(300, 'tun0', ['100.64.0.9']);
      adapter.capsMap.set(200, [connection.NetBearType.BEARER_CELLULAR]);
      adapter.setProps(200, 'rmnet0', ['10.0.0.2']);

      const events: Array<ConnectNetworkSnapshot> = [];
      const monitor: SystemNetworkMonitor = new SystemNetworkMonitor(adapter);
      const initial: ConnectNetworkSnapshot = monitor.currentSnapshot();
      // VPN 自身为默认网时不得在 vpnSuffix 重复出现同一 netId
      expect(initial.fingerprint.includes('id:300')).assertTrue();
      expect(initial.fingerprint.includes('vpn:300')).assertFalse();

      monitor.start((snapshot: ConnectNetworkSnapshot) => events.push(snapshot));
      // VPN 自身为默认网且 netLost 瞬时 getDefaultNetSync 尚未清空 -> 仍不得误判在线
      adapter.allNets = [];
      adapter.vpnConnections[0].fireLost(300);
      expect(events.length).assertEqual(1);
      expect(events[0].available).assertFalse();
      expect(events[0].fingerprint).assertEqual('lost');
      monitor.stop();

      // 非默认网 onAvailable 安排 400ms 回查期间收到旧默认网同指纹事件，不得取消回查
      const raceAdapter: FakeSystemNetworkAdapter = new FakeSystemNetworkAdapter();
      raceAdapter.defaultNetId = 100;
      raceAdapter.allNets = [100, 200];
      raceAdapter.capsMap.set(100, [connection.NetBearType.BEARER_WIFI]);
      raceAdapter.setProps(100, 'wlan0', ['192.168.1.10']);
      raceAdapter.capsMap.set(200, [connection.NetBearType.BEARER_CELLULAR]);
      raceAdapter.setProps(200, 'rmnet0', ['10.0.0.2']);

      const raceEvents: Array<ConnectNetworkSnapshot> = [];
      const raceMonitor: SystemNetworkMonitor = new SystemNetworkMonitor(raceAdapter);
      raceMonitor.start((snapshot: ConnectNetworkSnapshot) => raceEvents.push(snapshot));
      raceAdapter.created[0].fireAvailable(200);
      // 同指纹重复事件抵达
      raceAdapter.created[0].fireProps(100, 'wlan0', ['192.168.1.10']);
      raceAdapter.defaultNetId = 200;
      await new Promise<void>((resolve: () => void) => {
        setTimeout(() => resolve(), 500);
      });
      expect(raceEvents.length).assertEqual(1);
      expect(raceEvents[0].fingerprint.includes('id:200')).assertTrue();
      raceMonitor.stop();
    });

    it('preventsStaleVpnResurrectionNormalizesIpv6AndTracksVpnValidated', 0, () => {
      const adapter: FakeSystemNetworkAdapter = new FakeSystemNetworkAdapter();
      adapter.defaultNetId = 100;
      adapter.allNets = [100];
      adapter.capsMap.set(100, [connection.NetBearType.BEARER_WIFI]);
      adapter.setProps(100, 'wlan0', ['FEBF::1', '2001:DB8::1', '2001:db8::1']);
      adapter.capsMap.set(300, [connection.NetBearType.BEARER_VPN]);
      adapter.setProps(300, 'tun0', ['100.64.0.5']);

      const events: Array<ConnectNetworkSnapshot> = [];
      const monitor: SystemNetworkMonitor = new SystemNetworkMonitor(adapter);
      const snap: ConnectNetworkSnapshot = monitor.currentSnapshot();
      // febf::1 按 RFC 4291 过滤，IPv6 统一小写去重
      expect(snap.fingerprint.includes('febf')).assertFalse();
      expect(snap.fingerprint.includes('ip:2001:db8::1/64')).assertTrue();
      expect(snap.fingerprint.includes('2001:db8::1/64,2001:db8::1/64')).assertFalse();

      monitor.start((snapshot: ConnectNetworkSnapshot) => events.push(snapshot));
      adapter.vpnConnections[0].fireAvailable(300);
      expect(events.length).assertEqual(1);
      expect(events[0].fingerprint.includes('vpn:300:tun0:100.64.0.5/24:v0')).assertTrue();

      // VPN VALIDATED 变化必须触发新快照
      adapter.allNets = [100, 300];
      adapter.vpnConnections[0].fireCap(300, [connection.NetBearType.BEARER_VPN],
        [connection.NetCap.NET_CAPABILITY_VALIDATED]);
      expect(events.length).assertEqual(2);
      expect(events[1].fingerprint.includes('vpn:300:tun0:100.64.0.5/24:v1')).assertTrue();

      // onLost 后且系统列表已移除该 VPN，迟到 onConnectionPropertiesChange 不得复活
      adapter.allNets = [100];
      adapter.vpnConnections[0].fireLost(300);
      expect(events.length).assertEqual(3);
      expect(events[2].fingerprint.includes('vpn:300')).assertFalse();

      adapter.vpnConnections[0].fireProps(300, 'tun0', ['100.64.0.99']);
      expect(events.length).assertEqual(3);
      monitor.stop();
    });

    it('handlesDestroyedVpnHandleOnMainNetLostMainVpnAvailableAndDualVpnRecheck', 0, async () => {
      // 主连接投递 VPN onAvailable + 内核已销毁句柄导致 netLost 时 getNetCapabilitiesSync 抛错
      const adapter: FakeSystemNetworkAdapter = new FakeSystemNetworkAdapter();
      adapter.defaultNetId = 200;
      adapter.allNets = [200];
      adapter.capsMap.set(200, [connection.NetBearType.BEARER_CELLULAR]);
      adapter.setProps(200, 'rmnet0', ['10.0.0.2']);
      adapter.capsMap.set(300, [connection.NetBearType.BEARER_VPN]);
      adapter.setProps(300, 'tun0', ['100.64.0.5']);

      const events: Array<ConnectNetworkSnapshot> = [];
      const monitor: SystemNetworkMonitor = new SystemNetworkMonitor(adapter);
      monitor.start((snapshot: ConnectNetworkSnapshot) => events.push(snapshot));

      adapter.created[0].fireAvailable(300);
      expect(events.length).assertEqual(1);
      expect(events[0].fingerprint.includes('vpn:300')).assertTrue();

      adapter.throwCapsIds.add(300);
      adapter.created[0].fireLost(300);
      expect(events.length).assertEqual(2);
      expect(events[1].available).assertTrue();
      expect(events[1].fingerprint.includes('vpn:300')).assertFalse();
      // 校验 activeVpnNetIds 已被清除：断开后迟到 VPN 属性回调不得复活 vpn:300
      adapter.vpnConnections[0].fireProps(300, 'tun0', ['100.64.0.99']);
      expect(events.length).assertEqual(2);
      monitor.stop();

      // 无默认网双 VPN 断其一时仍保留 400ms 物理默认网回查并恢复默认网
      const dualVpnAdapter: FakeSystemNetworkAdapter = new FakeSystemNetworkAdapter();
      dualVpnAdapter.defaultNetId = 100;
      dualVpnAdapter.allNets = [100, 300, 301];
      dualVpnAdapter.capsMap.set(100, [connection.NetBearType.BEARER_WIFI]);
      dualVpnAdapter.setProps(100, 'wlan0', ['192.168.1.10']);
      dualVpnAdapter.capsMap.set(300, [connection.NetBearType.BEARER_VPN]);
      dualVpnAdapter.setProps(300, 'tun0', ['100.64.0.5']);
      dualVpnAdapter.capsMap.set(301, [connection.NetBearType.BEARER_VPN]);
      dualVpnAdapter.setProps(301, 'tun1', ['100.64.0.6']);

      const dualEvents: Array<ConnectNetworkSnapshot> = [];
      const dualMonitor: SystemNetworkMonitor = new SystemNetworkMonitor(dualVpnAdapter);
      dualMonitor.start((snapshot: ConnectNetworkSnapshot) => dualEvents.push(snapshot));
      dualVpnAdapter.defaultNetId = 0;
      dualVpnAdapter.allNets = [300, 301];
      dualVpnAdapter.created[0].fireLost(100);
      dualVpnAdapter.allNets = [301];
      dualVpnAdapter.vpnConnections[0].fireLost(300);
      dualVpnAdapter.defaultNetId = 100;
      await new Promise<void>((resolve: () => void) => {
        setTimeout(() => resolve(), 500);
      });
      expect(dualEvents[dualEvents.length - 1].fingerprint.includes('id:100')).assertTrue();
      dualMonitor.stop();

      // 默认 VPN 断开瞬时 getDefaultNetSync 尚未清空，迟到 fireProps 不得复活
      const staleDefVpnAdapter: FakeSystemNetworkAdapter = new FakeSystemNetworkAdapter();
      staleDefVpnAdapter.defaultNetId = 300;
      staleDefVpnAdapter.allNets = [300];
      staleDefVpnAdapter.capsMap.set(300, [connection.NetBearType.BEARER_VPN]);
      staleDefVpnAdapter.setProps(300, 'tun0', ['100.64.0.9']);

      const staleEvents: Array<ConnectNetworkSnapshot> = [];
      const staleMonitor: SystemNetworkMonitor = new SystemNetworkMonitor(staleDefVpnAdapter);
      staleMonitor.start((snapshot: ConnectNetworkSnapshot) => staleEvents.push(snapshot));
      staleDefVpnAdapter.allNets = [];
      staleDefVpnAdapter.vpnConnections[0].fireLost(300);
      expect(staleEvents.length).assertEqual(1);
      expect(staleEvents[0].available).assertFalse();
      staleDefVpnAdapter.vpnConnections[0].fireProps(300, 'tun0', ['100.64.0.99']);
      expect(staleEvents.length).assertEqual(1);
      staleMonitor.stop();
    });
  });
}
