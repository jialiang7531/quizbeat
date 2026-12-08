// QuizBeat pronunciation check (phase 2 prototype).
// The browser sends a short recording + the expected word/sentence; this function asks
// Azure Speech "pronunciation assessment" (Malay, ms-MY) how well it matches and returns a score.
// It can also read text aloud with Azure's Malay voice, for questions without a teacher recording.
//
// Secrets (Supabase > Edge Functions > Secrets):
//   AZURE_SPEECH_KEY     key 1 of the Azure Speech resource
//   AZURE_SPEECH_REGION  its region, e.g. southeastasia
// Optional: AZURE_SPEECH_LANG (default ms-MY), AZURE_TTS_VOICE (default ms-MY-YasminNeural)
//
// Only logged-in QuizBeat users (teacher, student or guest) can call it: the QuizBeat
// session token is checked with the existing qb_me database function.
//
// Actions (POST JSON, always with "token"):
//   speak   {text, rate?}                         -> mp3 of the Malay voice reading text
//   assess  {text, audio}                         -> score only (test page, nothing saved)
//   answer  {attempt, question, audio, time_ms}   -> scores a quiz speaking question and saves the answer
//   upload  {audio, type}                         -> teachers: saves their model recording, returns its file name
//   playback {answer}                             -> teachers: short-lived link to a pupil's recording (kept 30 days)
// audio = base64. For assess/answer it is a 16 kHz mono 16-bit WAV.

const KEY = Deno.env.get("AZURE_SPEECH_KEY") ?? "";
const REGION = Deno.env.get("AZURE_SPEECH_REGION") ?? "southeastasia";
const LANG = Deno.env.get("AZURE_SPEECH_LANG") ?? "ms-MY";
const VOICE = Deno.env.get("AZURE_TTS_VOICE") ?? "ms-MY-YasminNeural";
const SB_URL = Deno.env.get("SUPABASE_URL") ?? "";
const SB_ANON = Deno.env.get("SUPABASE_ANON_KEY") ?? "";
const SB_SERVICE = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
const BUCKET = "speak";
const REC_BUCKET = "speak-rec"; // private: pupils' recordings, deleted after 30 days
const storageHeaders = (type?: string) => ({ apikey: SB_SERVICE, Authorization: `Bearer ${SB_SERVICE}`, ...(type ? { "Content-Type": type } : {}) });

// Delete pupils' recordings older than 30 days (runs now and then, after an answer is saved).
async function cleanupOld() {
  try {
    const paths: string[] = await rpcService("qb_speak_expired", { p_limit: 100 });
    if (paths.length) {
      await fetch(`${SB_URL}/storage/v1/object/${REC_BUCKET}`, {
        method: "DELETE", headers: storageHeaders("application/json"), body: JSON.stringify({ prefixes: paths }),
      });
    }
  } catch (e) { console.error("cleanup", e); }
}
const MAX_AUDIO_BYTES = 16000 * 2 * 15 + 1024; // 15 s of 16 kHz mono 16-bit WAV

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...CORS, "Content-Type": "application/json" } });

async function checkToken(token: string) {
  if (!/^[0-9a-f-]{36}$/i.test(token || "")) return null;
  const r = await fetch(`${SB_URL}/rest/v1/rpc/qb_me`, {
    method: "POST",
    headers: { apikey: SB_ANON, Authorization: `Bearer ${SB_ANON}`, "Content-Type": "application/json" },
    body: JSON.stringify({ p_token: token }),
  });
  if (!r.ok) return null;
  return await r.json();
}

async function rpcService(name: string, args: Record<string, unknown>) {
  const r = await fetch(`${SB_URL}/rest/v1/rpc/${name}`, {
    method: "POST",
    headers: { apikey: SB_SERVICE, Authorization: `Bearer ${SB_SERVICE}`, "Content-Type": "application/json" },
    body: JSON.stringify(args),
  });
  const d = await r.json().catch(() => null);
  if (!r.ok) throw new Error((d && d.message) || `Database error ${r.status}`);
  return d;
}

// One number for "how well did they say it": accuracy, pulled down if words were left out.
const scoreOf = (res: { status: string; accuracy: number; completeness: number }) =>
  res.status === "Success" ? Math.round(Math.min(res.accuracy, res.completeness || res.accuracy)) : 0;

