// Fetches the state TPIMS truck-parking feeds for the page (browsers block reading them directly).
const ALLOWED = new Set(['truckparking.travelmidwest.com', 'content.trafficwise.org', 'www.trimarc.org', 'trimarc.org',
  'iris.dot.state.mn.us', 'ipsens.webhop.biz']);

module.exports = async (req, res) => {
  const target = String((req.query && req.query.url) || '');
  let host = '';
  try { host = new URL(target).hostname; } catch (e) {}
  if (!ALLOWED.has(host)) { res.status(403).json({ error: 'Host not allowed' }); return; }
  try {
    const r = await fetch(target, { headers: { 'User-Agent': 'BT_CV_Navigator-POC/1.0', Accept: 'application/json' } });
    if (!r.ok) { res.status(502).json({ error: 'Feed returned HTTP ' + r.status }); return; }
    const body = await r.text();
    res.setHeader('Content-Type', 'application/json');
    res.setHeader('Cache-Control', 's-maxage=300, stale-while-revalidate=60'); // cache 5 min, same as the feed refresh
    res.status(200).send(body);
  } catch (e) {
    res.status(502).json({ error: 'Feed error: ' + e.message });
  }
};
