import { WebSocket } from 'ws';
import { createStreamingProvider, readConfig } from './realtime.mjs';

// Gemini 3.5 Transcribe Live continuous provider. Unlike gemini-live.mjs this
// model rejects the AUDIO response modality (close 1007): it takes TEXT and
// reports the current utterance cumulatively in interimInputTranscription and
// the finished one in inputTranscription.
// No keys, URLs, audio, transcripts or vendor errors enter logs.
const endpoint = 'wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent';

export class TranscribeProviderError extends Error {
    constructor(code) { super(code); this.name = 'TranscribeProviderError'; this.code = code; }
}
const failure = code => new TranscribeProviderError(code);
// Speaker hint plus English for in-sentence switching; BCP-47 as the Live transcription docs ask.
const regions = { bn: 'bn-IN', en: 'en-US' };

// Close frames can echo credentials, URLs or request content. Retain only
// recognized provider explanations in logs, alongside the numeric close code.
function closeDetail(reason) {
    const text = reason.toString();
    if (/prepayment credits are depleted/i.test(text)) return 'prepayment_credits_depleted';
    if (/quota|resource exhausted|rate limit/i.test(text)) return 'quota_exhausted';
    if (/api key|permission denied|unauthenticated/i.test(text)) return 'access_denied';
    if (/model.*(?:not found|not supported)/i.test(text)) return 'model_unavailable';
    if (/internal (?:server )?error/i.test(text)) return 'internal_error';
    return '';
}

export function languageCodes(language) {
    const base = language.split('-')[0].toLowerCase();
    return [...new Set([language.includes('-') ? language : regions[base] ?? language, 'en-US'])];
}

// apiUrl is injectable for fake-server tests only; never configurable in deployments.
export function createProvider({ env = process.env, apiUrl = endpoint } = {}) {
    const key = env.GEMINI_API_KEY;
    const model = env.GEMINI_TRANSCRIBE_MODEL ?? 'gemini-3.5-transcribe-live';
    if (typeof key !== 'string' || !key.trim()) throw failure('key_required');
    if (!/^[a-zA-Z0-9][a-zA-Z0-9._-]*$/.test(model)) throw failure('invalid_config');
    // Live transcription sessions are limited to 10 minutes; rotate before that.
    const config = readConfig(env, 'GEMINI_TRANSCRIBE_', { MAX_QUEUE_MS: 5000, SETUP_TIMEOUT_MS: 10000,
        RECONNECT_MS: 500, SESSION_MS: 540000, DRAIN_MS: 2500, SPARE_MS: 540000, MAX_STREAMS: 32 },
    { SESSION_MS: 590000, SPARE_MS: 590000 }, failure);

    function connect(language, handlers) {
        const conn = { ready: false, closed: false, openedAt: Date.now(), readyAt: 0, handlers };
        const url = new URL(apiUrl); url.searchParams.set('key', key);
        const ws = new WebSocket(url, { perMessageDeflate: false, maxPayload: 1024 * 1024,
            handshakeTimeout: config.SETUP_TIMEOUT_MS });
        const setupTimer = setTimeout(() => fail('setup_timeout'), config.SETUP_TIMEOUT_MS);
        let turnBytes = 0, quietBytes = 0;
        function endAudio() {
            if (turnBytes) send({ realtimeInput: { activityEnd: {} } });
            turnBytes = 0; quietBytes = 0;
        }
        function stop() {
            if (conn.closed) return false;
            conn.closed = true; conn.ready = false; clearTimeout(setupTimer); ws.terminate();
            return true;
        }
        function fail(reason, cooldown = false) {
            if (stop()) conn.handlers.onFail?.(reason, cooldown);
        }
        function send(message) {
            if (conn.closed) return;
            try { ws.send(JSON.stringify(message), error => { if (error) fail('send_error'); }); }
            catch { fail('send_error'); }
        }
        ws.on('open', () => {
            send({ setup: { model: `models/${model}`, generationConfig: { responseModalities: ['TEXT'] },
                realtimeInputConfig: { automaticActivityDetection: { disabled: true } },
                inputAudioTranscription: { languageCodes: languageCodes(language) } } });
        });
        ws.on('message', data => {
            if (conn.closed) return;
            let message;
            try { message = JSON.parse(data.toString()); } catch { fail('invalid_message'); return; }
            if (message.error) { fail('api_error', [401, 403, 429].includes(message.error.code)); return; }
            if (message.setupComplete && !conn.ready) {
                conn.ready = true; conn.readyAt = Date.now(); clearTimeout(setupTimer);
                conn.handlers.onReady?.();
            }
            const content = message.serverContent;
            const partial = content?.interimInputTranscription?.text;
            if (typeof partial === 'string') conn.handlers.onInterim?.(partial);
            const final = content?.inputTranscription?.text;
            if (typeof final === 'string') conn.handlers.onFinal?.(final);
            // Model text output (modelTurn) is discarded, never stored or forwarded.
            if (message.goAway) conn.handlers.onRotate?.();
        });
        ws.on('unexpected-response', (_request, response) => {
            response.destroy();
            fail(`http_${response.statusCode}`, [401, 403, 429].includes(response.statusCode));
        });
        ws.on('error', () => fail('socket_error'));
        ws.on('close', (code, reason) => {
            const detail = closeDetail(reason);
            fail([`closed_${code}`, detail].filter(Boolean).join(':'),
                [1007, 1008].includes(code) || ['prepayment_credits_depleted', 'quota_exhausted', 'access_denied'].includes(detail));
        });
        Object.assign(conn, {
            bufferedAmount: () => ws.bufferedAmount,
            sendAudio(audio) {
                // Some Jigasi streams stop between utterances; others supply
                // continuous PCM. Finalize on a quiet tail or a bounded turn.
                let quiet = true;
                for (let i = 0; i < audio.length; i += 2) {
                    if (Math.abs(audio.readInt16LE(i)) > 32) { quiet = false; break; }
                }
                if (!turnBytes) {
                    if (quiet) return;
                    send({ realtimeInput: { activityStart: {} } });
                }
                turnBytes += audio.length;
                quietBytes = quiet ? quietBytes + audio.length : 0;
                send({ realtimeInput: { audio: { data: audio.toString('base64'), mimeType: 'audio/pcm;rate=16000' } } });
                if (quietBytes >= 32000 * 0.7 || turnBytes >= 32000 * 30) endAudio();
            },
            endAudio,
            close: stop
        });
        return conn;
    }

    return createStreamingProvider({ connect, failure, maxStreams: config.MAX_STREAMS,
        maxQueueMs: config.MAX_QUEUE_MS, reconnectMs: config.RECONNECT_MS, sessionMs: config.SESSION_MS,
        drainMs: config.DRAIN_MS, spareMs: config.SPARE_MS, renewSpares: true });
}
