/* Thermocline v1.3 appearance picker. Dependency-free ES module, light DOM, auto-registers <tc-appearance>.
 * Needs thermocline.css (thumbnails use nested [data-theme][data-accent] token scopes).
 *
 * Prepaint (put in <head> BEFORE the stylesheet renders, avoids a flash):
 *   <script>(tcBoot string)</script>, or tcInlineBoot(html) which replaces the <!--TC_BOOT--> placeholder with tcBootScript.
 * Sets on <html>: data-theme="thermocline" (Classic removes it and sets data-tc-classic), data-mode, data-accent.
 * Storage keys: tc-theme (thermocline|classic), tc-mode (system|light|dark), tc-accent. Unavailable storage or bad values fall back to defaults.
 * Event: `tc-appearance-change` (bubbles) with detail {theme, mode, accent}.
 *
 * Classic thumbnail: the site defines it with CSS custom properties on <tc-appearance> or any ancestor:
 *   --tc-classic-light-bg / -fg / -accent and --tc-classic-dark-bg / -fg / -accent   (defaults: the browser’s Canvas/CanvasText/Highlight)
 * or supplies its own markup: <tc-appearance><span slot="classic">...</span></tc-appearance> (child is moved into the Classic thumbnail).
 */
export function tcApply(o) { // o omitted: read storage. Always validates, applies to <html>, returns {theme,mode,accent}. Self-contained (see tcBoot).
  var V = { theme: ['thermocline', 'classic'], mode: ['system', 'light', 'dark'], accent: ['crown', 'wing', 'gold', 'cheek', 'chestnut', 'plum', 'green', 'silver'] };
  var s = {}, r = document.documentElement, k, v;
  for (k in V) {
    v = o && o[k];
    if (!o) { try { v = localStorage.getItem('tc-' + k); } catch (e) { v = null; } }
    s[k] = V[k].indexOf(v) < 0 ? V[k][0] : v;
  }
  if (s.theme === 'classic') { r.removeAttribute('data-theme'); r.setAttribute('data-tc-classic', ''); }
  else { r.setAttribute('data-theme', 'thermocline'); r.removeAttribute('data-tc-classic'); }
  r.setAttribute('data-mode', s.mode); r.setAttribute('data-accent', s.accent);
  return s;
}
export const tcBoot = '(' + tcApply.toString() + ')();'; // inline-able prepaint source
export const tcBootScript = '<script>' + tcBoot + '</script>';
export const tcInlineBoot = (html) => html.replace('<!--TC_BOOT-->', tcBootScript);

const ACC = ['crown', 'wing', 'gold', 'cheek', 'chestnut', 'plum', 'green', 'silver'];
let nextID = 0;
const cap = (s) => s[0].toUpperCase() + s.slice(1);
const CSS = `tc-appearance{display:flex;flex-wrap:wrap;gap:12px 20px;color:var(--tc-text,CanvasText);font:.875rem/1.4 var(--tc-font-ui,system-ui,sans-serif);--_ln:var(--tc-line-strong,color-mix(in srgb,currentColor 30%,transparent));--_ac:var(--tc-lead,Highlight);--_fill:var(--tc-lead-fill,Highlight);--_on:var(--tc-on-lead-fill,HighlightText)}
tc-appearance .tcp-l{margin:0 0 6px;font:500 .6875rem/1.4 var(--tc-font-mono,ui-monospace,monospace);text-transform:uppercase;letter-spacing:.12em;opacity:.75}
tc-appearance .tcp-g{display:flex;flex-wrap:wrap;gap:8px;margin:0}
tc-appearance .tcp-o{position:relative;box-sizing:border-box;min-width:44px;min-height:44px;display:flex;flex-direction:column;align-items:center;gap:4px;padding:6px;border:2px solid var(--_ln);border-radius:12px;background:none;color:inherit;font:inherit;font-size:.75rem;cursor:pointer}
tc-appearance .tcp-o[aria-checked=true]{border-color:currentColor}
tc-appearance .tcp-check{display:none;position:absolute;top:-6px;right:-6px;width:18px;height:18px;border-radius:50%;background:var(--_fill);color:var(--_on);font:700 12px/18px system-ui,sans-serif;text-align:center}
tc-appearance .tcp-o[aria-checked=true] .tcp-check{display:block}
tc-appearance .tcp-o:focus-visible{outline:2px solid var(--_ac);outline-offset:2px}
tc-appearance .tcp-t{position:relative;display:block;width:56px;height:40px;border-radius:6px;overflow:hidden}
tc-appearance .tcp-m{--b:var(--tc-bg);--f:var(--tc-surface-2);--a:var(--tc-lead-fill);position:absolute;inset:0;background:var(--b)}
tc-appearance .tcp-m::before{content:"";position:absolute;left:6px;top:6px;width:50%;height:13px;border-radius:4px;background:var(--f);box-shadow:inset 0 0 0 1px var(--tc-line-strong,var(--_ln))}
tc-appearance .tcp-m::after{content:"";position:absolute;right:6px;bottom:7px;width:42%;height:10px;border-radius:8px;background:var(--a)}
tc-appearance .tcp-d{clip-path:polygon(100% 0,100% 100%,0 100%)}
tc-appearance .cl[data-theme=light]{--b:var(--tc-classic-light-bg,Canvas);--f:var(--tc-classic-light-fg,Field);--a:var(--tc-classic-light-accent,Highlight)}
tc-appearance .cl[data-theme=dark]{--b:var(--tc-classic-dark-bg,Canvas);--f:var(--tc-classic-dark-fg,Field);--a:var(--tc-classic-dark-accent,Highlight)}
tc-appearance .tcp-s{display:block;position:relative;width:28px;height:28px;border-radius:50%;overflow:hidden;box-shadow:0 0 0 1px var(--_ln)}
tc-appearance .tcp-s i{position:absolute;inset:0;background:var(--tc-lead-fill)}
tc-appearance .tcp-s i+i{clip-path:polygon(100% 0,100% 100%,0 100%)}
@media (forced-colors:active){tc-appearance .tcp-o[aria-checked=true]{border-color:Highlight}}`;

