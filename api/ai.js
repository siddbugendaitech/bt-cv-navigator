// AI break advice. Sends the trip summary (route, stops, nearby places; no personal data) to an LLM.
// Uses Google Gemini's FREE tier when GEMINI_API_KEY is set in Vercel (key from aistudio.google.com).
// Optional: ANTHROPIC_API_KEY (paid) is used only if no Gemini key is set.
const PROMPT = trip => 'You are an assistant for a US commercial truck driver. Using federal hours-of-service rules '
  + '(11 hours driving limit, 30-minute break after 8 hours of driving, 10 hours off duty before driving again), '
  + 'advise when and where to take breaks on this trip, which stop to sleep at if needed, and which nearby food, '
  + 'repair and fuel options to use. Only use places listed in the data. '
  + 'The data includes "driverHabits": the driver\'s own usual routine (hours they like to drive per day, how often and how long they '
  + 'usually stop, preferred meal times, whether they prefer sleeping at truck stops or rest areas). Fit the plan to those habits '
  + 'whenever the federal rules allow it, and say plainly when a habit would break a rule. Reply in at most 6 short bullet points, plain text.\n\n'
  + 'Trip data (JSON):\n' + JSON.stringify(trip).slice(0, 8000);

async function gemini(key, prompt){
  // "-latest" aliases follow Google's current free Flash models, so the code keeps working when model names change
  const models = [process.env.GEMINI_MODEL, 'gemini-flash-lite-latest', 'gemini-flash-latest'].filter(Boolean);
  let lastErr = 'no model';
  for (const m of models) {
    const r = await fetch(`https://generativelanguage.googleapis.com/v1beta/models/${m}:generateContent`, {
      method: 'POST',
      headers: { 'x-goog-api-key': key, 'content-type': 'application/json' },
      body: JSON.stringify({ contents: [{ parts: [{ text: prompt }] }], generationConfig: { maxOutputTokens: 700, temperature: 0.4 } })
    });
    const j = await r.json().catch(() => ({}));
    if (r.ok) {
      const text = ((j.candidates && j.candidates[0] && j.candidates[0].content && j.candidates[0].content.parts) || []).map(p => p.text || '').join('').trim();
      if (text) return { text, model: m };
      lastErr = 'empty answer';
    } else {
      lastErr = (j.error && j.error.message) || 'HTTP ' + r.status;
      if (r.status !== 404 && r.status !== 400) break;   // only try the next model if this one doesn't exist
    }
  }
  throw new Error(lastErr);
}

async function claude(key, prompt){
  const r = await fetch('https://api.anthropic.com/v1/messages', {
    method: 'POST',
    headers: { 'x-api-key': key, 'anthropic-version': '2023-06-01', 'content-type': 'application/json' },
    body: JSON.stringify({ model: process.env.AI_MODEL || 'claude-haiku-5-5', max_tokens: 500, messages: [{ role: 'user', content: prompt }] })
  });
  const j = await r.json();
  if (!r.ok) throw new Error((j.error && j.error.message) || 'HTTP ' + r.status);
  return { text: (j.content || []).map(c => c.text || '').join('').trim(), model: 'claude' };
}

module.exports = async (req, res) => {
  const gk = process.env.GEMINI_API_KEY, ak = process.env.ANTHROPIC_API_KEY;
  if (!gk && !ak) { res.status(200).json({ error: 'not_configured' }); return; }
  if (req.method !== 'POST') { res.status(405).json({ error: 'Use POST' }); return; }
  let trip = req.body;
  try { if (typeof trip === 'string') trip = JSON.parse(trip); } catch (e) { res.status(400).json({ error: 'Bad JSON' }); return; }
  try {
    const out = gk ? await gemini(gk, PROMPT(trip)) : await claude(ak, PROMPT(trip));
    res.status(200).json(out);
  } catch (e) {
    res.status(502).json({ error: 'AI request failed: ' + e.message });
  }
};
