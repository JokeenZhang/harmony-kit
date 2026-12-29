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

import { http } from '@kit.NetworkKit';
import {
  ConnectEndpointCandidate,
  ConnectEndpointRole,
  ConnectErrorCategory,
  ConnectProbeResult
} from '../model/ConnectModels';
import { ConnectEndpointProber, ConnectProbeCancelToken } from '../ports/ConnectPorts';

const DEFAULT_MAX_LIMIT_BYTES: number = 64 * 1024;

/** 内部 HTTP 请求接口，供单元测试注入可控假请求，不从 HAR Index 导出。 */
export interface HttpProbeRequestLike {
  request(url: string, options: http.HttpRequestOptions): Promise<http.HttpResponse>;
  destroy(): void;
}

export interface HttpEndpointProberOptions {
  method?: http.RequestMethod;
  probePath?: string;
  headers?: Record<string, string>;
  maxRedirects?: number;
  expectedStatusMin?: number;
  expectedStatusMax?: number;
  maxLimit?: number;
  caPath?: string;
  isAvailable?: (statusCode: number, headers: Object) => boolean;
}

/**
 * 通用 HTTP 端点可达性探测器：供任意 HarmonyOS 应用直接复用 connect 模块。
 * 支持端点级覆盖（probePath / headers / maxRedirects / caPath）与错误分类。
 */
export class HttpEndpointProber implements ConnectEndpointProber<number> {
  private readonly method: http.RequestMethod;
  private readonly probePath: string;
  private readonly headers: Record<string, string>;
  private readonly maxRedirects: number;
  private readonly expectedStatusMin: number;
  private readonly expectedStatusMax?: number;
  private readonly maxLimit: number;
  private readonly caPath?: string;
  private readonly isAvailable?: (statusCode: number, headers: Object) => boolean;
  private readonly requestFactory: () => HttpProbeRequestLike;

  constructor(
    options?: HttpEndpointProberOptions,
    requestFactory: () => HttpProbeRequestLike = (): HttpProbeRequestLike => http.createHttp()
  ) {
    this.method = options?.method ?? http.RequestMethod.HEAD;
    this.probePath = options?.probePath ?? '';
    this.headers = options?.headers !== undefined ? HttpEndpointProber.mergeHeaders(options.headers) : {};
    this.maxRedirects = Math.max(0, options?.maxRedirects ?? 0);
    this.expectedStatusMin = options?.expectedStatusMin ?? 200;
    this.expectedStatusMax = options?.expectedStatusMax;
    this.maxLimit = Math.max(1024, options?.maxLimit ?? DEFAULT_MAX_LIMIT_BYTES);
    this.caPath = options?.caPath;
    this.isAvailable = options?.isAvailable;
    this.requestFactory = requestFactory;
  }

