import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { mkdtempSync, rmSync } from 'node:fs';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { after, before, describe, it } from 'node:test';

import { createChunkQueue, downloadChunk } from '../src/chunks.mjs';

const url = (i, s = 'S', extra = '&EnableTrickplay=false') => `/Videos/v1/hls1/main/${i}.mp4?PlaySessionId=${s}${extra}`;

describe('download chunks', () => {
    it('only recognises downloads', () => {
        assert.deepEqual(downloadChunk('GET', url(12)), { session: 'S', index: 12 });
        assert.deepEqual(downloadChunk('GET', url(-1)), { session: 'S', index: -1 });
        assert.equal(downloadChunk('GET', url(12, 'S', '')), null, 'watching');
        assert.equal(downloadChunk('GET', '/Videos/v1/main.m3u8?PlaySessionId=S&EnableTrickplay=false'), null);
        assert.equal(downloadChunk('HEAD', url(12)), null);
    });

    it('goes lowest first, forgets who left, and leaves nothing behind', async () => {
        const queue = createChunkQueue({ limit: 1 });
        const { signal } = new AbortController();
        const order = [];
        const first = await queue.enter('S', 5, signal);
        const leaving = new AbortController();
        const jobs = [9, 7, 8].map(i => queue.enter('S', i, i === 7 ? leaving.signal : signal).then(release => {
            if (release) { order.push(i); release(); }
        }));
        leaving.abort();
        first();
        await Promise.all(jobs);
        assert.deepEqual(order, [8, 9]);
        assert.equal(queue.size, 0);
    });

    describe('through the front door', () => {
        let jellyfin, service, base, dir;
        const seen = { active: 0, most: 0, failures: new Map() };
        before(async () => {
            jellyfin = createServer((req, res) => {
                const index = Number(/(-?\d+)\.mp4/.exec(req.url)?.[1]);
                seen.active += 1;
                seen.most = Math.max(seen.most, seen.active);
                res.on('close', () => { seen.active -= 1; });
                const left = seen.failures.get(index) ?? 0;
                if (left) {
                    seen.failures.set(index, left - 1);
                    res.writeHead(index === 40 ? 401 : 500).end('no');
                    return;
                }
                setTimeout(() => res.end(`chunk ${index}`), 30);
            });
            jellyfin.listen(0, '127.0.0.1');
            await once(jellyfin, 'listening');
            const probe = createServer().listen(0, '127.0.0.1');
            await once(probe, 'listening');
            const { port } = probe.address();
            probe.close();
            dir = mkdtempSync(join(tmpdir(), 'hf-chunks-'));
            service = spawn(process.execPath, ['src/server.mjs'], {
                cwd: join(import.meta.dirname, '..'),
                env: { PORT: port, HOST: '127.0.0.1', JELLYFIN_URL: `http://127.0.0.1:${jellyfin.address().port}`, JELLYFIN_API_KEY: 'k',
                    HOMEFIN_SECRET: Buffer.alloc(32, 1).toString('base64'), HOMEFIN_DB: join(dir, 'a.db'), PROXY_JELLYFIN: 'true' }
            });
            await once(service.stdout, 'data');
            base = `http://127.0.0.1:${port}`;
        });
        after(() => {
            service.kill();
            jellyfin.close();
            rmSync(dir, { recursive: true, force: true });
        });

        it('lets two chunks of a download through at a time', async () => {
            const answers = await Promise.all(Array.from({ length: 12 }, (_, i) => fetch(base + url(i)).then(r => r.text())));
            assert.deepEqual(answers, Array.from({ length: 12 }, (_, i) => `chunk ${i}`));
            assert.equal(seen.most, 2);
        });

        it('leaves watching alone', async () => {
            seen.most = 0;
            await Promise.all(Array.from({ length: 6 }, (_, i) => fetch(base + url(i, 'W', '')).then(r => r.text())));
            assert.ok(seen.most > 2);
        });

        it('asks again for a chunk Jellyfin dropped, but not one it refused', async () => {
            seen.failures.set(30, 2).set(40, 9);
            assert.equal(await (await fetch(base + url(30))).text(), 'chunk 30');
            assert.equal((await fetch(base + url(40))).status, 401);
        });
    });
});
