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
import { http } from '@kit.NetworkKit';
import {
  ConnectEndpointCandidate,
  ConnectEndpointRole,
  ConnectErrorCategory,
  ConnectProbeResult
} from '../main/ets/model/ConnectModels';
import { HttpEndpointProber, HttpProbeRequestLike } from '../main/ets/network/HttpEndpointProber';
import { SimpleConnectCancelToken } from '../main/ets/ports/ConnectPorts';

class FakeNetError {
  code: number;

  constructor(code: number) {
    this.code = code;
  }
}

class FakeHttpRequest implements HttpProbeRequestLike {
  lastUrl: string = '';
  lastOptions?: http.HttpRequestOptions;
  destroyCount: number = 0;
  handler?: (url: string, options: http.HttpRequestOptions, request: FakeHttpRequest) => Promise<http.HttpResponse>;

  async request(url: string, options: http.HttpRequestOptions): Promise<http.HttpResponse> {
    this.lastUrl = url;
    this.lastOptions = options;
    if (this.handler !== undefined) {
      return this.handler(url, options, this);
    }
    return { responseCode: 200, header: {} } as http.HttpResponse;
  }

  destroy(): void {
    this.destroyCount += 1;
  }
}

export default function httpEndpointProberTest() {
  describe('httpEndpointProberUnitTest', () => {
    it('alignsDefaultStatusBoundsWithMaxRedirectsAndForwardsOptions', 0, async () => {
      const created: Array<FakeHttpRequest> = [];
      const prober302: HttpEndpointProber = new HttpEndpointProber(undefined, () => {
        const req: FakeHttpRequest = new FakeHttpRequest();
        req.handler = async (): Promise<http.HttpResponse> => {
          return { responseCode: 302, header: {} } as http.HttpResponse;
        };
        created.push(req);
        return req;
      });
      const res302: ConnectProbeResult<number> = await prober302.probe(
        'https://svc.example.com/', ConnectEndpointRole.Default, 1000, new SimpleConnectCancelToken());
      expect(res302.available).assertFalse();
      expect(created[0].lastOptions?.maxRedirects).assertEqual(0);
      expect(created[0].lastOptions?.maxLimit).assertEqual(64 * 1024);

      const authCreated: Array<FakeHttpRequest> = [];
      const proberAuth: HttpEndpointProber = new HttpEndpointProber({
        method: http.RequestMethod.GET,
        probePath: '/health',
        maxRedirects: 2,
        maxLimit: 8192,
        caPath: '/data/storage/ca.pem',
        isAvailable: (code: number): boolean => code === 200 || code === 401 || code === 403
      }, () => {
        const req: FakeHttpRequest = new FakeHttpRequest();
        req.handler = async (): Promise<http.HttpResponse> => {
          return { responseCode: 401, header: {} } as http.HttpResponse;
        };
        authCreated.push(req);
        return req;
      });
      const res401: ConnectProbeResult<number> = await proberAuth.probe(
        'https://svc.example.com/api/?foo=bar', ConnectEndpointRole.Optional, 1000, new SimpleConnectCancelToken());
      expect(res401.available).assertTrue();
      expect(res401.payload).assertEqual(401);
      expect(authCreated[0].lastUrl).assertEqual('https://svc.example.com/api/health');
      expect(authCreated[0].lastOptions?.maxRedirects).assertEqual(2);
      expect(authCreated[0].lastOptions?.maxLimit).assertEqual(8192);
      expect(authCreated[0].lastOptions?.caPath).assertEqual('/data/storage/ca.pem');
    });

    it('enforcesWallClockTimeoutAndImmediateCancel', 0, async () => {
      let timeoutReq: FakeHttpRequest | undefined;
      const timeoutProber: HttpEndpointProber = new HttpEndpointProber(undefined, () => {
        const req: FakeHttpRequest = new FakeHttpRequest();
        req.handler = async (): Promise<http.HttpResponse> => {
          await new Promise<void>((resolve: () => void) => {
            setTimeout(() => resolve(), 500);
          });
          return { responseCode: 200, header: {} } as http.HttpResponse;
        };
        timeoutReq = req;
        return req;
      });
      const startedAt: number = Date.now();
      const timedOutResult: ConnectProbeResult<number> = await timeoutProber.probe(
        'https://svc.example.com/', ConnectEndpointRole.Default, 200, new SimpleConnectCancelToken());
      const elapsedMs: number = Date.now() - startedAt;
      expect(timedOutResult.available).assertFalse();
      expect(timedOutResult.error?.message.includes('超时') ?? false).assertTrue();
      expect((timeoutReq?.destroyCount ?? 0) > 0).assertTrue();
      expect(elapsedMs >= 190 && elapsedMs < 400).assertTrue();

      const cancelToken: SimpleConnectCancelToken = new SimpleConnectCancelToken();
      let cancelReq: FakeHttpRequest | undefined;
      const cancelProber: HttpEndpointProber = new HttpEndpointProber(undefined, () => {
        const req: FakeHttpRequest = new FakeHttpRequest();
        req.handler = async (): Promise<http.HttpResponse> => {
          await new Promise<void>((resolve: () => void) => {
            setTimeout(() => resolve(), 300);
          });
          return { responseCode: 200, header: {} } as http.HttpResponse;
        };
        cancelReq = req;
        return req;
      });
      const probePromise: Promise<ConnectProbeResult<number>> = cancelProber.probe(
        'https://svc.example.com/', ConnectEndpointRole.Default, 1000, cancelToken);
      cancelToken.cancel();
      const cancelResult: ConnectProbeResult<number> = await probePromise;
      expect(cancelResult.available).assertFalse();
      expect(cancelResult.error?.message.includes('取消') ?? false).assertTrue();
      expect(cancelResult.errorCategory).assertEqual(ConnectErrorCategory.Cancelled);
      expect((cancelReq?.destroyCount ?? 0) > 0).assertTrue();
    });

    it('appliesCandidateOverridesAndClassifiesProbeErrors', 0, async () => {
      const captured: Array<FakeHttpRequest> = [];
      let nextCode: number = 401;
      let nextThrowCode: number | undefined;
      const prober: HttpEndpointProber = new HttpEndpointProber({
        headers: { 'Accept': 'application/json', 'X-Shared': 'base' }
      }, () => {
        const req: FakeHttpRequest = new FakeHttpRequest();
        req.handler = async (): Promise<http.HttpResponse> => {
          if (nextThrowCode !== undefined) {
            const err: Record<string, Object> = { 'code': nextThrowCode, 'message': `net ${nextThrowCode}` };
            throw err as Object as Error;
          }
          return { responseCode: nextCode, header: {} } as http.HttpResponse;
        };
        captured.push(req);
        return req;
      });
      const candidate: ConnectEndpointCandidate = new ConnectEndpointCandidate(
        'https://docker.example.com/',
        ConnectEndpointRole.Candidate,
        0,
        'cf-tunnel',
        1000,
        '/healthz',
        { 'CF-Access-Client-Id': 'id-1', 'X-Shared': 'override' },
        '/data/ca.pem',
        2
      );
      const authRes: ConnectProbeResult<number> = await prober.probe(
        candidate.url, candidate.role, 1000, new SimpleConnectCancelToken(), candidate);
      expect(authRes.available).assertFalse();
      expect(authRes.candidateId).assertEqual('cf-tunnel');
      expect(authRes.errorCategory).assertEqual(ConnectErrorCategory.AuthFailed);
      expect(captured[0].lastUrl).assertEqual('https://docker.example.com/healthz');
      expect(captured[0].lastOptions?.caPath).assertEqual('/data/ca.pem');
      expect(captured[0].lastOptions?.maxRedirects).assertEqual(2);
      const sentHeaders: Record<string, string> = captured[0].lastOptions?.header as Record<string, string>;
      expect(sentHeaders['CF-Access-Client-Id']).assertEqual('id-1');
      expect(sentHeaders['X-Shared']).assertEqual('override');
      expect(sentHeaders['Accept']).assertEqual('application/json');

      nextCode = 502;
      const gatewayRes: ConnectProbeResult<number> = await prober.probe(
        candidate.url, candidate.role, 1000, new SimpleConnectCancelToken(), candidate);
      expect(gatewayRes.errorCategory).assertEqual(ConnectErrorCategory.ServerUnavailable);

      nextThrowCode = 2300007;
      const unreachableRes: ConnectProbeResult<number> = await prober.probe(
        candidate.url, candidate.role, 1000, new SimpleConnectCancelToken(), candidate);
      expect(unreachableRes.errorCategory).assertEqual(ConnectErrorCategory.NetworkUnreachable);

      nextThrowCode = 2300060;
      const tlsRes: ConnectProbeResult<number> = await prober.probe(
        candidate.url, candidate.role, 1000, new SimpleConnectCancelToken(), candidate);
      expect(tlsRes.errorCategory).assertEqual(ConnectErrorCategory.TlsError);
      expect(tlsRes.isFastFail()).assertTrue();

      // 其余状态码、错误码与 null 异常安全分类
      expect(HttpEndpointProber.classifyStatusCode(403)).assertEqual(ConnectErrorCategory.AuthFailed);
      expect(HttpEndpointProber.classifyStatusCode(407)).assertEqual(ConnectErrorCategory.AuthFailed);
      expect(HttpEndpointProber.classifyStatusCode(503)).assertEqual(ConnectErrorCategory.ServerUnavailable);
      expect(HttpEndpointProber.classifyStatusCode(504)).assertEqual(ConnectErrorCategory.ServerUnavailable);
      expect(HttpEndpointProber.classifyStatusCode(302)).assertEqual(ConnectErrorCategory.RedirectBlocked);
      expect(HttpEndpointProber.classifyError(new FakeNetError(2300006) as Object))
        .assertEqual(ConnectErrorCategory.NetworkUnreachable);
      expect(HttpEndpointProber.classifyError(new FakeNetError(2300028) as Object))
        .assertEqual(ConnectErrorCategory.Timeout);
      expect(HttpEndpointProber.classifyError(new FakeNetError(2300035) as Object))
        .assertEqual(ConnectErrorCategory.TlsError);
      expect(HttpEndpointProber.classifyError(new FakeNetError(2300047) as Object))
        .assertEqual(ConnectErrorCategory.RedirectBlocked);
      expect(HttpEndpointProber.classifyError(null))
        .assertEqual(ConnectErrorCategory.Unknown);

      // caPath: '' 显式清除全局私有 CA；请求头按小写键名去重合并
      const clearCaCaptured: Array<FakeHttpRequest> = [];
      const clearCaProber: HttpEndpointProber = new HttpEndpointProber({
        caPath: '/data/lan-ca.pem',
        headers: { 'authorization': 'Basic old', 'Accept': '*/*' }
      }, () => {
        const req: FakeHttpRequest = new FakeHttpRequest();
        clearCaCaptured.push(req);
        return req;
      });
      const publicCandidate: ConnectEndpointCandidate = ConnectEndpointCandidate.create('https://pub.example.com/', {
        caPath: '',
        headers: { 'Authorization': 'Bearer new' }
      });
      await clearCaProber.probe(publicCandidate.url, publicCandidate.role, 1000,
        new SimpleConnectCancelToken(), publicCandidate);
      expect(clearCaCaptured[0].lastOptions?.caPath).assertEqual(undefined);
      const mergedHeaders: Record<string, string> = clearCaCaptured[0].lastOptions?.header as Record<string, string>;
      expect(mergedHeaders['Authorization']).assertEqual('Bearer new');
      expect(mergedHeaders['authorization']).assertEqual(undefined);
      expect(mergedHeaders['Accept']).assertEqual('*/*');
    });
  });
}
