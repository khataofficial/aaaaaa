/* My Khata — Customer Portal
   Plain JavaScript only. No AI. No advertisements. No third-party ad SDK.
   - Country detection ........ IP geolocation response (approximate)
   - Customer ID .............. Supabase function customer_register()
   - Nearby shops ............. Haversine formula
   - Shop sorting ............. Array.sort()
   - Product search ........... JavaScript filtering
   - Cart totals .............. JavaScript (server re-checks price + stock in place_orders())
*/
(function () {
  'use strict';
  const C = window.KHATA_CFG, LS = localStorage, SS = sessionStorage;
  const $ = id => document.getElementById(id);
  const esc = s => String(s == null ? '' : s).replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  const money = n => 'Rs ' + (Math.round(Number(n) * 100) / 100).toLocaleString('en-US');
  const app = $('app');

  if (!window.supabase || !C || !C.URL) { app.innerHTML = '<div class="empty">Could not connect. Check config.js and your internet.</div>'; return; }
  // separate from the shop-owner login (persistSession:false -> no clash on the same domain)
  const sb = window.supabase.createClient(C.URL, C.KEY, { auth: { persistSession: false, autoRefreshToken: false, detectSessionInUrl: false } });

  /* ------------------------------ state ------------------------------ */
  const S = {
    view: 'shops', shops: [], catalog: [], loc: null, sort: 'near', scope: 'all', q: '',
    shop: null, shopProducts: [], orders: [], loaded: false, loadErr: '',
    session: null, cart: {}
  };
  try { S.session = JSON.parse(LS.getItem('kp_session') || 'null'); } catch (e) {}
  try { S.cart = JSON.parse(LS.getItem('kp_cart') || '{}') || {}; } catch (e) { S.cart = {}; }
  const saveCart = () => { LS.setItem('kp_cart', JSON.stringify(S.cart)); $('cartBadge').textContent = cartCount(); };
  const cartCount = () => Object.values(S.cart).reduce((a, x) => a + x.qty, 0);

  /* --------------------------- tiny helpers -------------------------- */
  let toastT;
  function toast(t) { const o = document.querySelector('.toast'); if (o) o.remove(); const d = document.createElement('div'); d.className = 'toast'; d.textContent = t; document.body.appendChild(d); clearTimeout(toastT); toastT = setTimeout(() => d.remove(), 2600); }
  const rpc = async (fn, args) => { const r = await sb.rpc(fn, args || {}); if (r.error) throw new Error(r.error.message); return r.data; };
  const tok = () => S.session && S.session.token;
  function openModal(html) { const m = $('modal'); m.innerHTML = '<div class="sheet">' + html + '</div>'; m.hidden = false; const f = m.querySelector('input,select,textarea'); if (f) setTimeout(() => f.focus(), 50); }
  function closeModal() { $('modal').hidden = true; $('modal').innerHTML = ''; }
  $('modal').addEventListener('click', e => { if (e.target.id === 'modal') closeModal(); });
  const regionName = (() => { try { const d = new Intl.DisplayNames(['en'], { type: 'region' }); return cc => { try { return d.of(cc) || cc; } catch (e) { return cc; } }; } catch (e) { return cc => cc; } })();
  const CODES = 'AF AL DZ AD AO AG AR AM AU AT AZ BS BH BD BB BY BE BZ BJ BT BO BA BW BR BN BG BF BI KH CM CA CV CF TD CL CN CO KM CG CD CR CI HR CU CY CZ DK DJ DM DO EC EG SV GQ ER EE SZ ET FJ FI FR GA GM GE DE GH GR GD GT GN GW GY HT HN HU IS IN ID IR IQ IE IT JM JP JO KZ KE KI KW KG LA LV LB LS LR LY LI LT LU MG MW MY MV ML MT MH MR MU MX FM MD MC MN ME MA MZ MM NA NR NP NL NZ NI NE NG KP MK NO OM PK PW PS PA PG PY PE PH PL PT QA RO RU RW KN LC VC WS SM ST SA SN RS SC SL SG SK SI SB SO ZA KR SS ES LK SD SR SE CH SY TW TJ TZ TH TL TG TO TT TN TR TM TV UG UA AE GB US UY UZ VU VA VE VN YE ZM ZW HK'.split(' ');
  const countryOptions = sel => CODES.map(c => [c, regionName(c)]).sort((a, b) => a[1].localeCompare(b[1])).map(([c, n]) => `<option value="${c}" ${c === sel ? 'selected' : ''}>${esc(n)}</option>`).join('');

  /* ------------------ distance: Haversine (kilometres) ---------------- */
  function calculateDistance(lat1, lon1, lat2, lon2) {
    const R = 6371;
    const toRad = degrees => degrees * Math.PI / 180;
    const dLat = toRad(lat2 - lat1);
    const dLon = toRad(lon2 - lon1);
    const a = Math.sin(dLat / 2) ** 2 + Math.cos(toRad(lat1)) * Math.cos(toRad(lat2)) * Math.sin(dLon / 2) ** 2;
    return 2 * R * Math.asin(Math.sqrt(a));
  }
  function sortStoresByDistance(stores, userLat, userLon) {
    return stores.map(store => ({ ...store, distance: calculateDistance(userLat, userLon, store.latitude, store.longitude) }))
      .sort((a, b) => a.distance - b.distance);
  }
  const fmtDist = km => km < 1 ? Math.max(1, Math.round(km * 1000 / 10) * 10) + ' m' : (km < 10 ? km.toFixed(1) : Math.round(km)) + ' km';
  const hasCoords = s => Number.isFinite(s.latitude) && Number.isFinite(s.longitude) && s.latitude != null && s.longitude != null;

  /* --------------------- customer location (IP first) ----------------- */
  async function getJSON(u, map) {
    try { const ctl = new AbortController(), t = setTimeout(() => ctl.abort(), 5000); const r = await fetch(u, { signal: ctl.signal }); clearTimeout(t); return r.ok ? map(await r.json()) : null; } catch (e) { return null; }
  }
  const num = v => { const n = parseFloat(v); return Number.isFinite(n) ? n : null; };
  async function ipLocate() {
    // The IP address itself is never stored or sent to our database.
    let g = await getJSON('https://get.geojs.io/v1/ip/geo.json', j => ({ country: j.country || '', cc: (j.country_code || '').toUpperCase(), city: j.city || '', lat: num(j.latitude), lng: num(j.longitude) }));
    if (!g || !g.cc) g = await getJSON('https://ipwho.is/', j => j.success === false ? null : ({ country: j.country || '', cc: (j.country_code || '').toUpperCase(), city: j.city || '', lat: num(j.latitude), lng: num(j.longitude) }));
    return g && g.cc ? { ...g, source: 'ip', t: Date.now() } : null;
  }
  function loadSavedLoc() {
    try { const m = JSON.parse(LS.getItem('kp_loc') || 'null'); if (m && m.source === 'manual') return m; } catch (e) {}
    try { const g = JSON.parse(SS.getItem('kp_gps') || 'null'); if (g) return g; } catch (e) {}
    try { const i = JSON.parse(LS.getItem('kp_loc_ip') || 'null'); if (i && Date.now() - i.t < 6 * 36e5) return i; } catch (e) {}
    return null;
  }
  async function detectLocation() {
    S.loc = loadSavedLoc();
    if (!S.loc) { const g = await ipLocate(); if (g) { S.loc = g; LS.setItem('kp_loc_ip', JSON.stringify(g)); } }
    paintLoc();
  }
  // coordinates used for ranking: real coordinates if we have them, otherwise the centre of the shops
  // the customer picked by hand (same country + city). Never invented.
  function effectiveCoords() {
    const L = S.loc; if (!L) return null;
    if (Number.isFinite(L.lat) && Number.isFinite(L.lng)) return { lat: L.lat, lng: L.lng, approx: L.source !== 'gps' };
    const near = S.shops.filter(s => hasCoords(s) && s.country_code === L.cc && L.city && (s.city || '').trim().toLowerCase() === L.city.trim().toLowerCase());
    if (!near.length) return null;
    return { lat: near.reduce((a, s) => a + s.latitude, 0) / near.length, lng: near.reduce((a, s) => a + s.longitude, 0) / near.length, approx: true };
  }
  function paintLoc() {
    const L = S.loc;
    $('locChip').textContent = L ? '📍 ' + [L.city, L.country || regionName(L.cc)].filter(Boolean).join(', ') : '📍 Set location';
  }
  function locModal() {
    const L = S.loc || {};
    const cities = [...new Set(S.shops.filter(s => !L.cc || s.country_code === L.cc).map(s => s.city).filter(Boolean))].sort();
    openModal(`<h3>Your location</h3>
      <div class="note">Detected from your internet connection, so it is only approximate.</div>
      <label>Country</label><select id="lc">${countryOptions(L.cc)}</select>
      <label>City</label><input id="lcity" value="${esc(L.city || '')}" list="lcl" placeholder="e.g. Karachi"><datalist id="lcl">${cities.map(c => `<option value="${esc(c)}">`).join('')}</datalist>
      <div class="err" id="lerr"></div>
      <button class="btn" style="width:100%" data-act="loc-save">Save location</button>
      <button class="btn ghost" style="width:100%;margin-top:8px" data-act="loc-gps">📡 Use my precise location (optional)</button>
      <button class="btn ghost" style="width:100%;margin-top:8px" data-act="close">Cancel</button>`);
    const sel = $('lc'); if (sel) sel.onchange = () => { const cs = [...new Set(S.shops.filter(s => s.country_code === sel.value).map(s => s.city).filter(Boolean))].sort(); $('lcl').innerHTML = cs.map(c => `<option value="${esc(c)}">`).join(''); };
  }
  function saveManualLoc() {
    const cc = $('lc').value, city = $('lcity').value.trim();
    if (!cc) { $('lerr').textContent = 'Please choose a country'; return; }
    S.loc = { source: 'manual', cc, country: regionName(cc), city, lat: null, lng: null, t: Date.now() };
    LS.setItem('kp_loc', JSON.stringify(S.loc)); SS.removeItem('kp_gps'); closeModal(); paintLoc(); render();
    if (S.session) rpc('customer_update_place', { p_token: tok(), p_country: S.loc.country, p_country_code: cc, p_city: city }).catch(() => {});
  }
  function useGps() {
    if (!navigator.geolocation) { $('lerr').textContent = 'Your browser cannot share location.'; return; }
    $('lerr').textContent = 'Waiting for permission…';
    navigator.geolocation.getCurrentPosition(p => {
      const prev = S.loc || {};
      S.loc = { source: 'gps', cc: prev.cc || '', country: prev.country || '', city: prev.city || '', lat: p.coords.latitude, lng: p.coords.longitude, t: Date.now() };
      SS.setItem('kp_gps', JSON.stringify(S.loc)); LS.removeItem('kp_loc'); closeModal(); paintLoc(); render(); toast('Precise location is on (this session only)');
    }, () => { const e = $('lerr'); if (e) e.textContent = 'Permission denied. You can keep shopping with your approximate location.'; }, { enableHighAccuracy: true, timeout: 10000, maximumAge: 60000 });
  }

  /* ------------------------------ data ------------------------------- */
  async function loadData() {
    try {
      const [sh, cat] = await Promise.all([rpc('portal_shops'), rpc('portal_catalog')]);
      S.shops = (sh || []).map(s => ({ ...s, latitude: s.latitude == null ? null : Number(s.latitude), longitude: s.longitude == null ? null : Number(s.longitude), product_count: Number(s.product_count) }));
      S.catalog = (cat || []).map(p => ({ ...p, price: Number(p.price), stock: Number(p.stock) }));
      S.loadErr = '';
    } catch (e) { S.loadErr = e.message || 'Could not load shops. Check your internet.'; }
    S.loaded = true; render();
  }
  const shopById = id => S.shops.find(s => s.shop_id === id);
  const prodById = id => S.catalog.find(p => p.id === id) || S.shopProducts.find(p => p.id === id);

  function openState(s) { // open/closed only when the owner has set reliable hours + timezone
    if (!s.open_time || !s.close_time || s.utc_offset_min == null) return null;
    const [oh, om] = s.open_time.split(':').map(Number), [ch, cm] = s.close_time.split(':').map(Number);
    if ([oh, om, ch, cm].some(n => !Number.isFinite(n))) return null;
    const o = oh * 60 + om, c = ch * 60 + cm; if (o === c) return true;
    const n = new Date(); let m = (n.getUTCHours() * 60 + n.getUTCMinutes() + s.utc_offset_min) % 1440; if (m < 0) m += 1440;
    return o < c ? (m >= o && m < c) : (m >= o || m < c);
  }

  /* ------------------------------ views ------------------------------ */
  function render() {
    $('accChip').textContent = S.session ? '👤 ' + S.session.customer.customer_code : '👤 Login';
    $('cartBadge').textContent = cartCount();
    if (!S.loaded) { app.innerHTML = '<div class="empty">Loading shops…</div>'; return; }
    if (S.view === 'shop') return viewShop();
    if (S.view === 'cart') return viewCart();
    if (S.view === 'orders') return viewOrders();
    return viewShops();
  }

  function shopCard(s) {
    const st = openState(s);
    return `<div class="card shop"><div class="logo">${s.logo_url ? `<img src="${esc(s.logo_url)}" alt="" onerror="this.parentNode.textContent='${esc((s.name || '?')[0].toUpperCase())}'">` : esc((s.name || '?')[0].toUpperCase())}</div>
      <div class="info"><h3>${esc(s.name)}</h3>
        <div class="meta">
          ${s.distance != null ? `<span class="tag dist">${fmtDist(s.distance)}</span>` : ''}
          <span class="tag">${esc([s.city, s.country].filter(Boolean).join(', ') || '—')}</span>
          <span class="tag">${s.product_count} products</span>
          ${st === null ? '' : `<span class="tag">${st ? '🟢 Open' : '⚪ Closed'}</span>`}
        </div>
        <button class="btn sm" data-act="open-shop" data-id="${s.shop_id}">View Shop</button></div></div>`;
  }

  function viewShops() {
    const q = S.q.trim().toLowerCase();
    let list = S.shops.filter(s => S.scope === 'all' || s.country_code === S.scope);
    if (q) {
      const ids = new Set(S.catalog.filter(p => p.name.toLowerCase().includes(q)).map(p => p.shop_id));
      list = list.filter(s => ((s.name + ' ' + (s.city || '') + ' ' + (s.country || '')).toLowerCase().includes(q)) || ids.has(s.shop_id));
    }
    const me = effectiveCoords();
    const withC = list.filter(hasCoords), noC = list.filter(s => !hasCoords(s));
    let ranked;
    if (me) {
      ranked = sortStoresByDistance(withC, me.lat, me.lng);
      if (S.sort === 'far') ranked.sort((a, b) => b.distance - a.distance);
    } else ranked = withC.slice();
    if (S.sort === 'name' || !me) ranked.sort((a, b) => a.name.localeCompare(b.name));
    noC.sort((a, b) => a.name.localeCompare(b.name));

    const countries = [...new Set(S.shops.map(s => s.country_code).filter(Boolean))].sort((a, b) => regionName(a).localeCompare(regionName(b)));
    let h = `<div class="row">
      <select data-sel="sort"><option value="near" ${S.sort === 'near' ? 'selected' : ''}>Nearest First</option><option value="far" ${S.sort === 'far' ? 'selected' : ''}>Farthest First</option><option value="name" ${S.sort === 'name' ? 'selected' : ''}>Shop Name A–Z</option></select>
      <select data-sel="scope"><option value="all">All countries</option>${countries.map(c => `<option value="${c}" ${S.scope === c ? 'selected' : ''}>${esc(regionName(c))}</option>`).join('')}</select>
    </div>`;
    if (S.loadErr) h += `<div class="card empty">${esc(S.loadErr)}<br><br><button class="btn" data-act="retry">Try again</button></div>`;
    if (!me && S.shops.length) h += `<div class="note" style="margin-bottom:10px">Your location is not known yet, so distances are hidden. <a href="#" data-act="loc">Set your location</a> to see the nearest shops first.</div>`;
    else if (me && me.approx) h += `<div class="note" style="margin-bottom:10px">Distances use your approximate location.</div>`;

    // products matching the search
    if (q) {
      const pr = S.catalog.filter(p => p.name.toLowerCase().includes(q) && p.stock > 0 && (S.scope === 'all' || (shopById(p.shop_id) || {}).country_code === S.scope)).slice(0, 60);
      if (pr.length) h += `<h2>Products (${pr.length})</h2><div class="card">${pr.map(p => prodRow(p, true)).join('')}</div>`;
    }
    h += `<h2>${q ? 'Shops' : 'Shops'} (${ranked.length})</h2>`;
    h += ranked.length ? `<div class="grid">${ranked.map(shopCard).join('')}</div>` : (S.loadErr ? '' : '<div class="card empty">No shops found.</div>');
    if (noC.length) h += `<h2>Shops without a map location (${noC.length})</h2><div class="grid">${noC.map(shopCard).join('')}</div>`;
    app.innerHTML = h;
  }

  function qtyCtl(p) {
    const q = (S.cart[p.id] || {}).qty || 0;
    if (p.stock <= 0) return '<span class="tag">Out of stock</span>';
    return q ? `<span class="qty"><button data-act="dec" data-id="${p.id}">−</button><span>${q}</span><button data-act="inc" data-id="${p.id}" ${q >= p.stock ? 'disabled' : ''}>+</button></span>`
             : `<button class="btn sm" data-act="add" data-id="${p.id}">Add</button>`;
  }
  function prodRow(p, showShop) {
    const s = showShop ? shopById(p.shop_id) : null, me = effectiveCoords();
    const d = s && me && hasCoords(s) ? ' · ' + fmtDist(calculateDistance(me.lat, me.lng, s.latitude, s.longitude)) : '';
    return `<div class="prod"><div class="pi"><div class="pn">${esc(p.name)}</div>
      <div class="note">${money(p.price)} · ${p.stock} in stock${s ? ' · ' + esc(s.name) + esc(d) : ''}</div></div>${qtyCtl(p)}</div>`;
  }

  async function openShop(id) {
    S.shop = shopById(id); S.view = 'shop'; S.shopProducts = []; render();
    try { S.shopProducts = (await rpc('portal_products', { p_shop: id })).map(p => ({ ...p, price: Number(p.price), stock: Number(p.stock) })); } catch (e) { toast(e.message); }
    if (S.view === 'shop') render();
  }
  function viewShop() {
    const s = S.shop; if (!s) { S.view = 'shops'; return render(); }
    const me = effectiveCoords(), st = openState(s);
    const dist = me && hasCoords(s) ? fmtDist(calculateDistance(me.lat, me.lng, s.latitude, s.longitude)) : null;
    const pq = S.q.trim().toLowerCase();
    const items = S.shopProducts.filter(p => !pq || p.name.toLowerCase().includes(pq));
    app.innerHTML = `<button class="back" data-act="home">← All shops</button>
      <div class="card"><div class="shop"><div class="logo">${s.logo_url ? `<img src="${esc(s.logo_url)}" alt="">` : esc((s.name || '?')[0].toUpperCase())}</div>
      <div class="info"><h3 style="white-space:normal">${esc(s.name)}</h3><div class="meta">
        ${dist ? `<span class="tag dist">${dist}</span>` : ''}<span class="tag">${esc([s.city, s.country].filter(Boolean).join(', ') || '—')}</span>
        ${st === null ? '' : `<span class="tag">${st ? '🟢 Open' : '⚪ Closed'}</span>`}${s.open_time && s.close_time ? `<span class="tag">${esc(s.open_time)}–${esc(s.close_time)}</span>` : ''}</div>
        ${s.address ? `<div class="note">${esc(s.address)}</div>` : ''}${s.phone ? `<div class="note">📞 ${esc(s.phone)}</div>` : ''}</div></div></div>
      <h2>Available products</h2>
      <div class="card">${items.length ? items.map(p => prodRow(p, false)).join('') : '<div class="empty">' + (S.shopProducts.length ? 'No product matches your search.' : 'No products yet.') + '</div>'}</div>`;
  }

  /* ------------------------------ cart ------------------------------- */
  function cartGroups() {
    const g = {};
    Object.entries(S.cart).forEach(([id, it]) => {
      const live = prodById(id);   // live price + stock if we have it
      const item = { id, name: live ? live.name : it.name, price: live ? live.price : it.price, stock: live ? live.stock : it.stock, qty: it.qty, shop_id: it.shop_id, gone: !live && S.loaded && S.catalog.length > 0 };
      (g[it.shop_id] = g[it.shop_id] || []).push(item);
    });
    return g;
  }
  function addToCart(id, delta) {
    const p = prodById(id); if (!p) return;
    const cur = S.cart[id] ? S.cart[id].qty : 0, n = cur + delta;
    if (n > p.stock) { toast('Only ' + p.stock + ' in stock'); return; }
    if (n <= 0) delete S.cart[id]; else S.cart[id] = { qty: n, shop_id: p.shop_id, name: p.name, price: p.price, stock: p.stock };
    saveCart(); render();
  }
  function viewCart() {
    const g = cartGroups(), sids = Object.keys(g);
    if (!sids.length) { app.innerHTML = '<button class="back" data-act="home">← Shops</button><div class="card empty">Your cart is empty.</div>'; return; }
    let grand = 0;
    let h = '<button class="back" data-act="home">← Shops</button>';
    sids.forEach(sid => {
      const s = shopById(sid), items = g[sid], sub = items.reduce((a, i) => a + i.price * i.qty, 0); grand += sub;
      h += `<h2>${esc(s ? s.name : 'Shop')}</h2><div class="card">${items.map(i => `<div class="prod"><div class="pi"><div class="pn">${esc(i.name)}</div><div class="note">${money(i.price)} × ${i.qty} = ${money(i.price * i.qty)}${i.stock < i.qty ? ' · ⚠ only ' + i.stock + ' left' : ''}</div></div>
        <span class="qty"><button data-act="dec" data-id="${i.id}">−</button><span>${i.qty}</span><button data-act="inc" data-id="${i.id}" ${i.qty >= i.stock ? 'disabled' : ''}>+</button></span></div>`).join('')}
        <div class="total"><span>Subtotal</span><span>${money(sub)}</span></div></div>`;
    });
    h += `<div class="total"><span>Total</span><span>${money(grand)}</span></div>
      <div class="note" style="margin-bottom:10px">${sids.length > 1 ? 'Items from ' + sids.length + ' shops will be placed as ' + sids.length + ' separate orders.' : ''} Pay the shop when you receive your order.</div>
      <button class="btn" style="width:100%" data-act="checkout">Place order</button>`;
    app.innerHTML = h;
  }
  function checkoutModal() {
    const c = S.session.customer;
    openModal(`<h3>Confirm order</h3>
      <label>Phone</label><input id="ph" value="${esc(c.phone)}" inputmode="tel">
      <label>Address / pickup note</label><textarea id="ad" rows="2" placeholder="House, street, area (optional for pickup)"></textarea>
      <label>Note for the shop (optional)</label><input id="nt" maxlength="300">
      <div class="err" id="cerr"></div>
      <button class="btn" style="width:100%" id="goOrder" data-act="place">Place order</button>
      <button class="btn ghost" style="width:100%;margin-top:8px" data-act="close">Cancel</button>`);
  }
  async function placeOrder() {
    const items = Object.entries(S.cart).map(([id, it]) => ({ product_id: id, qty: it.qty }));
    const b = $('goOrder'); b.disabled = true; $('cerr').textContent = 'Placing order…';
    try {
      const r = await rpc('place_orders', { p_token: tok(), p_items: items, p_note: $('nt').value, p_phone: $('ph').value, p_address: $('ad').value });
      S.cart = {}; saveCart(); closeModal(); toast(r.length > 1 ? r.length + ' orders placed' : 'Order placed: ' + r[0].order_no);
      await loadData(); S.view = 'orders'; loadOrders();
    } catch (e) { b.disabled = false; $('cerr').textContent = e.message; if (/login again|expired/i.test(e.message)) { doLogout(true); } else loadData(); }
  }

  /* ------------------------------ orders ----------------------------- */
  const STATUS = { pending: 'Pending', accepted: 'Accepted', ready: 'Ready', completed: 'Completed', cancelled: 'Cancelled' };
  async function loadOrders() {
    S.view = 'orders'; S.orders = null; render();
    try { S.orders = await rpc('customer_orders', { p_token: tok() }); } catch (e) { toast(e.message); S.orders = []; if (/login again|expired/i.test(e.message)) return doLogout(true); }
    if (S.view === 'orders') render();
  }
  function viewOrders() {
    let h = '<button class="back" data-act="home">← Shops</button><h2 style="margin-top:0">My orders</h2>';
    if (S.orders === null) h += '<div class="empty">Loading…</div>';
    else if (!S.orders.length) h += '<div class="card empty">No orders yet.</div>';
    else h += S.orders.map(o => `<div class="card" style="margin-bottom:10px"><div style="display:flex;justify-content:space-between;gap:8px;align-items:center"><b>${esc(o.order_no)}</b><span class="status">${esc(STATUS[o.status] || o.status)}</span></div>
      <div class="note">${esc(o.shop_name)} · ${new Date(o.created_at).toLocaleString()}</div>
      ${o.items.map(i => `<div class="prod"><div class="pi">${esc(i.name)} <span class="note">× ${i.qty}</span></div><b>${money(i.line_total)}</b></div>`).join('')}
      <div class="total" style="margin:8px 0 0"><span>Total</span><span>${money(o.total)}</span></div>
      ${o.status === 'pending' ? `<button class="btn ghost sm" style="margin-top:8px" data-act="cancel-order" data-id="${o.id}">Cancel order</button>` : ''}</div>`).join('');
    app.innerHTML = h;
  }

  /* ------------------------------- auth ------------------------------ */
  let afterAuth = null;
  function authModal(mode) {
    const L = S.loc || {};
    openModal(mode === 'up' ? `<h3>Create account</h3>
        <label>Full name</label><input id="an" autocomplete="name">
        <label>Phone number</label><input id="ap" inputmode="tel" autocomplete="tel" placeholder="03001234567">
        <label>Country</label><select id="ac">${countryOptions(L.cc)}</select>
        <label>City</label><input id="ay" value="${esc(L.city || '')}" autocomplete="address-level2">
        <label>Password (min 6 characters)</label><input id="aw" type="password" autocomplete="new-password">
        <div class="err" id="aerr"></div>
        <button class="btn" style="width:100%" data-act="register">Create account</button>
        <button class="btn ghost" style="width:100%;margin-top:8px" data-act="auth-in">I already have an account</button>`
      : `<h3>Login</h3>
        <label>Phone number or Customer ID</label><input id="al" autocomplete="username" placeholder="03001234567 or PK-000001">
        <label>Password</label><input id="aw" type="password" autocomplete="current-password">
        <div class="err" id="aerr"></div>
        <button class="btn" style="width:100%" data-act="login">Login</button>
        <button class="btn ghost" style="width:100%;margin-top:8px" data-act="auth-up">Create a new account</button>`);
    const pw = $('aw'); if (pw) pw.onkeydown = e => { if (e.key === 'Enter') document.querySelector('.sheet [data-act="' + (mode === 'up' ? 'register' : 'login') + '"]').click(); };
  }
  function setSession(r) {
    S.session = { token: r.token, customer: r.customer }; LS.setItem('kp_session', JSON.stringify(S.session));
    closeModal(); toast('Welcome ' + r.customer.name + ' · ID ' + r.customer.customer_code); render();
    if (afterAuth) { const f = afterAuth; afterAuth = null; f(); }
  }
  async function doRegister() {
    const b = document.querySelector('[data-act="register"]'), cc = $('ac').value;
    b.disabled = true; $('aerr').textContent = 'Please wait…';
    try { setSession(await rpc('customer_register', { p_name: $('an').value, p_phone: $('ap').value, p_password: $('aw').value, p_country: regionName(cc), p_country_code: cc, p_city: $('ay').value })); }
    catch (e) { b.disabled = false; $('aerr').textContent = e.message; }
  }
  async function doLogin() {
    const b = document.querySelector('[data-act="login"]'); b.disabled = true; $('aerr').textContent = 'Please wait…';
    try { setSession(await rpc('customer_login', { p_login: $('al').value, p_password: $('aw').value })); }
    catch (e) { b.disabled = false; $('aerr').textContent = e.message; }
  }
  async function doLogout(silent) {
    const t = tok(); S.session = null; LS.removeItem('kp_session'); S.orders = []; S.view = 'shops';
    if (t) rpc('customer_logout', { p_token: t }).catch(() => {});
    closeModal(); render(); if (!silent) toast('Logged out'); else toast('Please login again');
  }
  function accountModal() {
    const c = S.session.customer;
    openModal(`<h3>My account</h3><div class="card" style="margin-bottom:10px"><b>${esc(c.name)}</b><div class="note">Customer ID: <b>${esc(c.customer_code)}</b></div><div class="note">📞 ${esc(c.phone)}</div><div class="note">${esc([c.city, c.country].filter(Boolean).join(', '))}</div></div>
      <button class="btn" style="width:100%" data-act="orders">My orders</button>
      <button class="btn ghost" style="width:100%;margin-top:8px" data-act="logout">Logout</button>
      <button class="btn ghost" style="width:100%;margin-top:8px" data-act="close">Close</button>`);
  }
  async function restoreSession() {
    if (!S.session) return;
    try { const me = await rpc('customer_me', { p_token: tok() }); S.session.customer = me; LS.setItem('kp_session', JSON.stringify(S.session)); }
    catch (e) { if (/login again|expired/i.test(e.message)) { S.session = null; LS.removeItem('kp_session'); } }   // offline: keep the saved session
    render();
  }

  /* ------------------------------ events ----------------------------- */
  document.addEventListener('click', e => {
    const el = e.target.closest('[data-act]'); if (!el) return;
    const a = el.dataset.act, id = el.dataset.id;
    if (el.tagName === 'A') e.preventDefault();
    switch (a) {
      case 'home': S.view = 'shops'; S.shop = null; render(); window.scrollTo(0, 0); break;
      case 'loc': locModal(); break;
      case 'loc-save': saveManualLoc(); break;
      case 'loc-gps': useGps(); break;
      case 'close': closeModal(); break;
      case 'retry': S.loaded = false; render(); loadData(); break;
      case 'open-shop': openShop(id); window.scrollTo(0, 0); break;
      case 'add': case 'inc': addToCart(id, 1); break;
      case 'dec': addToCart(id, -1); break;
      case 'cart': S.view = 'cart'; render(); window.scrollTo(0, 0); break;
      case 'checkout':
        if (!S.session) { afterAuth = checkoutModal; authModal('in'); } else checkoutModal(); break;
      case 'place': placeOrder(); break;
      case 'account': S.session ? accountModal() : authModal('in'); break;
      case 'auth-in': authModal('in'); break;
      case 'auth-up': authModal('up'); break;
      case 'register': doRegister(); break;
      case 'login': doLogin(); break;
      case 'logout': doLogout(); break;
      case 'orders': closeModal(); loadOrders(); break;
      case 'cancel-order':
        if (!confirm('Cancel this order?')) break;
        rpc('customer_cancel_order', { p_token: tok(), p_order: id }).then(() => { toast('Order cancelled'); loadData().then(loadOrders); }).catch(x => toast(x.message)); break;
    }
  });
  document.addEventListener('change', e => {
    const s = e.target.dataset && e.target.dataset.sel; if (!s) return;
    if (s === 'sort') S.sort = e.target.value; else if (s === 'scope') S.scope = e.target.value;
    render();
  });
  let qt; $('q').addEventListener('input', e => { clearTimeout(qt); qt = setTimeout(() => { S.q = e.target.value; if (S.view === 'cart' || S.view === 'orders') S.view = 'shops'; render(); }, 150); });
  window.addEventListener('keydown', e => { if (e.key === 'Escape') closeModal(); });

  /* ------------------------------- start ----------------------------- */
  render();
  restoreSession();
  Promise.all([loadData(), detectLocation()]).then(render);
})();
