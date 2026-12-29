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

const DOMAIN: number = 0x0000;
const TAG: string = 'EndpointUrlRebaser';

class ParsedEndpointUrl {
  readonly origin: string;
  readonly path: string;
  readonly suffix: string;

  constructor(origin: string, path: string, suffix: string) {
    this.origin = origin;
    this.path = path;
    this.suffix = suffix;
  }
}

class RootMatchEntry {
  readonly root: string;
  readonly normalizedPathLength: number;

  constructor(root: string, normalizedPathLength: number) {
    this.root = root;
    this.normalizedPathLength = normalizedPathLength;
  }
}

/**
 * 通用多端点 URL 重写工具（无业务协议依赖）：
 * 1. 上层业务与缓存始终持有规范根（canonicalRoot）URL，发送请求前再安全重映射至活跃根（activeRoot）；
 * 2. 统一归一化协议/主机大小写、http:80 / https:443 默认端口及路径百分号编码大小写；
 * 3. 同源嵌套前缀（如 /immich/ 与 /）按最长前缀优先匹配；调用方应避免将同一服务的父子目录配为双根；
 * 4. 陌生第三方 Origin 保持原样不重写，避免凭据误发。
 */
export class EndpointUrlRebaser {
  static normalizeOrigin(origin: string): string {
    const schemeEnd: number = origin.indexOf('://');
    if (schemeEnd <= 0) {
      return origin.toLowerCase();
    }
    const scheme: string = origin.substring(0, schemeEnd).toLowerCase();
    let authority: string = origin.substring(schemeEnd + 3).toLowerCase();
    if (scheme === 'http' && authority.endsWith(':80')) {
      authority = authority.substring(0, authority.length - 3);
    } else if (scheme === 'https' && authority.endsWith(':443')) {
      authority = authority.substring(0, authority.length - 4);
    }
    return `${scheme}://${authority}`;
  }

  static normalizePercentEncoding(path: string): string {
    return path.replace(/%[0-9a-fA-F]{2}/g, (match: string): string => match.toUpperCase());
  }

  static isSameOrigin(candidateUrl: string, baseUrl: string): boolean {
    try {
      const candidate: ParsedEndpointUrl = EndpointUrlRebaser.parse(candidateUrl);
      const base: ParsedEndpointUrl = EndpointUrlRebaser.parse(baseUrl);
      return EndpointUrlRebaser.normalizeOrigin(candidate.origin) ===
        EndpointUrlRebaser.normalizeOrigin(base.origin);
    } catch (_error) {
      return false;
    }
  }

  /**
   * 提取 targetUrl 相对于 rootUrl 的相对路径（不含前导斜杠）。
   * 若不同源或不在 rootUrl 路径前缀下则返回 undefined。
   */
  static relativePathFromRoot(
    targetUrl: string,
    rootUrl: string,
    preserveSuffix: boolean = true
  ): string | undefined {
    if (targetUrl.length === 0 || rootUrl.length === 0) {
      return undefined;
    }
    try {
      const target: ParsedEndpointUrl = EndpointUrlRebaser.parse(targetUrl);
      const root: ParsedEndpointUrl = EndpointUrlRebaser.parse(rootUrl);
      if (EndpointUrlRebaser.normalizeOrigin(target.origin) !== EndpointUrlRebaser.normalizeOrigin(root.origin)) {
        return undefined;
      }
      const normalizedTargetPath: string = EndpointUrlRebaser.normalizePercentEncoding(target.path);
      const rawRootPath: string = EndpointUrlRebaser.normalizePercentEncoding(root.path);
      const rootPath: string = rawRootPath.endsWith('/') ? rawRootPath : `${rawRootPath}/`;
      const suffix: string = preserveSuffix ? target.suffix : '';
      if (normalizedTargetPath === rootPath || `${normalizedTargetPath}/` === rootPath) {
        return suffix;
      }
      if (normalizedTargetPath.startsWith(rootPath)) {
        return `${target.path.substring(rootPath.length)}${suffix}`;
      }
      return undefined;
    } catch (_error) {
      return undefined;
    }
  }