  async probe(
    endpoint: string,
    role: ConnectEndpointRole,
    timeoutMs: number,
    cancelToken: ConnectProbeCancelToken,
    candidate?: ConnectEndpointCandidate
  ): Promise<ConnectProbeResult<number>> {
    const startedAt: number = Date.now();
    const effectiveTimeoutMs: number = Math.max(200, timeoutMs);
    const candidateId: string = candidate !== undefined ? candidate.id : endpoint;
    if (cancelToken.isCancelled()) {
      return new ConnectProbeResult<number>(
        endpoint,
        role,
        false,
        0,
        undefined,
        new Error('探测已取消'),
        ConnectErrorCategory.Cancelled,
        candidateId
      );
    }
    const effectiveProbePath: string = candidate?.probePath !== undefined ? candidate.probePath : this.probePath;
    const effectiveMaxRedirects: number = candidate?.maxRedirects !== undefined ?
      Math.max(0, candidate.maxRedirects) : this.maxRedirects;
    // maxRedirects 为 0 时 Network Kit 会将 301/302 转为错误码 2300047，默认状态上界收敛到 299 避免自相矛盾。
    const effectiveStatusMax: number = this.expectedStatusMax !== undefined ?
      this.expectedStatusMax : (effectiveMaxRedirects === 0 ? 299 : 399);
    // 候选级传入 caPath: '' 时显式清除全局私有 CA 并回退系统信任库。
    const effectiveCaPath: string | undefined =
      candidate?.caPath !== undefined ?
        (candidate.caPath.length > 0 ? candidate.caPath : undefined) :
        this.caPath;
    const effectiveHeaders: Record<string, string> =
      HttpEndpointProber.mergeHeaders(this.headers, candidate?.headers);
    const targetUrl: string = HttpEndpointProber.joinProbeUrl(endpoint, effectiveProbePath);

    const request: HttpProbeRequestLike = this.requestFactory();
    let timedOut: boolean = false;
    let timeoutTimer: number | undefined;
    let resolveAbort: (() => void) | undefined;
    const abortPromise: Promise<http.HttpResponse | undefined> = new Promise<http.HttpResponse | undefined>(
      (resolve: (value: http.HttpResponse | undefined) => void) => {
        resolveAbort = (): void => resolve(undefined);
      }
    );
    const unsubscribeCancel: () => void = cancelToken.onCancel(() => {
      try {
        request.destroy();
      } catch (_error) {
        // 取消探测时忽略重复销毁异常。
      }
      resolveAbort?.();
    });
    timeoutTimer = setTimeout(() => {
      timedOut = true;
      timeoutTimer = undefined;
      try {
        request.destroy();
      } catch (_error) {
        // 超时中止探测时忽略重复销毁异常。
      }
      resolveAbort?.();
    }, effectiveTimeoutMs);
    const options: http.HttpRequestOptions = {
      method: this.method,
      header: effectiveHeaders,
      expectDataType: http.HttpDataType.STRING,
      usingCache: false,
      maxRedirects: effectiveMaxRedirects,
      maxLimit: this.maxLimit,
      connectTimeout: effectiveTimeoutMs,
      readTimeout: effectiveTimeoutMs
    };
    if (effectiveCaPath !== undefined && effectiveCaPath.length > 0) {
      options.caPath = effectiveCaPath;
    }
    try {
      const requestPromise: Promise<http.HttpResponse> = request.request(targetUrl, options);
      // 防止底层异步请求被 race 淘汰后产生未捕获 rejection。
      requestPromise.catch(() => {});
      const response: http.HttpResponse | undefined = await Promise.race([requestPromise, abortPromise]);
      const latencyMs: number = Math.max(0, Date.now() - startedAt);
      if (timedOut) {
        return new ConnectProbeResult<number>(
          endpoint,
          role,
          false,
          latencyMs,
          undefined,
          new Error(`探测超时（${effectiveTimeoutMs} ms）`),
          ConnectErrorCategory.Timeout,
          candidateId
        );
      }
      if (cancelToken.isCancelled() || response === undefined) {
        return new ConnectProbeResult<number>(
          endpoint,
          role,
          false,
          latencyMs,
          undefined,
          new Error('探测已取消'),
          ConnectErrorCategory.Cancelled,
          candidateId
        );
      }
      const code: number = response.responseCode;
      const available: boolean = this.isAvailable !== undefined ?
        this.isAvailable(code, response.header) :
        (code >= this.expectedStatusMin && code <= effectiveStatusMax);
      return new ConnectProbeResult<number>(
        endpoint,
        role,
        available,
        latencyMs,
        code,
        available ? undefined : new Error(`端点响应状态码异常：HTTP ${code}`),
        available ? ConnectErrorCategory.None : HttpEndpointProber.classifyStatusCode(code),
        candidateId
      );
    } catch (error) {
      const latencyMs: number = Math.max(0, Date.now() - startedAt);
      if (timedOut) {
        return new ConnectProbeResult<number>(
          endpoint,
          role,
          false,
          latencyMs,
          undefined,
          new Error(`探测超时（${effectiveTimeoutMs} ms）`),
          ConnectErrorCategory.Timeout,
          candidateId
        );
      }
      if (cancelToken.isCancelled()) {
        return new ConnectProbeResult<number>(
          endpoint,
          role,
          false,
          latencyMs,
          undefined,
          new Error('探测已取消'),
          ConnectErrorCategory.Cancelled,
          candidateId
        );
      }
      const err: Error = error instanceof Error ? error : new Error(JSON.stringify(error));
      const category: ConnectErrorCategory = HttpEndpointProber.classifyError(error as Object);
      return new ConnectProbeResult<number>(
        endpoint,
        role,
        false,
        latencyMs,
        undefined,
        err,
        category,
        candidateId
      );
    } finally {
      if (timeoutTimer !== undefined) {
        clearTimeout(timeoutTimer);
      }
      unsubscribeCancel();
      try {
        request.destroy();
      } catch (_error) {
        // 忽略清理异常。
      }
    }
  }

