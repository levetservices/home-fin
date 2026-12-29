// Orderly delivery of converted downloads.
//
// An app downloading a converted film asks for many HLS chunks at once. Jellyfin converts in order,
// and a request too far ahead makes it restart the conversion there; every chunk still being waited
// for then fails, and Apple's downloader gives the whole download up. So for downloads, only a few
// chunks at a time go through to Jellyfin, lowest first, and one that fails is asked for again.

const CHUNK = /^\/videos\/[^/]+\/hls1\/[^/]+\/(-?\d+)\.\w+$/i;

/** `{ session, index }` for a download's chunk; null for anything else (watching is left alone). */
export function downloadChunk(method, rawUrl) {
    if (method !== 'GET') return null;
    const url = new URL(rawUrl, 'http://localhost');
    const match = CHUNK.exec(url.pathname);
    if (!match) return null;
    const query = new Map([...url.searchParams].map(([k, v]) => [k.toLowerCase(), v]));
    // The Home Fin app's downloads turn trickplay off; its player and other apps don't.
    if (query.get('enabletrickplay') !== 'false' || !query.get('playsessionid')) return null;
    return { session: query.get('playsessionid'), index: Number(match[1]) };
}

/** At most `limit` holders per session; the rest wait, lowest index first. */
export function createChunkQueue({ limit = 2 } = {}) {
    const sessions = new Map();
    const next = (id) => {
        const s = sessions.get(id);
        while (s.active < limit && s.waiting.length) {
            s.waiting.sort((a, b) => a.index - b.index);
            s.active += 1;
            s.waiting.shift().start();
        }
        if (!s.active && !s.waiting.length) sessions.delete(id);
    };
    return {
        /** Resolves to a release function when it's this chunk's turn, or null if `signal` aborts first. */
        enter(id, index, signal) {
            if (signal.aborted) return Promise.resolve(null);
            if (!sessions.has(id)) sessions.set(id, { active: 0, waiting: [] });
            const s = sessions.get(id);
            return new Promise((resolve) => {
                const entry = {
                    index,
                    start() {
                        signal.removeEventListener('abort', giveUp);
                        let released = false;
                        resolve(() => {
                            if (released) return;
                            released = true;
                            s.active -= 1;
                            next(id);
                        });
                    }
                };
                function giveUp() {
                    s.waiting.splice(s.waiting.indexOf(entry), 1);
                    resolve(null);
                    next(id);
                }
                signal.addEventListener('abort', giveUp, { once: true });
                s.waiting.push(entry);
                next(id);
            });
        },
        get size() { return sessions.size; }
    };
}