  /**
   * 仅当 targetUrl 属于 allowedRoots 中任一根地址时，按最长前缀优先将其重映射至 targetRoot；
   * 未知第三方来源保持原样返回。
   */
  static rebase(
    targetUrl: string,
    allowedRoots: Array<string>,
    targetRoot: string,
    preserveSuffix: boolean = true
  ): string {
    if (targetUrl.length === 0 || targetRoot.length === 0 || allowedRoots.length === 0) {
      return targetUrl;
    }
    const entries: Array<RootMatchEntry> = [];
    const seen: Set<string> = new Set<string>();
    for (let index: number = 0; index < allowedRoots.length; index++) {
      const root: string = allowedRoots[index].trim();
      if (root.length === 0 || seen.has(root)) {
        continue;
      }
      seen.add(root);
      try {
        const parsedRoot: ParsedEndpointUrl = EndpointUrlRebaser.parse(root);
        const normalizedPath: string = EndpointUrlRebaser.normalizePercentEncoding(parsedRoot.path);
        const rootPath: string = normalizedPath.endsWith('/') ? normalizedPath : `${normalizedPath}/`;
        entries.push(new RootMatchEntry(root, rootPath.length));
      } catch (_error) {
        // 跳过非法根地址（不输出原始 URL 以防凭据或查询参数泄露）。
        hilog.warn(DOMAIN, TAG, 'skipping invalid allowed root entry at index %{public}d', index);
      }
    }
    // 最长前缀优先，避免同源嵌套前缀（如 /immich/ 与 /）误匹配。
    entries.sort((left: RootMatchEntry, right: RootMatchEntry): number =>
      right.normalizedPathLength - left.normalizedPathLength);
    let normalizedTargetRoot: string = '';
    let targetRootPathLength: number = 0;
    try {
      const parsedTarget: ParsedEndpointUrl = EndpointUrlRebaser.parse(targetRoot.trim());
      const normalizedTargetPath: string = EndpointUrlRebaser.normalizePercentEncoding(parsedTarget.path);
      const basePath: string = parsedTarget.path.endsWith('/') ? parsedTarget.path : `${parsedTarget.path}/`;
      normalizedTargetRoot = `${parsedTarget.origin}${basePath}`;
      targetRootPathLength = (normalizedTargetPath.endsWith('/') ?
        normalizedTargetPath : `${normalizedTargetPath}/`).length;
    } catch (_error) {
      return targetUrl;
    }
    for (let index: number = 0; index < entries.length; index++) {
      const entry: RootMatchEntry = entries[index];
      const relative: string | undefined =
        EndpointUrlRebaser.relativePathFromRoot(targetUrl, entry.root, preserveSuffix);
      if (relative !== undefined) {
        // 若 targetRoot 是所命中 allowedRoot 的更深子路径且 URL 已处于 targetRoot 下，避免二次拼接前缀。
        if (targetRootPathLength > entry.normalizedPathLength &&
          EndpointUrlRebaser.relativePathFromRoot(targetUrl, normalizedTargetRoot, preserveSuffix) !== undefined) {
          return targetUrl;
        }
        return `${normalizedTargetRoot}${relative}`;
      }
    }
    return targetUrl;
  }

  private static parse(value: string): ParsedEndpointUrl {
    const schemeEnd: number = value.indexOf('://');
    if (schemeEnd <= 0) {
      throw new Error('URL 格式不正确');
    }
    const suffixIndex: number = EndpointUrlRebaser.firstSuffixIndex(value);
    const clean: string = suffixIndex < 0 ? value : value.substring(0, suffixIndex);
    const suffix: string = suffixIndex < 0 ? '' : value.substring(suffixIndex);
    const authorityStart: number = schemeEnd + 3;
    const pathStart: number = clean.indexOf('/', authorityStart);
    const authority: string = pathStart < 0 ? clean.substring(authorityStart) :
      clean.substring(authorityStart, pathStart);
    if (authority.length === 0 || authority.includes(' ') || authority.startsWith(':')) {
      throw new Error('URL 缺少有效主机名');
    }
    const origin: string = pathStart < 0 ? clean : clean.substring(0, pathStart);
    const path: string = pathStart < 0 ? '/' : clean.substring(pathStart);
    return new ParsedEndpointUrl(origin, path.length === 0 ? '/' : path, suffix);
  }

  private static firstSuffixIndex(value: string): number {
    const queryIndex: number = value.indexOf('?');
    const fragmentIndex: number = value.indexOf('#');
    if (queryIndex < 0) {
      return fragmentIndex;
    }
    if (fragmentIndex < 0) {
      return queryIndex;
    }
    return Math.min(queryIndex, fragmentIndex);
  }
}
