/* Sign-in helpers for a static site (no server).
   - Microsoft accounts: OAuth 2.0 authorization code flow with PKCE, the flow MSAL.js runs for single-page apps.
     Learn: https://learn.microsoft.com/entra/identity-platform/v2-oauth2-auth-code-flow
   - Google: Google Identity Services returns an ID token in the browser (no client secret).
   Tokens stay in sessionStorage of this tab and are sent only to the Contoso AI Studio gateway. */
(function () {
  var enc = new TextEncoder();
  function b64u(buf) { var s = '', b = new Uint8Array(buf); for (var i = 0; i < b.length; i++) s += String.fromCharCode(b[i]);
    return btoa(s).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, ''); }
  function rnd(n) { return b64u(crypto.getRandomValues(new Uint8Array(n))); }
  function claims(jwt) {
    try { var p = jwt.split('.')[1].replace(/-/g, '+').replace(/_/g, '/'); while (p.length % 4) p += '=';
      var bin = atob(p), bytes = new Uint8Array(bin.length); for (var i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
      return JSON.parse(new TextDecoder().decode(bytes)); } catch (e) { return {}; }
  }
  async function start(o) { // o: {key, authority, clientId, redirectUri, scope, prompt, loginHint, domainHint}
    var verifier = rnd(48), state = rnd(16), nonce = rnd(16);
    var challenge = b64u(await crypto.subtle.digest('SHA-256', enc.encode(verifier)));
    sessionStorage.setItem('pkce:' + o.key, JSON.stringify({ verifier: verifier, state: state, authority: o.authority,
      clientId: o.clientId, redirectUri: o.redirectUri, scope: o.scope }));
    var q = new URLSearchParams({ client_id: o.clientId, response_type: 'code', redirect_uri: o.redirectUri, response_mode: 'fragment',
      scope: o.scope, state: state, nonce: nonce, code_challenge: challenge, code_challenge_method: 'S256' });
    if (o.prompt) q.set('prompt', o.prompt);
    if (o.loginHint) q.set('login_hint', o.loginHint);
    if (o.domainHint) q.set('domain_hint', o.domainHint);
    location.assign(o.authority + '/oauth2/v2.0/authorize?' + q.toString());
  }
  async function complete(key) { // returns null when this page load isn't a sign-in redirect
    var h = new URLSearchParams(location.hash.slice(1));
    if (!h.get('code') && !h.get('error')) return null;
    history.replaceState(null, '', location.pathname + location.search);
    if (h.get('error')) throw new Error(h.get('error_description') || h.get('error'));
    var s = JSON.parse(sessionStorage.getItem('pkce:' + key) || 'null');
    sessionStorage.removeItem('pkce:' + key);
    if (!s || s.state !== h.get('state')) throw new Error('The sign-in response did not match this tab. Please sign in again.');
    var r = await fetch(s.authority + '/oauth2/v2.0/token', { method: 'POST', body: new URLSearchParams({ client_id: s.clientId,
      grant_type: 'authorization_code', code: h.get('code'), redirect_uri: s.redirectUri, code_verifier: s.verifier, scope: s.scope }) });
    var t = await r.json();
    if (!r.ok) throw new Error(t.error_description || t.error || ('Token request failed (' + r.status + ')'));
    t.expires_at = Date.now() + ((t.expires_in || 3600) - 60) * 1000;
    return t;
  }
  window.Auth = { start: start, complete: complete, claims: claims };
})();
