import fs from 'fs';
import crypto from 'crypto';

let channelsCache = null;
let secretKey = null;

function loadChannels() {
    if (channelsCache) return channelsCache;
    try {
        const raw = fs.readFileSync('/etc/nginx/conf.d/channels.json', 'utf8');
        channelsCache = JSON.parse(raw);
    } catch (e) {
        channelsCache = { endpoints: {}, order: [] };
    }
    return channelsCache;
}

function getSecret() {
    if (secretKey) return secretKey;
    try {
        secretKey = fs.readFileSync('/tmp/prism_hmac.key', 'utf8').trim();
    } catch (e) {
        secretKey = 'fallback-secret';
    }
    return secretKey;
}

function signURL(u) {
    return crypto.createHmac('sha256', getSecret()).update(u).digest('hex').slice(0, 24);
}

function rewriteURI(rawURI, tok, outID, baseURL) {
    if (!rawURI) return rawURI;
    if (/^https?:\/\//i.test(rawURI)) {
        if (rawURI.startsWith(baseURL)) {
            return `/${tok}/${outID}/${rawURI.slice(baseURL.length)}`;
        }
        const sig = signURL(rawURI);
        return `/${tok}/${outID}/_ext?u=${encodeURIComponent(rawURI)}&s=${sig}`;
    }
    // Keep clean relative URI for same-origin paths
    return rawURI;
}

function rewriteAttrURIs(line, tok, outID, baseURL) {
    if (line.indexOf('URI="') === -1) return line;
    return line.replace(/URI="([^"]+)"/g, (_, uri) => {
        return `URI="${rewriteURI(uri, tok, outID, baseURL)}"`;
    });
}

function filterMaster(body, profile, tok, outID, baseURL) {
    const lines = body.replace(/\r\n/g, '\n').split('\n');
    const isMaster = lines.some(l => l.trim().startsWith('#EXT-X-STREAM-INF:'));
    if (!isMaster || profile === 'auto') {
        return lines.filter(l => l.trim() !== '').map(l => {
            const t = l.trim();
            return t.startsWith('#') ? rewriteAttrURIs(t, tok, outID, baseURL) : rewriteURI(t, tok, outID, baseURL);
        }).join('\n') + '\n';
    }

    const headers = [];
    const mediaLines = [];
    const variants = [];

    for (let i = 0; i < lines.length; i++) {
        const t = lines[i].trim();
        if (!t) continue;
        if (t.startsWith('#EXT-X-STREAM-INF:')) {
            let uri = '';
            for (let j = i + 1; j < lines.length; j++) {
                const nt = lines[j].trim();
                if (!nt) continue;
                if (nt.startsWith('#')) break;
                uri = nt;
                i = j;
                break;
            }
            if (!uri) continue;
            const rm = t.match(/RESOLUTION=(\d+)x(\d+)/);
            const bm = t.match(/BANDWIDTH=(\d+)/);
            const am = t.match(/AUDIO="([^"]+)"/);
            variants.push({
                inf: t,
                uri,
                height: rm ? parseInt(rm[2], 10) : 0,
                bandwidth: bm ? parseInt(bm[1], 10) : 0,
                audioGroup: am ? am[1] : ''
            });
        } else if (t.startsWith('#EXT-X-MEDIA:')) {
            mediaLines.push(t);
        } else if (t.startsWith('#')) {
            headers.push(t);
        }
    }

    if (variants.length === 0) return body;

    variants.sort((a, b) => (a.height !== b.height ? a.height - b.height : a.bandwidth - b.bandwidth));
    let selected = variants[variants.length - 1];
    if (profile === '720p') {
        let best = null;
        for (let k = 0; k < variants.length; k++) {
            if (variants[k].height > 0 && variants[k].height <= 720) best = variants[k];
        }
        selected = best || variants[0];
    }

    const out = [];
    for (let k = 0; k < headers.length; k++) out.push(rewriteAttrURIs(headers[k], tok, outID, baseURL));
    for (let k = 0; k < mediaLines.length; k++) {
        const m = mediaLines[k];
        const gm = m.match(/GROUP-ID="([^"]+)"/);
        const tm = m.match(/TYPE=([A-Z-]+)/);
        if (tm && tm[1] === 'AUDIO' && selected.audioGroup && gm && gm[1] !== selected.audioGroup) {
            continue;
        }
        out.push(rewriteAttrURIs(m, tok, outID, baseURL));
    }
    out.push(selected.inf);
    out.push(rewriteURI(selected.uri, tok, outID, baseURL));
    return out.join('\n') + '\n';
}

