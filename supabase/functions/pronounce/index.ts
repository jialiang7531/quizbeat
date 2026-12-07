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

const KEY = Deno.env.get("AZURE_SPEECH_KEY") ?? "";
const REGION = Deno.env.get("AZURE_SPEECH_REGION") ?? "southeastasia";
const LANG = Deno.env.get("AZURE_SPEECH_LANG") ?? "ms-MY";
const VOICE = Deno.env.get("AZURE_TTS_VOICE") ?? "ms-MY-YasminNeural";
const SB_URL = Deno.env.get("SUPABASE_URL") ?? "";
const SB_ANON = Deno.env.get("SUPABASE_ANON_KEY") ?? "";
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
    const text = String(body.text ?? "").trim().slice(0, 300);
    if (!text) return json({ error: "No word or sentence given" }, 400);

    if (body.action === "speak") {
      const rate = ["slow", "x-slow", "medium"].includes(body.rate) ? body.rate : "slow";
      const mp3 = await speak(text, rate);
      return new Response(mp3, { headers: { ...CORS, "Content-Type": "audio/mpeg", "Cache-Control": "private, max-age=86400" } });
    }

    // action "assess": audio = base64 of a 16 kHz mono 16-bit WAV
    const wav = Uint8Array.from(atob(String(body.audio ?? "")), (c) => c.charCodeAt(0));
    if (wav.length < 1000) return json({ error: "Recording is empty" }, 400);
    if (wav.length > MAX_AUDIO_BYTES) return json({ error: "Recording is too long (15 s max)" }, 400);
    const result = await assess(text, wav);
    return json({ reference: text, ...result });
  } catch (e) {
    console.error(e);
    return json({ error: String((e as Error).message ?? e) }, 500);
  }
});
