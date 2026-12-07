// Weekly average retail diesel prices by region (US EIA, free public data).
// Needs a free EIA key in Vercel: EIA_API_KEY (register at https://www.eia.gov/opendata/).
// EIA publishes regional averages every Monday; station-level prices need a paid source (e.g. OPIS).
module.exports = async (req, res) => {
  const key = process.env.EIA_API_KEY;
  if (!key) { res.status(200).json({ error: 'not_configured' }); return; }
  const qs = new URLSearchParams({ api_key: key, frequency: 'weekly', 'data[0]': 'value', 'facets[product][]': 'EPD2D',
    'sort[0][column]': 'period', 'sort[0][direction]': 'desc', length: '120' });
  try {
    const r = await fetch('https://api.eia.gov/v2/petroleum/pri/gnd/data/?' + qs.toString());
    const j = await r.json();
    if (!r.ok || !j.response) { res.status(502).json({ error: (j.error && (j.error.message || j.error)) || 'EIA HTTP ' + r.status }); return; }
    const latest = {};
    (j.response.data || []).forEach(d => {          // newest first: keep the first row per region
      if (!latest[d.duoarea] && d.value != null) latest[d.duoarea] = { price: +d.value, period: d.period, name: d['area-name'] || d.duoarea };
    });
    res.setHeader('Cache-Control', 's-maxage=21600, stale-while-revalidate=3600');   // 6 h: the data changes weekly
    res.status(200).json({ source: 'US EIA weekly retail on-highway diesel', regions: latest });
  } catch (e) {
    res.status(502).json({ error: 'EIA request failed: ' + e.message });
  }
};
