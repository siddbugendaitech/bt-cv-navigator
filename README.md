# BT_CV_Navigator

Truck-safe navigation POC built on free APIs (TomTom free tier, TPIMS, National Bridge Inventory, National Weather Service).

- `index.html` – the app
- `api/proxy.js` – fetches state TPIMS parking feeds for the page
- `api/config.js` – supplies the TomTom key from the `TOMTOM_KEY` environment variable

Deploy: import this repo in Vercel, add the environment variable `TOMTOM_KEY`, deploy.
