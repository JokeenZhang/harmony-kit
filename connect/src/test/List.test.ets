import connectCoordinatorTest from './ConnectCoordinator.test';
import connectStrategiesTest from './ConnectStrategies.test';
import endpointUrlRebaserTest from './EndpointUrlRebaser.test';
import httpEndpointProberTest from './HttpEndpointProber.test';
import systemNetworkMonitorTest from './SystemNetworkMonitor.test';

export default function testsuite() {
  connectCoordinatorTest();
  connectStrategiesTest();
  endpointUrlRebaserTest();
  systemNetworkMonitorTest();
  httpEndpointProberTest();
}
