// Gives the page the team's TomTom key from the Vercel environment variable TOMTOM_KEY.
// Restrict this key to your Vercel domain in the TomTom dashboard.
module.exports = (req, res) => {
  res.setHeader('Cache-Control', 'no-store');
  res.status(200).json({ key: process.env.TOMTOM_KEY || '' });
};