const fromB64 = (s: string) => Uint8Array.from(atob(s), (c) => c.charCodeAt(0));

const b64 = (s: string) => btoa(String.fromCharCode(...new TextEncoder().encode(s)));
const xml = (s: string) => s.replace(/[<>&'"]/g, (c) => ({ "<": "&lt;", ">": "&gt;", "&": "&amp;", "'": "&apos;", '"': "&quot;" }[c]!));
const num = (v: unknown) => (typeof v === "number" ? Math.round(v) : null);

async function assess(reference: string, wav: Uint8Array) {
  const params = {
    ReferenceText: reference,
    GradingSystem: "HundredMark",
    Granularity: "Phoneme",
    Dimension: "Comprehensive",
    EnableMiscue: "True",
  };
  const url = `https://${REGION}.stt.speech.microsoft.com/speech/recognition/conversation/cognitiveservices/v1` +
    `?language=${encodeURIComponent(LANG)}&format=detailed`;
  const r = await fetch(url, {
    method: "POST",
    headers: {
      "Ocp-Apim-Subscription-Key": KEY,
      "Content-Type": "audio/wav; codecs=audio/pcm; samplerate=16000",
      "Pronunciation-Assessment": b64(JSON.stringify(params)),
      Accept: "application/json",
    },
    body: wav,
  });
  const text = await r.text();
  if (!r.ok) throw new Error(`Azure ${r.status}: ${text.slice(0, 300)}`);
  const d = JSON.parse(text);
  if (d.RecognitionStatus !== "Success" || !d.NBest?.length) {
    return { status: d.RecognitionStatus ?? "NoMatch", heard: "", accuracy: 0, completeness: 0, fluency: 0, pron: 0, words: [] };
  }
  const n = d.NBest[0];
  const pa = n.PronunciationAssessment ?? n; // REST puts scores on NBest[0] directly; SDK nests them
  const words = (n.Words ?? []).map((w: any) => {
    const wp = w.PronunciationAssessment ?? w;
    return {
      word: w.Word,
      accuracy: num(wp.AccuracyScore),
      error: wp.ErrorType ?? "None",
      phonemes: (w.Phonemes ?? []).map((p: any) => ({
        p: p.Phoneme,
        accuracy: num((p.PronunciationAssessment ?? p).AccuracyScore),
      })),
    };
  });
  return {
    status: "Success",
    heard: n.Lexical ?? n.Display ?? "",
    accuracy: num(pa.AccuracyScore) ?? 0,
    completeness: num(pa.CompletenessScore) ?? 0,
    fluency: num(pa.FluencyScore) ?? 0,
    pron: num(pa.PronScore) ?? 0,
    words,
  };
}

async function speak(text: string, rate: string) {
  const ssml = `<speak version="1.0" xml:lang="${LANG}"><voice name="${VOICE}">` +
    `<prosody rate="${rate}">${xml(text)}</prosody></voice></speak>`;
  const r = await fetch(`https://${REGION}.tts.speech.microsoft.com/cognitiveservices/v1`, {
    method: "POST",
    headers: {
      "Ocp-Apim-Subscription-Key": KEY,
      "Content-Type": "application/ssml+xml",
      "X-Microsoft-OutputFormat": "audio-24khz-48kbitrate-mono-mp3",
      "User-Agent": "quizbeat",
    },
    body: ssml,
  });
  if (!r.ok) throw new Error(`Azure TTS ${r.status}: ${(await r.text()).slice(0, 300)}`);
  return new Uint8Array(await r.arrayBuffer());
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ error: "POST only" }, 405);
  if (!KEY) return json({ error: "AZURE_SPEECH_KEY is not set yet" }, 503);
  try {
    const body = await req.json();
    const user = await checkToken(body.token);
    if (!user) return json({ error: "Please log in again" }, 401);

    if (body.action === "upload") {
      if (!["teacher", "admin"].includes(user.role)) return json({ error: "Teachers only" }, 403);
      const type = String(body.type ?? "audio/webm").split(";")[0];
      const ext = type.includes("mp4") || type.includes("m4a") ? "m4a" : type.includes("ogg") ? "ogg" : type.includes("wav") ? "wav" : "webm";
      const bytes = fromB64(String(body.audio ?? ""));
      if (bytes.length < 500) return json({ error: "Recording is empty" }, 400);
      if (bytes.length > 2_000_000) return json({ error: "Recording is too long" }, 400);
      const name = `${crypto.randomUUID()}.${ext}`;
      const r = await fetch(`${SB_URL}/storage/v1/object/${BUCKET}/${name}`, {
        method: "POST",
        headers: { apikey: SB_SERVICE, Authorization: `Bearer ${SB_SERVICE}`, "Content-Type": type, "x-upsert": "false" },
        body: bytes,
      });
      if (!r.ok) throw new Error(`Storage ${r.status}: ${(await r.text()).slice(0, 200)}`);
      return json({ file: name });
    }

    if (body.action === "answer") {
      const target = await rpcService("qb_speak_target", { p_token: body.token, p_attempt: body.attempt, p_question: body.question });
      const audio = String(body.audio ?? "");
      let res = { status: "NoAudio", heard: "", accuracy: 0, completeness: 0, fluency: 0, pron: 0, words: [] as unknown[] };
      if (audio) {
        const wav = fromB64(audio);
        if (wav.length > MAX_AUDIO_BYTES) return json({ error: "Recording is too long (15 s max)" }, 400);
        if (wav.length >= 1000) res = await assess(String(target.text), wav);
      }
      const score = scoreOf(res);
      console.log(JSON.stringify({ kind: "answer", ref: target.text, pass: target.pass, score, acc: res.accuracy, comp: res.completeness, status: res.status, heard: res.heard,
        words: (res.words as any[]).map((w) => [w.word, w.accuracy, w.error]) }));
      const saved = await rpcService("qb_answer_speak", {
        p_token: body.token, p_attempt: body.attempt, p_question: body.question,
        p_heard: res.heard, p_score: audio ? score : null, p_time_ms: body.time_ms,
      });
      if (audio && SB_SERVICE) {
        try { // keep the recording for the teacher (private bucket, 30 days)
          const path = `${body.attempt}/${body.question}.wav`;
          const up = await fetch(`${SB_URL}/storage/v1/object/${REC_BUCKET}/${path}`, {
            method: "POST", headers: { ...storageHeaders("audio/wav"), "x-upsert": "true" }, body: fromB64(audio),
          });
          if (up.ok) await rpcService("qb_set_speak_audio", { p_attempt: body.attempt, p_question: body.question, p_path: path });
          else console.error("rec upload", up.status, await up.text());
        } catch (e) { console.error("rec save", e); }
        if (Math.random() < 0.1) await cleanupOld();
      }
      return json({ ...saved, detail: res });
    }

    if (body.action === "playback") {
      const path = await rpcService("qb_speak_audio", { p_token: body.token, p_answer: body.answer });
      const r = await fetch(`${SB_URL}/storage/v1/object/sign/${REC_BUCKET}/${path}`, {
        method: "POST", headers: storageHeaders("application/json"), body: JSON.stringify({ expiresIn: 600 }),
      });
      const d = await r.json().catch(() => ({}));
      if (!r.ok || !d.signedURL) throw new Error("Could not open the recording");
      return json({ url: `${SB_URL}/storage/v1${d.signedURL}` });
    }

    const text = String(body.text ?? "").trim().slice(0, 300);
    if (!text) return json({ error: "No word or sentence given" }, 400);

    if (body.action === "speak") {
      const rate = ["slow", "x-slow", "medium"].includes(body.rate) ? body.rate : "slow";
      const mp3 = await speak(text, rate);
      return new Response(mp3, { headers: { ...CORS, "Content-Type": "audio/mpeg", "Cache-Control": "private, max-age=86400" } });
    }

    // action "assess" (test page): score only, nothing saved
    const wav = fromB64(String(body.audio ?? ""));
    if (wav.length < 1000) return json({ error: "Recording is empty" }, 400);
    if (wav.length > MAX_AUDIO_BYTES) return json({ error: "Recording is too long (15 s max)" }, 400);
    const result = await assess(text, wav);
    const score = scoreOf(result);
    console.log(JSON.stringify({ kind: "assess", ref: text, score, acc: result.accuracy, comp: result.completeness, status: result.status, heard: result.heard,
      words: result.words.map((w: any) => [w.word, w.accuracy, w.error]) }));
    return json({ reference: text, score, ...result });
  } catch (e) {
    console.error(e);
    return json({ error: String((e as Error).message ?? e) }, 500);
  }
});
