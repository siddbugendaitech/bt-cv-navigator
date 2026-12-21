// Weekly average retail diesel prices by region (US EIA, free public data).
// Needs a free EIA key in Vercel: EIA_API_KEY (register at https://www.eia.gov/opendata/).
// EIA publishes regional averages every Monday; station-level prices need a paid source (e.g. OPIS).
const HEADERS = { 'User-Agent': 'BT-CV-Navigator/1.0 (truck navigation POC; Bugendaitech)', 'Accept': 'application/json' };

async function getJson(url) {
  const r = await fetch(url, { headers: HEADERS });
  const text = await r.text();
  let j = null;
  try { j = JSON.parse(text); } catch (_) {}
  if (!j) throw new Error(`EIA answered HTTP ${r.status} with a web page instead of data (${text.replace(/\s+/g, ' ').slice(0, 80)})`);
  if (!r.ok || !j.response) throw new Error((j.error && (j.error.message || j.error)) || `EIA HTTP ${r.status}`);
  return j.response.data || [];
}

module.exports = async (req, res) => {
  const key = (process.env.EIA_API_KEY || '').trim();
  if (!key) { res.status(200).json({ error: 'not_configured' }); return; }
  const qs = new URLSearchParams({ api_key: key, frequency: 'weekly', 'data[0]': 'value', 'facets[product][]': 'EPD2D',
    'sort[0][column]': 'period', 'sort[0][direction]': 'desc', length: '120' });
  try {
    let rows;
    try {
      rows = await getJson('https://api.eia.gov/v2/petroleum/pri/gnd/data/?' + qs.toString());
    } catch (e) {
      // second try: same data through the "series id" route (national + regional diesel series)
      const ids = ['NUS', 'R1X', 'R1Y', 'R1Z', 'R20', 'R30', 'R40', 'R5XCA', 'SCA'].map(a => `PET.EMD_EPD2D_PTE_${a}_DPG.W`);
      rows = [];
      for (const id of ids) {
        try {
          const d = await getJson(`https://api.eia.gov/v2/seriesid/${id}?api_key=${encodeURIComponent(key)}`);
          d.sort((a, b) => String(b.period).localeCompare(String(a.period)));
          if (d[0]) rows.push({ ...d[0], duoarea: d[0].duoarea || id.split('_')[3] });
        } catch (_) {}
      }
      if (!rows.length) throw e;
    }
    const latest = {};
    rows.forEach(d => {          // newest first: keep the first row per region
      if (!latest[d.duoarea] && d.value != null) latest[d.duoarea] = { price: +d.value, period: d.period, name: d['area-name'] || d.duoarea };
    });
    res.setHeader('Cache-Control', 's-maxage=21600, stale-while-revalidate=3600');   // 6 h: the data changes weekly
    res.status(200).json({ source: 'US EIA weekly retail on-highway diesel', regions: latest });
  } catch (e) {
    res.status(502).json({ error: 'EIA request failed: ' + e.message });
  }
};