  static joinProbeUrl(endpoint: string, probePath: string): string {
    const trimmedPath: string = probePath.trim();
    if (trimmedPath.length === 0) {
      return endpoint;
    }
    const queryIndex: number = endpoint.indexOf('?');
    const hashIndex: number = endpoint.indexOf('#');
    let suffixIndex: number = -1;
    if (queryIndex >= 0 && hashIndex >= 0) {
      suffixIndex = Math.min(queryIndex, hashIndex);
    } else {
      suffixIndex = queryIndex >= 0 ? queryIndex : hashIndex;
    }
    const base: string = suffixIndex < 0 ? endpoint : endpoint.substring(0, suffixIndex);
    const normalizedBase: string = base.endsWith('/') ? base.substring(0, base.length - 1) : base;
    const normalizedPath: string = trimmedPath.startsWith('/') ? trimmedPath : `/${trimmedPath}`;
    return `${normalizedBase}${normalizedPath}`;
  }

  static classifyStatusCode(code: number): ConnectErrorCategory {
    if (code === 401 || code === 403 || code === 407) {
      return ConnectErrorCategory.AuthFailed;
    }
    if (code === 502 || code === 503 || code === 504) {
      return ConnectErrorCategory.ServerUnavailable;
    }
    if (code >= 300 && code <= 399) {
      return ConnectErrorCategory.RedirectBlocked;
    }
    return ConnectErrorCategory.HttpStatus;
  }

  static classifyError(error: Object | null | undefined): ConnectErrorCategory {
    if (error === null || error === undefined || typeof error !== 'object') {
      return ConnectErrorCategory.Unknown;
    }
    const code: Object | undefined = (error as Record<string, Object>)['code'];
    if (typeof code === 'number') {
      if (code === 2300006 || code === 2300007) {
        return ConnectErrorCategory.NetworkUnreachable;
      }
      if (code === 2300028) {
        return ConnectErrorCategory.Timeout;
      }
      if (code === 2300047) {
        return ConnectErrorCategory.RedirectBlocked;
      }
      if (code === 2300035 || code === 2300060) {
        return ConnectErrorCategory.TlsError;
      }
    }
    return ConnectErrorCategory.Unknown;
  }

  private static mergeHeaders(
    baseHeaders: Record<string, string>,
    overrideHeaders?: Record<string, string>
  ): Record<string, string> {
    const result: Record<string, string> = {};
    const overrideLowerKeys: Set<string> = new Set<string>();
    if (overrideHeaders !== undefined) {
      const overrideKeys: Array<string> = Object.keys(overrideHeaders);
      for (let index: number = 0; index < overrideKeys.length; index++) {
        overrideLowerKeys.add(overrideKeys[index].toLowerCase());
      }
    }
    const baseKeys: Array<string> = Object.keys(baseHeaders);
    for (let index: number = 0; index < baseKeys.length; index++) {
      const key: string = baseKeys[index];
      if (!overrideLowerKeys.has(key.toLowerCase())) {
        result[key] = baseHeaders[key];
      }
    }
    if (overrideHeaders !== undefined) {
      const overrideKeys: Array<string> = Object.keys(overrideHeaders);
      for (let index: number = 0; index < overrideKeys.length; index++) {
        const key: string = overrideKeys[index];
        result[key] = overrideHeaders[key];
      }
    }
    return result;
  }
}
