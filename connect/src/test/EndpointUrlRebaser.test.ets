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
import { EndpointUrlRebaser } from '../../Index';

export default function endpointUrlRebaserTest() {
  describe('endpointUrlRebaserUnitTest', () => {
    it('rebasesCrossOriginUrlsAndPreservesQueryAndFragment', 0, () => {
      const roots: Array<string> = [
        'https://immich.example.com/api/',
        'http://192.168.1.20:2283/api/'
      ];
      const rebased: string = EndpointUrlRebaser.rebase(
        'https://immich.example.com/api/assets?page=2&size=50#top',
        roots,
        'http://192.168.1.20:2283/api/'
      );
      expect(rebased).assertEqual('http://192.168.1.20:2283/api/assets?page=2&size=50#top');

      // 默认端口 443 / 80 归一化后仍能匹配
      const portNormalized: string = EndpointUrlRebaser.rebase(
        'https://immich.example.com:443/api/albums?shared=true',
        roots,
        'http://192.168.1.20:2283/api/'
      );
      expect(portNormalized).assertEqual('http://192.168.1.20:2283/api/albums?shared=true');

      // 陌生第三方 Origin 严禁重写
      const foreign: string = 'https://evil.example.com/api/assets?token=secret';
      expect(EndpointUrlRebaser.rebase(foreign, roots, 'http://192.168.1.20:2283/api/')).assertEqual(foreign);
    });

    it('normalizesPercentEncodingAndMatchesLongestNestedPrefix', 0, () => {
      const roots: Array<string> = [
        'https://nas.local/',
        'https://nas.local/immich/'
      ];
      // 同源嵌套前缀：优先匹配更长的 /immich/ 而非 /
      const nestedRebased: string = EndpointUrlRebaser.rebase(
        'https://nas.local/immich/api/ping',
        roots,
        'https://nas.local/'
      );
      expect(nestedRebased).assertEqual('https://nas.local/api/ping');

      // 百分号编码大小写不敏感匹配
      const encodedRoots: Array<string> = [
        'https://dav.example.com/%E7%BD%91%E7%9B%98/'
      ];
      const encodedRebased: string = EndpointUrlRebaser.rebase(
        'https://dav.example.com/%e7%bd%91%e7%9b%98/docs/a.txt',
        encodedRoots,
        'http://192.168.1.10:6065/dav/'
      );
      expect(encodedRebased).assertEqual('http://192.168.1.10:6065/dav/docs/a.txt');

      // targetRoot 为 allowedRoot 的更深子路径且目标 URL 已在 targetRoot 下时，不二次拼接前缀
      expect(EndpointUrlRebaser.rebase('https://nas.local/dav/docs/a.txt', ['https://nas.local/'],
        'https://nas.local/dav/')).assertEqual('https://nas.local/dav/docs/a.txt');

      // 无尾斜杠根路径不误匹配兄弟前缀（/dav 不匹配 /dav_other）
      expect(EndpointUrlRebaser.rebase('https://nas.local/dav_other/a.txt', ['https://nas.local/dav'],
        'http://192.168.1.10:6065/dav/')).assertEqual('https://nas.local/dav_other/a.txt');

      // allowedRoots 含空白/非法条目时安全跳过且继续匹配后续有效根
      expect(EndpointUrlRebaser.rebase('https://nas.local/dav/a.txt',
        ['', 'not-a-valid-url', '  https://nas.local/dav/  '],
        'http://192.168.1.10:6065/dav/')).assertEqual('http://192.168.1.10:6065/dav/a.txt');
    });
  });
}
