/*
 * Lyn browser runtime: the core every page with islands loads, one file that stays the same across pages and apps.
 *
 *  - __pe.php.*             PHP semantics compiled browser code relies on (PHP functions come with each page)
 *  - __pe.fn.*              file functions compiled to JS for markup
 *  - window.__lyn           island registry and hydration; the modules below add to it
 *
 * Modules plug in with __lyn.extend(name, factory); a page brings only those it uses (Lyn\Runtime\BrowserRuntime):
 *  - blocks, context, server  with the components that use them: markup built in the browser (__pe.h, lists),
 *                             context(), server function calls
 *  - nav, hmr                 as files of their own: navigation for 'spa' pages, hot reloading in development
 *
 * Errors in event handlers and bindings are reported with console.error and a "lyn:error" event on
 * window ({ detail: { error, component, where } }); they never stop the rest of the page from working.
 */
(function (global) {
  'use strict';

  const BOOL_ATTRS = new Set([
    'disabled', 'checked', 'selected', 'readonly', 'required',
    'multiple', 'hidden', 'open', 'autofocus', 'novalidate'
  ]);

  const registry = new Map();
  // Modules added with lyn.extend(), by name
  const modules = Object.create(null);

  // ---------------------------------------------------------------------------------------------
  // Error reporting

  function report(error, component, where) {
    if (typeof console !== 'undefined' && console.error) {
      console.error('[Lyn] ' + (component ? '<' + component + '> ' : '') + where + ' failed:', error);
    }
    try {
      if (typeof global.dispatchEvent === 'function' && typeof global.CustomEvent === 'function') {
        global.dispatchEvent(new global.CustomEvent('lyn:error', { detail: { error, component, where } }));
      }
    } catch (_) { /* reporting must never throw */ }
  }

  function runHandler(fn, args, component, where) {
    try {
      const result = fn.apply(null, args);
      if (result && typeof result.then === 'function') {
        result.then(null, (err) => report(err, component, where));
      }
      return result;
    } catch (err) {
      report(err, component, where);
      return undefined;
    }
  }

  // ---------------------------------------------------------------------------------------------
  // onMount: runs once when an element appears; a function it returns runs when the element goes away

  const mounted = new Set();

  function mount(el, fn, key) {
    const k = key || 'mount';
    const seen = el.__lynMounted || (el.__lynMounted = new Set());
    if (seen.has(k)) return;
    seen.add(k);
    const keep = (cleanup) => {
      if (typeof cleanup !== 'function') return;
      (el.__lynCleanups || (el.__lynCleanups = [])).push(cleanup);
      mounted.add(el);
    };
    const result = fn(el);
    if (result && typeof result.then === 'function') result.then(keep, () => {}); else keep(result);
  }

  /** Runs the cleanups of root and the elements inside it (removed by a re-render or a page swap). */
  function unmount(root) {
    if (mounted.size === 0) return;
    for (const el of Array.from(mounted)) {
      let n = el;
      while (n && n !== root) n = n.parentNode;
      if (!n) continue;
      mounted.delete(el);
      const cleanups = el.__lynCleanups;
      el.__lynCleanups = null;
      for (const cleanup of cleanups) {
        try {
          cleanup();
        } catch (err) {
          report(err, null, 'onMount cleanup');
        }
      }
    }
  }

  // ---------------------------------------------------------------------------------------------
  // Attributes

  /**
   * The URL navigate() may go to, or null (reported) when its scheme could run script (javascript:, data:...). With
   * sameOrigin (what Page->redirect() asks for unless allow_external => 1), only one on this page's origin: a
   * Page->redirect($next) with a next= from a link someone sent is no open redirect, as on the server.
   */
  function pageUrl(href, sameOrigin) {
    const url = new URL(href, global.location.href);
    if (sameOrigin && url.origin !== global.location.origin) {
      report(new Error('Page->redirect: refusing external URL (' + url.origin + '); pass allow_external => 1 to allow it'), null, 'navigate()');
      return null;
    }
    if (safeUrl(url.href) === url.href) return url;
    report(new Error('a ' + url.protocol + ' URL is not a page to go to'), null, 'navigate()');
    return null;
  }

  // URL-bearing attributes never receive script-capable schemes (javascript:, vbscript:, non-image data:)
  const URL_ATTRS = new Set(['href', 'src', 'action', 'formaction', 'xlink:href', 'poster', 'cite', 'background', 'data', 'codebase', 'manifest', 'ping']);
  function safeUrl(value) {
    const s = String(value);
    const probe = s.replace(/[\u0000-\u0020\u007f-\u00a0]+/g, '').toLowerCase();
    if (/^(?:javascript|vbscript|livescript):/.test(probe)) return 'about:blank#blocked';
    if (/^data:/.test(probe) && !/^data:image\/(?:png|gif|jpe?g|webp|avif|bmp|x-icon);/.test(probe)) return 'about:blank#blocked';
    return s;
  }
  // srcset: each "url [descriptor]" candidate gets the same check. Split as the server does (_lyn_safe_srcset) and as
  // browsers do: a URL runs to the next space (a data: URL has commas of its own) unless it ends in a comma.
  function safeSrcset(value) {
    const s = String(value);
    const out = [];
    const next = /[\s,]*([^\s,]\S*)/y;
    const descriptor = /\s+([^,\s][^,]*)/y;
    let m;
    while ((m = next.exec(s))) {
      let url = m[1];
      let d = '';
      const first = /^data:/i.test(url) ? null : /^([^,]+),/.exec(url);
      if (first) { // a.png,b.png 2x: browsers read one URL there, people mean two
        next.lastIndex -= url.length - first[1].length;
        url = first[1];
      } else if (url.endsWith(',')) {
        url = url.replace(/,+$/, '');
      } else {
        descriptor.lastIndex = next.lastIndex;
        const dm = descriptor.exec(s);
        if (dm) {
          d = ' ' + dm[1].trim();
          next.lastIndex = descriptor.lastIndex;
        }
      }
      out.push(safeUrl(url) + d);
    }
    return out.join(', ');
  }

  /** A ; { or } in a style value stays part of it (as Lyn::Runtime::Helpers::_lyn_css_escape). */
  function cssEscape(css) {
    return css.replace(/\\[\s\S]?|[;{}]/g, (m) => (m.length === 2 ? m : '\\' + m));
  }

  function applyAttr(el, name, val) {
    const attrName = name === 'className' ? 'class' : (name === 'htmlFor' ? 'for' : name);
    const lower = attrName.toLowerCase();

    // html={...}: trusted HTML as the element's content. data-pe-html marks it, so that island markers inside it
    // are never taken for the page's own (see hydrateIsland)
    if (attrName === 'html') {
      const next = val === null || val === undefined || val === false ? '' : php.strval(val);
      if (el.__lynHtml !== next) {
        el.setAttribute('data-pe-html', '');
        el.innerHTML = next;
        el.__lynHtml = next;
      }
      return;
    }

    if (attrName === 'value' && 'value' in el) {
      const next = val === null || val === undefined || val === false ? '' : php.strval(val);
      if (el.value !== next) {
        el.value = next;
      }
      return;
    }

    if (attrName === 'checked' && 'checked' in el) {
      el.checked = php.bool(val);
      return;
    }

    if (BOOL_ATTRS.has(lower)) {
      const boolVal = php.bool(val);
      if (lower in el) {
        el[lower] = boolVal;
      }
      if (boolVal) {
        el.setAttribute(attrName, '');
      } else {
        el.removeAttribute(attrName);
      }
      return;
    }

    if (attrName === 'style') {
      if (val && typeof val === 'object') {
        // As the server writes a style hash (Lyn::Runtime::Helpers::_lyn_render_attr): its keys sorted (a Perl
        // hash has no order of its own), camelCase ones in kebab-case, "prop: value" pairs joined by "; "
        const r = raw(val);
        el.setAttribute('style', ownKeys(r).sort().map((k) => [k, r[k]])
          .filter(([, v]) => v !== null && v !== undefined && v !== false)
          .map(([k, v]) => cssEscape(k.replace(/[A-Z]/g, (c) => '-' + c.toLowerCase())) + ': ' + cssEscape(php.strval(v))).join('; '));
      } else if (val === null || val === undefined || val === false) {
        el.removeAttribute('style');
      } else {
        el.setAttribute('style', php.strval(val));
      }
      return;
    }

    if (attrName === 'class') {
      let cls;
      if (Array.isArray(val)) {
        cls = val.filter((v) => php.bool(v)).map(php.strval).join(' ');
      } else if (val && typeof val === 'object') {
        cls = ownKeys(raw(val)).map((k) => [k, raw(val)[k]]).filter(([, v]) => php.bool(v)).map(([k, v]) => (/^\d+$/.test(k) ? php.strval(v) : k)).join(' ');
      } else {
        cls = val === null || val === undefined || val === false ? '' : php.strval(val);
      }
      if (cls === '') {
        el.removeAttribute('class');
      } else if (typeof el.className === 'string') {
        el.className = cls;
      } else {
        el.setAttribute('class', cls);
      }
      return;
    }

    // Inline handlers and srcdoc run script or render markup: never bound from data (event props such as
    // onClick={...} are compiled to listeners and never reach here)
    if (/^on/.test(lower) || lower === 'srcdoc') return;

    if (val === null || val === undefined || val === false) {
      el.removeAttribute(attrName);
    } else if (val === true) {
      el.setAttribute(attrName, '');
    } else if (lower === 'srcset' || lower === 'imagesrcset') {
      el.setAttribute(attrName, safeSrcset(php.strval(val)));
    } else if (URL_ATTRS.has(lower)) {
      el.setAttribute(attrName, safeUrl(php.strval(val)));
    } else {
      el.setAttribute(attrName, php.strval(val));
    }
  }

  // ---------------------------------------------------------------------------------------------
  // Reactive Page::* helpers (title, head, redirect)

  function escCss(v) {
    return global.CSS && CSS.escape ? CSS.escape(v) : v;
  }

  function headKey(el) {
    const tag = el.tagName.toLowerCase();
    if (tag === 'meta') {
      const name = el.getAttribute('name');
      if (name) return 'meta[name="' + escCss(name) + '"]';
      const prop = el.getAttribute('property');
      if (prop) return 'meta[property="' + escCss(prop) + '"]';
    }
    if (tag === 'link') {
      const rel = (el.getAttribute('rel') || '').toLowerCase();
      if (rel === 'canonical' || rel === 'icon' || rel === 'shortcut icon') {
        return 'link[rel="' + rel + '"]';
      }
    }
    return null;
  }

  function syncHeadEl(dst, src) {
    const keep = new Set();
    for (const attr of Array.from(src.attributes)) {
      keep.add(attr.name);
      dst.setAttribute(attr.name, attr.value);
    }
    for (const attr of Array.from(dst.attributes)) {
      if (!keep.has(attr.name)) dst.removeAttribute(attr.name);
    }
  }

  function parseHead(str) {
    if (str === '') return [];
    const parsed = lyn.parseHtml('<!doctype html><html><head>' + str + '</head><body></body></html>');
    return parsed && parsed.head ? Array.from(parsed.head.children) : [];
  }

  function headStr(html) {
    return html === null || html === undefined || html === false ? '' : php.strval(html).trim();
  }

  function applyHead(html, slot) {
    const head = document.head;
    if (!head) return;
    const str = headStr(html);
    if (slot && slot.html === str) return;
    const prev = slot ? slot.nodes : [];
    const next = [];
    for (const item of parseHead(str)) {
      const key = headKey(item);
      const existing = key ? head.querySelector(key) : null;
      if (existing) {
        syncHeadEl(existing, item);
        next.push(existing);
      } else {
        const clone = item.cloneNode(true);
        head.appendChild(clone);
        next.push(clone);
      }
    }
    if (slot) {
      for (const old of prev) {
        if (next.indexOf(old) < 0 && old.parentNode === head) head.removeChild(old);
      }
      slot.nodes = next;
      slot.html = str;
    }
  }

  function seedHead(html, slot) {
    const head = document.head;
    if (!head) return;
    const str = headStr(html);
    slot.html = str;
    for (const item of parseHead(str)) {
      const key = headKey(item);
      const existing = key
        ? head.querySelector(key)
        : Array.from(head.children).find((c) => c.outerHTML === item.outerHTML);
      if (existing) slot.nodes.push(existing);
    }
  }

  // ---------------------------------------------------------------------------------------------
  // PHP semantics

  // Keys are the array's own: '__proto__', 'constructor' and 'prototype' are read only when they are own
  // properties and written as own properties, so data can never reach Object.prototype (prototype pollution)
  const hasOwn = (o, k) => Object.prototype.hasOwnProperty.call(o, k);
  const UNSAFE_KEY = (k) => k === '__proto__' || k === 'constructor' || k === 'prototype';
  // Key order. A Perl hash has no order of its own (each process orders its keys differently), so in the browser a
  // hash keeps the order its keys came in: the order of the server's JSON, then the order they were added. A JS
  // object would list its integer-like keys ('0', '10') first, in ascending order, then its other keys in the order
  // they were added: {"b":1,"10":2,"2":3} would loop as 2, 10, b. A hash given an integer key out of that order
  // carries its real order in ORDER, a Map of its keys (as strings) kept by setKey() and delKey(), and ownKeys()
  // lists them by it. ORDER is a non-enumerable symbol: JSON.stringify, Object.keys and spreads don't see it, which
  // is why hashes are read, copied and serialized here, with ownKeys(), copy() and toJson().
  const ORDER = Symbol('lyn.order');
  const INDEX_KEY = /^(0|[1-9]\d*)$/;
  /** Whether JS files key k (a string) among an object's integer keys, ahead of the others. */
  const isIndexKey = (k) => INDEX_KEY.test(k) && (k.length < 10 || Number(k) < 4294967295);
  const hide = (obj, sym, value) => Object.defineProperty(obj, sym, { value, writable: true, configurable: true, enumerable: false });

  /** An object's own keys (strings), in the order they were added. */
  function ownKeys(obj) {
    const order = obj[ORDER];
    if (!order) return Object.keys(obj);
    const out = [];
    for (const k of order.keys()) if (hasOwn(obj, k)) out.push(k);
    const all = Object.keys(obj);
    if (all.length !== out.length) {
      for (const k of all) if (!order.has(k)) out.push(k); // keys written past setKey() go last
    }
    return out;
  }

  /** Before obj gets the new key k: records where it goes, when JS would put it elsewhere. */
  function track(obj, k) {
    let order = obj[ORDER];
    if (order) {
      order.delete(k); // one deleted past delKey(): added again, it goes last
      order.set(k, 1);
      return;
    }
    if (!isIndexKey(k)) return; // a string key goes last in JS too
    const keys = Object.keys(obj);
    if (keys.length === 0 || (isIndexKey(keys[keys.length - 1]) && Number(keys[keys.length - 1]) < Number(k))) {
      if (keys.length < 8) return; // still in JS's order; past a few keys, record the order from now on (it's cheaper than looking each time)
    }
    order = new Map();
    for (const x of keys) order.set(x, 1);
    order.set(k, 1);
    hide(obj, ORDER, order);
  }

  /** obj[key] = value for a hash: '__proto__', 'constructor' and 'prototype' are keys like any other. */
  function setKey(obj, key, value) {
    if (typeof key !== 'symbol' && !Array.isArray(obj) && !hasOwn(obj, key)) track(obj, String(key));
    if (UNSAFE_KEY(key)) Object.defineProperty(obj, key, { value, writable: true, enumerable: true, configurable: true });
    else obj[key] = value;
  }

  /** delete obj[key], for a hash: the key leaves its place in the order too. */
  function delKey(obj, key) {
    const order = obj[ORDER];
    if (order) order.delete(String(key));
    return delete obj[key];
  }

  /** A new object with [key, value] pairs, in their order (a key given twice keeps its first place). */
  function orderedObject(pairs) {
    const out = {};
    for (const [k, v] of pairs) setKey(out, k, v);
    return out;
  }

  const LONE_SURROGATE = /[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]/g;
  /** v as JSON, objects' keys in their order (see ORDER). replacer as JSON.stringify's, applied first. */
  function toJson(v, space, replacer) {
    return JSON.stringify(v, function (k, x) {
      if (replacer) x = replacer.call(this, k, x);
      // A lone surrogate (half of a UTF-16 pair: a string cut in the middle of an emoji) can't be UTF-8: the
      // server gets U+FFFD in its place
      if (typeof x === 'string') return x.replace(LONE_SURROGATE, '\uFFFD');
      if (x === null || typeof x !== 'object' || Array.isArray(x)) return x;
      const r = raw(x);
      // JSON.stringify lists a proxy's keys from its ownKeys trap
      return r[ORDER] ? new Proxy(r, { ownKeys: () => ownKeys(r) }) : x;
    }, space);
  }

  // JSON.parse files an object's integer keys first, losing the order the server wrote them in. When there may be
  // such keys, they are marked first (a \u0000 in front, which keeps them strings, so in their place; keys that
  // already start with \u0000 get one more), then the objects that had them are rebuilt in that order.
  const INDEX_KEY_IN_JSON = /"(?:0|[1-9]\d*)"\s*:/;
  /** JSON.parse(text), keeping each object's keys in the order the text has them. */
  function parseJson(text) {
    if (typeof text !== 'string' || !INDEX_KEY_IN_JSON.test(text)) return JSON.parse(text);
    return unmark(JSON.parse(markKeys(text)));
  }

  /** text with a \u0000 in front of each key that is an integer or starts with \u0000 (a scan: strings are skipped whole). */
  function markKeys(text) {
    let out = '';
    let last = 0;
    let i = text.indexOf('"');
    while (i !== -1) {
      let j = i;
      for (;;) {
        j = text.indexOf('"', j + 1);
        if (j === -1) return text; // not JSON: JSON.parse says so
        let b = j - 1;
        while (text.charCodeAt(b) === 92) b--;
        if ((j - 1 - b) % 2 === 0) break; // after an even number of backslashes: the string's end
      }
      let k = j + 1;
      let c = text.charCodeAt(k);
      while (c === 32 || c === 10 || c === 13 || c === 9) c = text.charCodeAt(++k);
      if (c === 58) { // a key
        const f = text.charCodeAt(i + 1);
        let mark = false;
        if (f >= 48 && f <= 57) {
          mark = f !== 48 || j === i + 2; // digits, without a leading 0
          for (let p = i + 2; mark && p < j; p++) {
            const d = text.charCodeAt(p);
            mark = d >= 48 && d <= 57;
          }
        } else if (f === 92) {
          mark = text.startsWith('\\u0000', i + 1);
        }
        if (mark) {
          out += text.slice(last, i + 1) + '\\u0000';
          last = i + 1;
        }
      }
      i = text.indexOf('"', j + 1);
    }
    return last === 0 ? text : out + text.slice(last);
  }

  /** parseJson()'s second step: v with its objects' marked keys unmarked, in their order. */
  function unmark(v) {
    if (v === null || typeof v !== 'object') return v;
    if (Array.isArray(v)) {
      for (let i = 0; i < v.length; i++) {
        const x = v[i];
        if (x !== null && typeof x === 'object') v[i] = unmark(x);
      }
      return v;
    }
    let marks = false;
    for (const k in v) {
      if (k.charCodeAt(0) === 0) marks = true;
      const x = v[k];
      if (x !== null && typeof x === 'object') v[k] = unmark(x);
    }
    if (!marks) return v;
    const out = {};
    for (const k of Object.keys(v)) setKey(out, k.charCodeAt(0) === 0 ? k.slice(1) : k, v[k]);
    return out;
  }


  function isPlainObject(v) {
    if (v === null || typeof v !== 'object' || Array.isArray(v)) return false;
    if (v.constructor === Object) return true;
    const proto = Object.getPrototypeOf(v);
    return proto === Object.prototype || proto === null;
  }

  function isArrayLike(v) {
    return Array.isArray(v) || isPlainObject(v);
  }

  function typeName(v) {
    if (v === null || v === undefined) return 'null';
    if (typeof v === 'boolean') return 'bool';
    if (typeof v === 'number') return Number.isInteger(v) ? 'int' : 'float';
    if (typeof v === 'string') return 'string';
    if (isArrayLike(v)) return 'array';
    return typeof v;
  }

  const NUMERIC_RE = /^[ \t\n\r\v\f]*[+-]?(\d+(\.\d*)?|\.\d+)([eE][+-]?\d+)?[ \t\n\r\v\f]*$/;
  const LEADING_NUMERIC_RE = /^[ \t\n\r\v\f]*[+-]?(\d+(\.\d*)?|\.\d+)([eE][+-]?\d+)?/;

  function isNumericString(s) {
    return typeof s === 'string' && NUMERIC_RE.test(s);
  }

  /** An array key for a JS one: '10' and '-3' are the integers 10 and -3; '010', '1.5' and 'a' stay strings. */
  const phpKey = (k) => (/^(0|-?[1-9]\d*)$/.test(k) && Number.isSafeInteger(Number(k)) ? Number(k) : k);

  function keysOf(v) {
    const r = raw(v);
    if (Array.isArray(r)) {
      const keys = [];
      r.forEach((_, i) => keys.push(i));
      return keys;
    }
    return ownKeys(r).map(phpKey);
  }

  function valuesOf(v) {
    if (v === null || v === undefined) return [];
    const r = raw(v);
    if (Array.isArray(r)) {
      return r.length === Object.keys(r).length ? r.slice() : Object.values(r);
    }
    if (isPlainObject(r)) return r[ORDER] ? ownKeys(r).map((k) => r[k]) : Object.values(r);
    return [];
  }

  function entriesOf(v) {
    if (v === null || v === undefined) return [];
    const r = raw(v);
    if (Array.isArray(r)) {
      const out = new Array(r.length);
      for (let i = 0; i < r.length; i++) out[i] = [i, r[i]];
      return out;
    }
    if (isPlainObject(r)) {
      return ownKeys(r).map((k) => [phpKey(k), r[k]]);
    }
    return [];
  }

  function fromEntries(entries, preserveKeys) {
    if (!preserveKeys) return entries.map(([, v]) => v);
    const isList = entries.every(([k], i) => k === i);
    if (isList) return entries.map(([, v]) => v);
    return orderedObject(entries);
  }

  // A number as Perl writes it ("$n"), so text the browser renders reads as the server's: Inf, -Inf, NaN; a whole
  // number in full (an integer is an IV on the server, written in full; the browser can't tell it from a float);
  // anything else with 15 significant digits (%.15g), so 0.1 + 0.2 is "0.3", 1/3 "0.333333333333333", in exponent
  // form below 0.0001 and from 1e15 on ("1e-05", "1.5e+20")
  function formatFloat(v) {
    if (Number.isNaN(v)) return 'NaN';
    if (v === Infinity) return 'Inf';
    if (v === -Infinity) return '-Inf';
    if (Number.isSafeInteger(v)) return String(v === 0 ? 0 : v); // (-0 is "0")
    let [mant, e] = v.toExponential(14).split('e');
    let exp = Number(e);
    // JS rounds a half-way value up, Perl's "%.15g" to even: 100000000000000.5 is "100000000000000". It is a tie
    // only when v's exact value has 16 digits, the last a 5
    if (v.toExponential(15).split('e')[0].endsWith('5')) {
      const [digits, x] = exactDigits(v);
      if (digits.length === 16) {
        let keep = digits.slice(0, 15);
        exp = x;
        if (Number(keep[14]) % 2 === 1) {
          keep = (BigInt(keep) + 1n).toString();
          if (keep.length > 15) [keep, exp] = [keep.slice(0, 15), x + 1];
        }
        mant = (v < 0 ? '-' : '') + keep[0] + '.' + keep.slice(1);
      }
    }
    if (exp >= -4 && exp < 15) return String(Number(mant + 'e' + exp));
    return mant.replace(/\.?0+$/, '') + 'e' + (exp < 0 ? '-' : '+') + String(Math.abs(exp)).padStart(2, '0');
  }

  /** v's significant decimal digits, exactly (a double is a binary fraction: its decimal ends), and the first one's exponent. */
  function exactDigits(v) {
    const dv = new DataView(new ArrayBuffer(8));
    dv.setFloat64(0, Math.abs(v));
    const hi = dv.getUint32(0);
    const eb = (hi >>> 20) & 0x7ff;
    let m = (BigInt(hi & 0xfffff) << 32n) | BigInt(dv.getUint32(4));
    let e = -1074;
    if (eb) {
      m |= 1n << 52n;
      e = eb - 1075;
    }
    const s = e >= 0 ? (m << BigInt(e)).toString() : (m * 5n ** BigInt(-e)).toString();
    return [s.replace(/0+$/, ''), s.length - 1 + (e < 0 ? e : 0)];
  }

  function utf8Length(s) {
    let n = 0;
    for (const ch of s) {
      const c = ch.codePointAt(0);
      n += c < 0x80 ? 1 : c < 0x800 ? 2 : c < 0x10000 ? 3 : 4;
    }
    return n;
  }

  function toNumber(v, op) {
    if (typeof v === 'number') return v;
    if (v === null || v === undefined || v === false) return 0;
    if (v === true) return 1;
    if (typeof v === 'string') {
      if (NUMERIC_RE.test(v)) return Number(v.trim());
      const m = v.match(LEADING_NUMERIC_RE);
      if (m) return Number(m[0].trim());
      throw new TypeError('Unsupported operand types: non-numeric string "' + v + '"' + (op ? ' ' + op + ' number' : ''));
    }
    throw new TypeError('Unsupported operand types: ' + typeName(v) + (op ? ' ' + op + ' number' : ''));
  }

  const php = {
    // --- conversion and comparison (used by compiled operators)
    bool(v) {
      if (v === null || v === undefined || v === false) return false;
      if (v === true) return true;
      if (typeof v === 'number') return v !== 0;
      if (typeof v === 'string') return v !== '' && v !== '0';
      const r = raw(v);
      if (Array.isArray(r)) return r.length > 0;
      if (isPlainObject(r)) {
        for (const k in r) return true;
        return false;
      }
      return true;
    },
    strval(v) {
      if (typeof v === 'string') return v;
      if (v === null || v === undefined || v === false) return '';
      if (v === true) return '1';
      if (typeof v === 'number') return formatFloat(v);
      if (isArrayLike(v)) return 'Array';
      return String(v);
    },
    intval(v, base) {
      if (typeof v === 'number') return Number.isFinite(v) ? Math.trunc(v) : 0;
      if (typeof v === 'string') {
        const b = base === undefined ? 10 : base;
        let s = v.trim();
        if (b === 10) {
          const m = s.match(LEADING_NUMERIC_RE);
          return m ? Math.trunc(Number(m[0])) : 0;
        }
        // Prefixes as PHP reads them: 0x with base 16, 0b with base 2, and with base 0 those and a leading 0 (octal)
        let radix = b;
        if ((b === 0 || b === 16) && /^[+-]?0x/i.test(s)) { s = s.replace(/0x/i, ''); radix = 16; }
        else if ((b === 0 || b === 2) && /^[+-]?0b/i.test(s)) { s = s.replace(/0b/i, ''); radix = 2; }
        else if (b === 0) radix = /^[+-]?0/.test(s) ? 8 : 10;
        const n = parseInt(s, radix);
        return n || 0; // not NaN or -0
      }
      if (v === true) return 1;
      if (isArrayLike(v)) return php.bool(v) ? 1 : 0;
      return 0;
    },
    floatval(v) {
      if (typeof v === 'number') return v;
      if (typeof v === 'string') {
        const m = v.match(LEADING_NUMERIC_RE);
        return m ? Number(m[0].trim()) : 0;
      }
      return php.intval(v);
    },
    boolval(v) { return php.bool(v); },
    toArray(v) {
      if (v === null || v === undefined) return [];
      if (isArrayLike(v)) return v;
      return [v];
    },
    add(a, b) {
      if (typeof a === 'number' && typeof b === 'number') return a + b;
      if (isArrayLike(a) && isArrayLike(b)) {
        if (Array.isArray(a) && Array.isArray(b)) return a.length >= b.length ? a.slice() : a.concat(b.slice(a.length));
        const out = orderedObject(entriesOf(a));
        for (const [k, v] of entriesOf(b)) {
          if (!hasOwn(out, k)) setKey(out, k, v);
        }
        return out;
      }
      return toNumber(a, '+') + toNumber(b, '+');
    },
    eq(a, b) {
      if (a === undefined) a = null;
      if (b === undefined) b = null;
      if (a === b) return true;
      const ta = typeName(a);
      const tb = typeName(b);
      if (ta === 'null' && tb === 'string') return b === '';
      if (tb === 'null' && ta === 'string') return a === '';
      if (ta === 'bool' || tb === 'bool' || ta === 'null' || tb === 'null') return php.bool(a) === php.bool(b);
      const na = ta === 'int' || ta === 'float';
      const nb = tb === 'int' || tb === 'float';
      if (na && nb) return a === b;
      if (na && tb === 'string') return isNumericString(b) ? a === Number(b.trim()) : php.strval(a) === b;
      if (nb && ta === 'string') return isNumericString(a) ? b === Number(a.trim()) : php.strval(b) === a;
      if (ta === 'string' && tb === 'string') {
        return isNumericString(a) && isNumericString(b) ? Number(a.trim()) === Number(b.trim()) : false;
      }
      if (ta === 'array' && tb === 'array') {
        const ea = entriesOf(a);
        const eb = new Map(entriesOf(b).map(([k, v]) => [String(k), v]));
        if (ea.length !== eb.size) return false;
        return ea.every(([k, v]) => eb.has(String(k)) && php.eq(v, eb.get(String(k))));
      }
      return false;
    },
    same(a, b) {
      if (a === b) return true;
      if (a === undefined) a = null;
      if (b === undefined) b = null;
      if (a === b) return true;
      if (typeof a !== 'object' || typeof b !== 'object' || a === null || b === null) return false;
      if (isArrayLike(a) && isArrayLike(b)) {
        const ea = entriesOf(a);
        const eb = entriesOf(b);
        if (ea.length !== eb.length) return false;
        return ea.every(([k, v], i) => String(k) === String(eb[i][0]) && php.same(v, eb[i][1]));
      }
      return false;
    },
    cmp(a, b) {
      if (a === undefined) a = null;
      if (b === undefined) b = null;
      const sign = (x) => (x < 0 ? -1 : x > 0 ? 1 : 0);
      const ta = typeName(a);
      const tb = typeName(b);
      if (ta === 'null' && tb === 'string') return b === '' ? 0 : -1;
      if (tb === 'null' && ta === 'string') return a === '' ? 0 : 1;
      if (ta === 'bool' || tb === 'bool' || ta === 'null' || tb === 'null') return sign(Number(php.bool(a)) - Number(php.bool(b)));
      const na = ta === 'int' || ta === 'float';
      const nb = tb === 'int' || tb === 'float';
      if (na && nb) return sign(a - b);
      if (na && tb === 'string') return isNumericString(b) ? sign(a - Number(b.trim())) : (php.strval(a) < b ? -1 : php.strval(a) > b ? 1 : 0);
      if (nb && ta === 'string') return isNumericString(a) ? sign(Number(a.trim()) - b) : (a < php.strval(b) ? -1 : a > php.strval(b) ? 1 : 0);
      if (ta === 'string' && tb === 'string') {
        if (isNumericString(a) && isNumericString(b)) return sign(Number(a.trim()) - Number(b.trim()));
        return a < b ? -1 : a > b ? 1 : 0;
      }
      if (ta === 'array' && tb === 'array') {
        const ea = entriesOf(a);
        const eb = new Map(entriesOf(b).map(([k, v]) => [String(k), v]));
        if (ea.length !== eb.size) return sign(ea.length - eb.size);
        for (const [k, v] of ea) {
          if (!eb.has(String(k))) return 1;
          const c = php.cmp(v, eb.get(String(k)));
          if (c !== 0) return c;
        }
        return 0;
      }
      if (ta === 'array') return 1;
      if (tb === 'array') return -1;
      return 0;
    },
    elvis(a, fallback) { return php.bool(a) ? a : fallback(); },
    // PHP arrays are values: assigning one copies it, so changing the copy leaves the original alone
    copy(v) {
      if (v === null || typeof v !== 'object') return v;
      v = raw(v); // copy state's own objects, without wrapping each one in a proxy on the way
      if (Array.isArray(v)) {
        const len = v.length;
        const out = new Array(len);
        for (let i = 0; i < len; i++) {
          const x = v[i];
          out[i] = x !== null && typeof x === 'object' ? php.copy(x) : x;
        }
        return out;
      }
      if (isPlainObject(v)) {
        const out = {};
        const keys = ownKeys(v);
        if (v[ORDER]) hide(out, ORDER, new Map(keys.map((k) => [k, 1])));
        for (const k of keys) {
          const x = v[k];
          if (UNSAFE_KEY(k)) setKey(out, k, x !== null && typeof x === 'object' ? php.copy(x) : x);
          else out[k] = x !== null && typeof x === 'object' ? php.copy(x) : x;
        }
        return out;
      }
      return v;
    },
    // $local[] = $value: in place when the array is a list (the compiler uses it only for a function's own variables)
    push(arr, value) {
      if (Array.isArray(arr)) {
        arr.push(value);
        return arr;
      }
      return php.append(arr, value);
    },
    append(arr, value) {
      if (arr === null || arr === undefined) return [value];
      const r = raw(arr);
      if (Array.isArray(r)) return r.concat([value]);
      if (isPlainObject(r)) {
        const ints = Object.keys(r).filter((k) => /^(0|-?[1-9]\d*)$/.test(k)).map(Number);
        const next = ints.length ? Math.max(...ints) + 1 : 0;
        const out = php.copy(r);
        setKey(out, next, value);
        return out;
      }
      throw new TypeError('Cannot use [] on a value of type ' + typeName(arr));
    },
    // $a[k1][k2]... = value on a function's own array (onlyIfNull: ??=). A list takes a key at or below its
    // length; any other key (a string, or one past its end) turns it into a map, as PHP's arrays work. Returns the
    // array, which is a new object when the outermost list became a map.
    put(root, keys, value, onlyIfNull) {
      const set = (obj, i) => {
        if (obj === null || obj === undefined) obj = [];
        if (typeof obj !== 'object') throw new TypeError('Cannot use a scalar value as an array');
        // PHP's keys: true is 1, false is 0, null is ''
        const key = keys[i] === true ? 1 : keys[i] === false ? 0 : (keys[i] === null || keys[i] === undefined ? '' : keys[i]);
        const last = i === keys.length - 1;
        const cur = hasOwn(obj, key) ? obj[key] : undefined;
        if (last && onlyIfNull && cur !== null && cur !== undefined) return obj;
        const v = last ? value : set(cur, i + 1);
        if (Array.isArray(obj)) {
          const k = typeof key === 'number' ? key : (INDEX.test(String(key)) ? Number(key) : -1);
          if (Number.isInteger(k) && k >= 0 && k <= obj.length) {
            obj[k] = v;
            return obj;
          }
          const map = orderedObject(entriesOf(obj));
          setKey(map, key, v);
          return map;
        }
        setKey(obj, key, v);
        return obj;
      };
      return set(root, 0);
    },
    // The array without obj[key]. A list stays a list when its last item goes; otherwise it becomes a map
    // with its other keys, as in PHP ([2, 1] without key 0 is [1 => 1], not [null, 1])
    unset(obj, key) {
      if (obj === null || typeof obj !== 'object') return obj;
      if (Array.isArray(obj)) {
        const k = String(key);
        if (!INDEX.test(k) || Number(k) >= obj.length) return obj;
        if (Number(k) === obj.length - 1) return obj.slice(0, -1);
        const map = {};
        obj.forEach((v, i) => { if (i !== Number(k)) map[i] = v; });
        return map;
      }
      const r = raw(obj);
      if (r !== obj) delete obj[key]; // through state's proxy, which re-renders
      else delKey(r, key);
      return obj;
    },
    entries: entriesOf,
    values: valuesOf,
    keys: keysOf,
    // For the other modules and the language runtime (runtime/perl.js): hashes in their order (see ORDER)
    ownKeys: (obj) => ownKeys(raw(obj)),
    // (through state's proxy, whose traps keep the order, so the change re-renders)
    setKey: (obj, key, value) => { if (raw(obj) !== obj) obj[key] = value; else setKey(obj, key, value); },
    delKey: (obj, key) => (raw(obj) !== obj ? delete obj[key] : delKey(obj, key)),
    object: orderedObject,
    raw: (v) => raw(v), // (the object a state proxy wraps)
    json: toJson,
    parseJson,
    raise(error) { throw error; },
    unhandledMatch(v) {
      const err = new Error('Unhandled match case ' + JSON.stringify(v));
      err.name = 'UnhandledMatchError';
      throw err;
    },
  };

  // PHP functions (strlen, array_map, ...) aren't defined here: each page brings the ones its components call,
  // from runtime/php.js, by calling php.extend() before its components (see Lyn\Runtime\BrowserFunctions).
  // Functions already defined are kept, so pages, hot reloads and navigations can bring them again.
  php.extend = (factory) => {
    const defs = factory({ php, global, entriesOf, fromEntries, isArrayLike, isNumericString, isPlainObject, keysOf, raw, setKey, toNumber, typeName, utf8Length, valuesOf, ownKeys, delKey, orderedObject, toJson, parseJson, ORDER, hide });
    for (const name of Object.keys(defs)) if (!(name in php)) php[name] = defs[name];
  };

  // ---------------------------------------------------------------------------------------------
  // Reactive state

  /** Wraps state so any change, however deeply nested, schedules one re-render. */
  // Every proxy reactive() made: another island's (or a context's) proxy is used as it is, so changes made
  // through it notify its owner
  // (proxy => the raw object it wraps)
  const allProxies = new WeakMap();
  /** The object a state proxy wraps (anything else as it is): read it without the proxy's bookkeeping. */
  const raw = (v) => (v !== null && typeof v === 'object' && allProxies.get(v)) || v;

  // When state objects last changed, so a list can keep the rows whose item didn't (see blocks.js): each change
  // ticks the clock and stamps the object written and the ones it was reached through, and their proxies (markup
  // reads shared state through them), so a list asks once per row (object => tick)
  let clock = 0;
  const stamps = new WeakMap();
  const parentOf = new WeakMap(); // raw object => the raw object it was last read from
  function stamp(obj, proxies) {
    clock++;
    for (let o = obj; o !== undefined && stamps.get(o) !== clock; o = parentOf.get(o)) {
      stamps.set(o, clock);
      const proxy = proxies.get(o); // (each object on the way has one: it was reached through it)
      if (proxy !== undefined) stamps.set(proxy, clock);
    }
  }
  /** The clock's tick, and whether obj (a state object or its proxy) changed after the given tick. */
  const writes = {
    now: () => clock,
    since: (obj, tick) => stamps.get(obj) > tick
  };

  // A PHP array is a list or a map; JSON gives the browser an Array for a list (and for []), so the first
  // non-numeric key turns it into an object, as PHP's $a['name'] = ... on a list would keep both
  const INDEX = /^(0|[1-9][0-9]*)$/;

  /**
   * @param onRoot called with the replacement when target itself turns from a list into an object
   */
  function reactive(target, onChange, onRoot) {
    const proxies = new WeakMap();
    const raws = new WeakMap();
    const parents = new WeakMap(); // raw list => { obj: raw parent, key }
    const wrap = (obj) => {
      if (obj === null || typeof obj !== 'object' || raws.has(obj) || allProxies.has(obj)) return obj;
      if (!Array.isArray(obj) && !isPlainObject(obj)) return obj; // leave DOM nodes, dates and the like alone
      let proxy = proxies.get(obj);
      if (proxy) return proxy;
      proxy = new Proxy(obj, {
        get(t, key) {
          if (UNSAFE_KEY(key) && !hasOwn(t, key)) return undefined;
          const value = t[key];
          if (value === null || typeof value !== 'object') return value;
          if (Array.isArray(value) && typeof key === 'string') parents.set(value, { obj: t, key });
          parentOf.set(value, t);
          return wrap(value);
        },
        set(t, key, value) {
          const rawValue = typeof value === 'object' && value !== null ? (raws.get(value) || value) : value;
          if (Array.isArray(t) && typeof key === 'string' && key !== 'length' && !INDEX.test(key)) {
            const map = Object.assign({}, t);
            setKey(map, key, rawValue);
            const parent = parents.get(t);
            if (parent) {
              parent.obj[parent.key] = map;
              stamp(parent.obj, proxies);
              onChange();
              return true;
            }
            if (t === target && onRoot) {
              onRoot(map);
              return true;
            }
          }
          if (hasOwn(t, key) && t[key] === rawValue && key !== 'length') return true;
          setKey(t, key, rawValue);
          stamp(t, proxies);
          onChange();
          return true;
        },
        deleteProperty(t, key) {
          if (!Object.prototype.hasOwnProperty.call(t, key)) return true;
          const ok = Array.isArray(t) ? Reflect.deleteProperty(t, key) : delKey(t, key);
          stamp(t, proxies);
          onChange();
          return ok;
        }
      });
      proxies.set(obj, proxy);
      raws.set(proxy, obj);
      allProxies.set(proxy, obj);
      return proxy;
    };
    return wrap(target);
  }

  // ---------------------------------------------------------------------------------------------
  // Islands

  /** What a text binding shows, as the server writes it (Html::text): nothing for a bool, an array's values. */
  function textOf(v) {
    if (typeof v === 'boolean') return '';
    return v !== null && typeof v === 'object' && isArrayLike(v) ? valuesOf(v).map(textOf).join('') : php.strval(v);
  }

  /**
   * el.closest(selector) and node.parentElement as the browser defines them. A <form> answers el.closest or
   * el.parentElement with the control of that name, so <form><input name="closest"></form> in html={...} content
   * would otherwise throw here, or send a walk up the tree round in circles.
   */
  const nativeClosest = global.Element && global.Element.prototype.closest;
  const nativeParent = global.Node && (Object.getOwnPropertyDescriptor(global.Node.prototype, 'parentElement') || {}).get;

  const closestOf = (el, selector) => (nativeClosest ? nativeClosest.call(el, selector) : el.closest(selector));
  const parentElementOf = (node) => (nativeParent ? nativeParent.call(node) : node.parentElement);

  /**
   * Whether node is inside html={...} content. Island markers there (data-pe-id, data-pe-e, data-pe-h, comments) came
   * with that HTML, which sanitizers keep, not from Lyn: taken for real ones, they would hydrate a component or attach
   * a handler wherever the HTML's author put them.
   */
  function inHtml(node) {
    const parent = parentElementOf(node);
    return !!parent && closestOf(parent, '[data-pe-html]') !== null;
  }

  function findStateScript(id) {
    const sel = 'script[type="application/json"][data-pe-state="' + escCss(id) + '"]';
    return document.querySelector(sel);
  }

  function hydrateIsland(rootEl, def, compName) {
    if (rootEl.__peHydrated) {
      return;
    }
    rootEl.__peHydrated = true;

    const id = rootEl.getAttribute('data-pe-id');
    const stateScript = findStateScript(id);
    let initial = { state: {}, props: {} };
    if (stateScript) {
      try {
        initial = parseJson(stateScript.textContent);
      } catch (err) {
        report(err, compName, 'reading the server state (the island stays static)');
        return;
      }
    }

    const props = Object.assign({}, initial.props || {});
    // Results of server functions its markup calls, as the server rendered them (see the server module)
    if (initial.calls) {
      const server = need('server', compName);
      if (server) server.seed(initial.calls);
    }
    let scheduled = false;
    const schedule = () => {
      if (scheduled) return;
      scheduled = true;
      queueMicrotask(() => {
        scheduled = false;
        update();
      });
    };
    const target = Object.assign({}, initial.state || {});
    const shared = def.context ? need('context', compName) : null;
    if (shared) shared.bind(target, def.context, rootEl, schedule);
    const state = reactive(target, schedule);
    rootEl.__peState = state;
    if (initial.live) {
      const liveMod = need('live', compName);
      if (liveMod) liveMod.bind(state, initial.live, rootEl);
    }
    const callCtrl = def.calls ? (() => {
      const callMod = need('call', compName);
      return callMod ? callMod.bind(state, target, props, def.calls, rootEl, compName) : null;
    })() : null;

    // Elements owned by this island (not by nested islands)
    const elementsById = new Map();
    if (rootEl.hasAttribute('data-pe-e')) {
      elementsById.set(rootEl.getAttribute('data-pe-e'), rootEl);
    }
    rootEl.querySelectorAll('[data-pe-e]').forEach((el) => {
      if (!inHtml(el) && closestOf(el, '[data-pe-id]') === rootEl) {
        elementsById.set(el.getAttribute('data-pe-e'), el);
      }
    });

    const mounts = [];
    for (const ev of def.events || []) {
      const target = elementsById.get(String(ev.el));
      if (!target) continue;
      if (ev.event === 'mount') {
        mounts.push([target, (el) => runHandler(ev.fn, [state, props, el], compName, 'onMount')]);
      } else {
        target.addEventListener(ev.event, (e) => runHandler(ev.fn, [state, props, e], compName, ev.event + ' handler'));
      }
    }

    // Handlers this island passed to child components as props: the children mark the elements they
    // attach to with data-pe-h="<island id>:<handler id>:<event>"
    if (def.handlers) {
      const marked = Array.from(rootEl.querySelectorAll('[data-pe-h]')).filter((el) => !inHtml(el));
      if (rootEl.hasAttribute('data-pe-h')) marked.push(rootEl);
      for (const el of marked) {
        for (const token of el.getAttribute('data-pe-h').split(/\s+/)) {
          const parts = token.split(':');
          if (parts.length !== 3 || parts[0] !== id) continue;
          // The compiler gives def.handlers every handler id this island's markup marks elements with
          const fn = def.handlers[parts[1]];
          el.addEventListener(parts[2], (e) => runHandler(fn, [state, props, e], compName, parts[2] + ' handler'));
        }
      }
    }

    // Comment markers owned by this island
    const textSlots = new Map();
    const blockStarts = new Map();
    const blockSlots = new Map();

    const walker = document.createTreeWalker(rootEl, NodeFilter.SHOW_COMMENT);
    let comment;
    while ((comment = walker.nextNode())) {
      const parentEl = parentElementOf(comment);
      if (parentEl && (inHtml(comment) || closestOf(parentEl, '[data-pe-id]') !== rootEl)) {
        continue;
      }
      const text = comment.nodeValue;
      if (text.startsWith('pe:t:')) {
        const slotId = text.slice(5);
        let next = comment.nextSibling;
        if (!next || next.nodeType !== Node.TEXT_NODE) {
          const tn = document.createTextNode('');
          comment.parentNode.insertBefore(tn, next);
          next = tn;
        }
        textSlots.set(slotId, next);
      } else if (text.startsWith('pe:b:')) {
        blockStarts.set(text.slice(5), comment);
      } else if (text.startsWith('/pe:b:')) {
        const slotId = text.slice(6);
        const start = blockStarts.get(slotId);
        if (start) {
          blockSlots.set(slotId, { start, end: comment });
        }
      }
    }

    // The text each binding gave last time. At hydration the server's text stays when it is the same value, which
    // the browser only writes with fewer digits (an integer beyond 2^53), until the binding gives another one; when
    // the state is not the one the server rendered (hot reload keeps the old state), the binding's text replaces it.
    // With lyn.keepServerText set, all the server's text stays until the binding gives another value (as blocks.js
    // does inside blocks).
    const textLast = new Map();
    function updateTexts(seed) {
      if (!def.texts) return;
      for (const [slotId, fn] of Object.entries(def.texts)) {
        const node = textSlots.get(slotId);
        if (!node) continue;
        try {
          const str = textOf(fn(state, props));
          if (seed) {
            textLast.set(slotId, str);
            const text = node.nodeValue;
            if (text !== str && lyn.keepServerText !== true && !(text.trim() !== '' && php.strval(Number(text)) === str)) {
              node.nodeValue = str;
            }
          } else if (textLast.get(slotId) !== str) {
            textLast.set(slotId, str);
            node.nodeValue = str;
          }
        } catch (err) {
          if (!seed) report(err, compName, 'updating text binding ' + slotId);
        }
      }
    }

    function updateAttrs() {
      if (!def.attrs) return;
      for (const item of def.attrs) {
        const el = elementsById.get(String(item.el));
        if (!el) continue;
        try {
          applyAttr(el, item.attr, item.fn(state, props));
        } catch (err) {
          report(err, compName, 'updating attribute ' + item.attr);
        }
      }
    }

    const blocks = def.blocks && Object.keys(def.blocks).length > 0 ? need('blocks', compName) : null;
    function updateBlocks() {
      return blocks ? blocks.update(def.blocks, blockSlots, state, props, compName, target) : false;
    }

    const pageSlots = (def.page || []).map(() => ({ nodes: [] }));
    function updatePage() {
      if (!def.page) return;
      for (let i = 0; i < def.page.length; i++) {
        const item = def.page[i];
        const slot = pageSlots[i];
        try {
          const val = item.fn(state, props);
          if (item.kind === 'title') {
            if (val !== null && val !== undefined && val !== false) {
              if (slot.saved === undefined) slot.saved = document.title;
              const next = php.strval(val);
              if (document.title !== next) document.title = next;
            } else if (slot.saved !== undefined) {
              document.title = slot.saved;
              slot.saved = undefined;
            }
          } else if (item.kind === 'head') {
            applyHead(val, slot);
          } else if (item.kind === 'redirect') {
            if (val !== null && val !== undefined && val !== false && val !== '') {
              const dest = php.strval(val);
              if (slot.last !== dest) {
                slot.last = dest;
                lyn.navigate(dest, { replace: true, sameOrigin: !(item.external && item.external(state, props)) });
              }
            } else {
              slot.last = undefined;
            }
          }
        } catch (err) {
          report(err, compName, 'updating Page::' + item.kind);
        }
      }
    }

    // While it renders, the island is lyn.rendering: a server function its markup calls updates it when its
    // value arrives (see the server module)
    const renderer = { update: schedule, name: compName };
    function rendering(fn) {
      const prev = lyn.rendering;
      lyn.rendering = renderer;
      try {
        return fn();
      } finally {
        lyn.rendering = prev;
      }
    }

    function update() {
      const blocksChanged = rendering(() => {
        updateTexts();
        updatePage();
        updateAttrs();
        return updateBlocks();
      });
      if (blocksChanged) hydrateAll();
    }

    rootEl.__peUpdate = update;

    // Blocks are rendered by the browser on mount so their elements get event handlers
    rendering(updateBlocks);
    rendering(() => updateTexts(true));
    if (def.page) {
      for (let i = 0; i < def.page.length; i++) {
        if (def.page[i].kind === 'head') {
          try {
            seedHead(def.page[i].fn(state, props), pageSlots[i]);
          } catch (err) {
            report(err, compName, 'seeding Page::head');
          }
        }
      }
    }
    if (def.nav && typeof document.addEventListener === 'function') {
      const onNav = () => schedule();
      document.addEventListener('lyn:navigated', onNav);
      mounts.push([rootEl, () => () => document.removeEventListener('lyn:navigated', onNav), 'nav']);
    }
    if (callCtrl) {
      mounts.push([rootEl, () => { callCtrl.start(); return callCtrl.stop; }, 'call']);
    }
    for (const [el, fn, key] of mounts) mount(el, fn, key);
  }

  function hydrateAll() {
    const roots = document.querySelectorAll('[data-pe-id]');
    roots.forEach((root) => {
      if (inHtml(root)) return;
      const compName = root.getAttribute('data-pe-comp');
      if (compName && registry.has(compName)) {
        // (one island that fails is reported; the others still hydrate)
        try {
          hydrateIsland(root, registry.get(compName), compName);
        } catch (err) {
          report(err, compName, 'hydrating');
        }
      }
    });
  }

  /** A module an island needs; a missing one means the page left out code it uses, so say which. */
  function need(name, compName) {
    if (!modules[name]) report(new Error('the "' + name + '" runtime module is not on the page'), compName, 'hydrating');
    return modules[name] || null;
  }

  /** Runs fn once the document is parsed (now, if it already is). */
  function whenReady(fn) {
    if (typeof document !== 'undefined' && document.readyState === 'loading' && typeof document.addEventListener === 'function') {
      document.addEventListener('DOMContentLoaded', fn);
    } else if (typeof document !== 'undefined') {
      fn();
    }
  }

  // ---------------------------------------------------------------------------------------------
  // Server functions: where calls go (the server module makes them; navigation leaves this URL alone)

  function rpcUrl() {
    if (lyn.rpcUrl) return lyn.rpcUrl;
    if (typeof document !== 'undefined' && typeof document.querySelector === 'function') {
      const meta = document.querySelector('meta[name="lyn-rpc"]');
      if (meta && meta.getAttribute('content')) return meta.getAttribute('content');
    }
    return '/_lyn/rpc';
  }

  const lyn = {
    /** Overrides the RPC endpoint (default: <meta name="lyn-rpc">, then /_lyn/rpc). */
    rpcUrl: null,
    // The island whose markup is being rendered: { update, name }
    rendering: null,
    register(name, def) {
      registry.set(name, def);
      if (document.readyState !== 'loading') {
        hydrateAll();
      }
    },
    hydrateAll,
    /** Runs the onMount cleanups of root and the elements inside it, before root leaves the page. */
    unmount,
    /**
     * Adds a module: factory gets the runtime's internals and returns what other modules may use. A module
     * already added is kept, so pages, hot reloads and navigations can bring it again.
     */
    extend(name, factory) {
      if (modules[name]) return;
      modules[name] = factory({ global, lyn, php, modules, report, runHandler, applyAttr, isPlainObject, reactive, raw, writes, hydrateAll, rpcUrl, pageUrl, whenReady, mount, unmount, inHtml, closestOf, parentElementOf }) || {};
    },
    // Shows another page of the app: a normal page load, done in place by the nav module on 'spa' pages.
    // With { shallow: true } on the same origin, updates the URL via the History API without loading.
    navigate(href, options) {
      const opts = options || {};
      const here = new URL(global.location.href);
      const url = pageUrl(href, opts.sameOrigin);
      if (!url) return;
      if (opts.shallow && !opts.reload && url.origin === here.origin && global.history) {
        const state = Object.assign({}, global.history.state || {}, { lyn: true, shallow: true });
        if (opts.replace) global.history.replaceState(state, '', url.href);
        else global.history.pushState(state, '', url.href);
        if (opts.title != null) document.title = String(opts.title);
        if (typeof document.dispatchEvent === 'function' && typeof global.CustomEvent === 'function') {
          document.dispatchEvent(new global.CustomEvent('lyn:navigated', { detail: { url: url.href, status: 200, shallow: true } }));
        }
        return;
      }
      if (opts.replace) global.location.replace(url.href); else global.location.assign(url.href);
    },
    /** Updates or appends <head> elements (used by Page::head() inside event handlers). */
    head(html) {
      applyHead(html, null);
    },
    // 'push' or 'poll' with the hmr module: how this page hears about changes (null when hot reloading is off)
    hmrMode: () => null,
    // How fetched pages are parsed; replaceable for tests
    parseHtml(html) {
      return new DOMParser().parseFromString(html, 'text/html');
    },
    evalScript: null,
    // Hydration keeps all the text the server wrote until its value changes, also inside blocks (a condition, a map),
    // where the browser would write an integer past 2^53 as 9.00719925474099e+15. Lyn::Runtime::BrowserRuntime turns
    // it on (a script right after this file) on pages without hot reload: a hot reload that keeps an island's state
    // would show the server's text for that state until it changes.
    keepServerText: false
  };

  global.__lyn = lyn;
  global.__pe = Object.assign(global.__pe || {}, { php, fn: (global.__pe && global.__pe.fn) || {} });

  whenReady(hydrateAll);
})(typeof window !== 'undefined' ? window : globalThis);