async function master(r) {
    const data = loadChannels();
    const ep = data.endpoints[r.variables.out_id];
    if (!ep) { r.return(404); return; }

    const res = await r.subrequest(`/_upstream/${ep.src_id}/${ep.master_file}`);
    if (res.status < 200 || res.status >= 300) {
        r.return(502, 'upstream unavailable\n');
        return;
    }
    const filtered = filterMaster(res.responseText, ep.profile, r.variables.req_token, ep.out_id, ep.base_url);
    r.headersOut['Content-Type'] = 'application/vnd.apple.mpegurl';
    r.headersOut['X-Prism-Cache'] = res.headersOut['X-Prism-Cache'] || 'MISS';
    r.return(200, filtered);
}

async function media(r) {
    const data = loadChannels();
    const ep = data.endpoints[r.variables.out_id];
    if (!ep) { r.return(404); return; }

    const rel = r.variables.rel_path;
    const qs = r.variables.args ? `?${r.variables.args}` : '';
    const res = await r.subrequest(`/_upstream/${ep.src_id}/${rel}${qs}`);
    if (res.status < 200 || res.status >= 300) {
        r.return(502, 'upstream unavailable\n');
        return;
    }
    const tok = r.variables.req_token;
    const lines = res.responseText.replace(/\r\n/g, '\n').split('\n');
    const out = lines.filter(l => l.trim() !== '').map(l => {
        const t = l.trim();
        return t.startsWith('#') ? rewriteAttrURIs(t, tok, ep.out_id, ep.base_url) : rewriteURI(t, tok, ep.out_id, ep.base_url);
    }).join('\n') + '\n';
    r.headersOut['Content-Type'] = 'application/vnd.apple.mpegurl';
    r.headersOut['X-Prism-Cache'] = res.headersOut['X-Prism-Cache'] || 'MISS';
    r.return(200, out);
}

function segment(r) {
    const data = loadChannels();
    const ep = data.endpoints[r.variables.out_id];
    if (!ep) { r.return(404); return; }
    const qs = r.variables.args ? `?${r.variables.args}` : '';
    r.internalRedirect(`/_upstream/${ep.src_id}/${r.variables.rel_path}${qs}`);
}

async function externalProxy(r) {
    const rawU = r.args.u;
    const sig = r.args.s;
    if (!rawU || !sig) { r.return(400); return; }
    let target;
    try { target = decodeURIComponent(rawU); } catch (e) { r.return(400); return; }
    if (signURL(target) !== sig) { r.return(403); return; }

    try {
        const resp = await ngx.fetch(target, { headers: { 'User-Agent': 'Mozilla/5.0' } });
        if (!resp.ok) { r.return(502); return; }
        const buf = await resp.arrayBuffer();
        r.headersOut['Content-Type'] = resp.headers.get('Content-Type') || 'application/octet-stream';
        r.headersOut['Cache-Control'] = 'public, max-age=60';
        r.return(200, Buffer.from(buf));
    } catch (e) {
        r.return(502);
    }
}

function playlistM3U(r) {
    const data = loadChannels();
    const tok = r.variables.req_token;
    const host = r.headersIn.Host || '127.0.0.1:8080';
    const scheme = r.headersIn['X-Forwarded-Proto'] || 'http';
    const out = ['#EXTM3U'];
    for (let i = 0; i < data.order.length; i++) {
        const ep = data.endpoints[data.order[i]];
        out.push(`#EXTINF:-1 group-title="${ep.group}",${ep.name} (${ep.profile})`);
        out.push(`${scheme}://${host}/${tok}/${ep.out_id}/index.m3u8`);
    }
    r.headersOut['Content-Type'] = 'audio/x-mpegurl; charset=utf-8';
    r.headersOut['Cache-Control'] = 'no-store';
    r.return(200, out.join('\n') + '\n');
}

export default { master, media, segment, externalProxy, playlistM3U };