// One thumbnail: a light/dark pair. follow = tracks the current accent; split = diagonal (System); one = only that variant; classic = site-defined colours.
const mini = (v, o = {}) => `<span class="tcp-m${o.d ? ' tcp-d' : ''}${o.cl ? ' cl' : ''}" data-theme="${v}"${o.n ? '' : o.a ? ` data-accent="${o.a}"` : ' data-f'}${o.mm ? ' data-m' : ''}></span>`;
const thumb = (kind, o = {}) => `<span class="tcp-t">${kind === 'split' ? mini('light', o) + mini('dark', { ...o, d: 1 }) : mini(kind, o)}</span>`;

export class TcAppearance extends (globalThis.HTMLElement ?? class {}) {
  connectedCallback() {
    if (this.querySelector('.tcp-g')) return;
    if (!document.getElementById('tcp-css')) { const st = document.createElement('style'); st.id = 'tcp-css'; st.textContent = CSS; document.head.append(st); }
    const custom = this.querySelector('[slot=classic]');
    this.state = tcApply();
    const uid = ++nextID;
    const swatch = (a) => `<span class="tcp-s"><i data-theme="light" data-accent="${a}"></i><i data-theme="dark" data-accent="${a}"></i></span>`;
    const groups = [
      ['theme', 'Theme', [['thermocline', 'Thermocline', thumb('split')], ['classic', 'Classic', '<span class="tcp-t" data-cl></span>']]],
      ['mode', 'Mode', [['system', 'System', thumb('split', { mm: 1 })], ['light', 'Light', thumb('light', { mm: 1 })], ['dark', 'Dark', thumb('dark', { mm: 1 })]]],
      ['accent', 'Accent', ACC.map((a) => [a, cap(a), swatch(a)])],
    ];
    // innerHTML is safe here: template is built only from the constant tables above, no user input.
    this.innerHTML = groups.map(([k, label, opts]) => `<div class="tcp-group"><div class="tcp-l" id="tcp-${k}-${uid}">${label}</div><div class="tcp-g" role="radiogroup" aria-labelledby="tcp-${k}-${uid}" data-k="${k}">` +
      opts.map(([v, name, body]) => `<button type="button" class="tcp-o" role="radio" data-v="${v}"><span aria-hidden="true">${body}</span><span>${name}</span><span aria-hidden="true" class="tcp-check">✓</span></button>`).join('') + '</div></div>').join('');
    // Classic thumbnail: site slot or default light/dark split built from --tc-classic-* vars
    const cl = this.querySelector('[data-cl]');
    if (custom) cl.append(custom); else cl.innerHTML = thumb('split', { cl: 1, n: 1 }).replace(/^<span class="tcp-t">|<\/span>$/g, '');
    this.addEventListener('click', (e) => { const b = e.target.closest('.tcp-o'); if (b) this.set(b.parentNode.dataset.k, b.dataset.v, true); });
    this.addEventListener('keydown', (e) => {
      const b = e.target.closest('.tcp-o'); const d = { ArrowRight: 1, ArrowDown: 1, ArrowLeft: -1, ArrowUp: -1 }[e.key];
      if (!b || !(d || e.key === 'Home' || e.key === 'End')) return;
      e.preventDefault(); const all = [...b.parentNode.children]; const i = e.key === 'Home' ? 0 : e.key === 'End' ? all.length - 1 : (all.indexOf(b) + d + all.length) % all.length;
      all[i].focus(); all[i].click();
    });
    this.sync();
  }
  set(k, v, emit) {
    this.state = { ...this.state, [k]: v }; tcApply(this.state);
    try { localStorage.setItem('tc-' + k, v); } catch (e) { /* storage unavailable: still applied for this page */ }
    this.sync();
    if (emit) this.dispatchEvent(new CustomEvent('tc-appearance-change', { bubbles: true, detail: { ...this.state } }));
  }
  sync() {
    const s = this.state;
    this.querySelectorAll('.tcp-o').forEach((b) => { const on = s[b.parentNode.dataset.k] === b.dataset.v; b.setAttribute('aria-checked', on); b.tabIndex = on ? 0 : -1; });
    this.querySelectorAll('[data-f]').forEach((n) => n.setAttribute('data-accent', s.accent));
    this.querySelectorAll('[data-m]').forEach((n) => n.classList.toggle('cl', s.theme === 'classic'));
  }
}
if (globalThis.customElements && !customElements.get('tc-appearance')) customElements.define('tc-appearance', TcAppearance);
export const mountAppearance = (host) => host.appendChild(document.createElement('tc-appearance'));
