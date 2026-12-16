/*
 * Perl-in-the-browser stdlib for lyn-perl (.lynp).
 * Parsed by runtime/build.mjs into runtime/dist/perl.json so pages ship ONLY the Perl functions they actually call.
 */
(({ php, global }) => {
  function isHash(v) {
    return v !== null && typeof v === 'object' && !Array.isArray(v);
  }
  function toStr(v) {
    return v === null || v === undefined ? '' : String(v);
  }
  function toNum(v) {
    const n = Number(v);
    return Number.isNaN(n) ? 0 : n;
  }
  function looksNum(v) {
    return (typeof v === 'number' && Number.isFinite(v)) || (typeof v === 'string' && /^\s*-?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?\s*$/.test(v));
  }

  const pl = {
    truthy(v) {
      return v !== false && v !== null && v !== undefined && v !== '' && v !== 0 && v !== '0';
    },
    str(v) {
      return toStr(v);
    },
    num(v) {
      return toNum(v);
    },
    defined(v) {
      return v !== null && v !== undefined;
    },
    pk(k) {
      const s = String(k);
      return s === '__proto__' || s === 'constructor' || s === 'prototype' ? '\u0000' + s : k;
    },
    ref(v) {
      if (Array.isArray(v)) return 'ARRAY';
      if (isHash(v)) return 'HASH';
      if (typeof v === 'function') return 'CODE';
      return '';
    },
    uc(s) {
      return toStr(s).toUpperCase();
    },
    lc(s) {
      return toStr(s).toLowerCase();
    },
    ucfirst(s) {
      const t = toStr(s);
      return t.length === 0 ? '' : t[0].toUpperCase() + t.slice(1);
    },
    lcfirst(s) {
      const t = toStr(s);
      return t.length === 0 ? '' : t[0].toLowerCase() + t.slice(1);
    },
    trim(s) {
      return toStr(s).trim();
    },
    chomp(s) {
      return toStr(s).replace(/(?:\r\n|\r|\n)$/, '');
    },
    length(s) {
      return toStr(s).length;
    },
    substr(s, offset, len) {
      const t = toStr(s);
      const i = offset < 0 ? Math.max(0, t.length + offset) : offset;
      return len === undefined ? t.slice(i) : t.slice(i, i + len);
    },
    index(s, sub, pos) {
      return toStr(s).indexOf(toStr(sub), pos || 0);
    },
    rindex(s, sub, pos) {
      const t = toStr(s);
      return pos === undefined ? t.lastIndexOf(toStr(sub)) : t.lastIndexOf(toStr(sub), pos);
    },
    join(sep, ...items) {
      const flat = [];
      for (const it of items) {
        if (Array.isArray(it)) flat.push(...it);
        else flat.push(it);
      }
      return flat.map((x) => (x == null ? '' : String(x))).join(toStr(sep));
    },
    split(sep, s, limit) {
      const t = toStr(s);
      if (sep instanceof RegExp) return limit === undefined ? t.split(sep) : t.split(sep, limit);
      if (sep === ' ') {
        const tr = t.trim();
        return tr === '' ? [] : tr.split(/\s+/);
      }
      return limit === undefined ? t.split(toStr(sep)) : t.split(toStr(sep), limit);
    },
    sprintf(fmt, ...args) {
      let idx = 0;
      return toStr(fmt).replace(/%(\.(\d+))?([dfs])/g, (_, _dot, prec, kind) => {
        const val = args[idx++];
        if (kind === 'd') return String(Math.trunc(toNum(val)));
        if (kind === 'f') return toNum(val).toFixed(prec ? parseInt(prec, 10) : 6);
        return toStr(val);
      });
    },
    int(v) {
      return Math.trunc(toNum(v));
    },
    abs(v) {
      return Math.abs(toNum(v));
    },
    scalar(v) {
      if (Array.isArray(v)) return v.length;
      if (isHash(v)) return Object.keys(v).length;
      return v;
    },
    keys(h) {
      return isHash(h) ? Object.keys(h) : [];
    },
    values(h) {
      return isHash(h) ? Object.values(h) : [];
    },
    exists(h, k) {
      return isHash(h) ? Object.prototype.hasOwnProperty.call(h, String(k)) : false;
    },
    map(arr, fn) {
      return Array.isArray(arr) ? arr.map((v, i) => fn(v, i)) : [];
    },
    grep(arr, fn) {
      return Array.isArray(arr) ? arr.filter((v, i) => pl.truthy(fn(v, i))) : [];
    },
    reverse(v) {
      if (Array.isArray(v)) return v.slice().reverse();
      return Array.from(toStr(v)).reverse().join('');
    },
    sort(arr, cmp) {
      if (!Array.isArray(arr)) return [];
      const copy = arr.slice();
      return cmp ? copy.sort(cmp) : copy.sort((a, b) => toStr(a).localeCompare(toStr(b)));
    },
    slice(arr, offset, len) {
      if (!Array.isArray(arr)) return [];
      const n = arr.length;
      let start = Math.trunc(toNum(offset));
      if (start < 0) start = Math.max(0, n + start);
      if (len === undefined || len === null) return arr.slice(start);
      const l = Math.trunc(toNum(len));
      return l < 0 ? arr.slice(start, Math.max(start, n + l)) : arr.slice(start, start + l);
    },
    sort_by(rows, key, dir) {
      if (!Array.isArray(rows)) return [];
      const k = toStr(key);
      const sign = toStr(dir).toLowerCase() === 'desc' ? -1 : 1;
      if (k === '') return rows.slice();
      const cmp = (x, y) => {
        const a = isHash(x) ? x[k] : null;
        const b = isHash(y) ? y[k] : null;
        if (looksNum(a) && looksNum(b)) return toNum(a) - toNum(b);
        const sa = toStr(a).toLowerCase();
        const sb = toStr(b).toLowerCase();
        return sa < sb ? -1 : sa > sb ? 1 : 0;
      };
      return rows.slice().sort((x, y) => sign * cmp(x, y));
    },
    min(...args) {
      const flat = args.length === 1 && Array.isArray(args[0]) ? args[0] : args;
      return flat.length ? Math.min(...flat.map(toNum)) : null;
    },
    max(...args) {
      const flat = args.length === 1 && Array.isArray(args[0]) ? args[0] : args;
      return flat.length ? Math.max(...flat.map(toNum)) : null;
    },
    sum(arr, fn) {
      if (!Array.isArray(arr)) return 0;
      let acc = 0;
      for (let i = 0; i < arr.length; i++) acc += toNum(fn ? fn(arr[i], i) : arr[i]);
      return acc;
    },
    range(a, b) {
      const out = [];
      for (let i = a; i <= b; i++) out.push(i);
      return out;
    },
    z_index(layer, offset) {
      const base = { base: 0, dropdown: 1000, sticky: 1100, overlay: 1200, modal: 1300, popover: 1400, toast: 1500, tooltip: 1600 };
      return (base[toStr(layer || 'base')] ?? 0) + toNum(offset);
    },
    z_index_next(layer) {
      const store = (global.__lynZ || (global.__lynZ = {}));
      const key = toStr(layer || 'modal');
      const cur = store[key] !== undefined ? store[key] : pl.z_index(key, 0);
      const next = cur + 1;
      store[key] = next;
      return next;
    },
    z_index_release(layer, val) {
      const store = (global.__lynZ || (global.__lynZ = {}));
      const key = toStr(layer || 'modal');
      if (store[key] === val) store[key] = Math.max(pl.z_index(key, 0), val - 1);
      return null;
    },
    is_allowed(key) {
      const raw = toStr(key);
      const wanted = raw.split(/[|,]+/).map((s) => s.trim().toLowerCase()).filter(Boolean);
      if (wanted.length === 0) return false;
      let grants = Array.isArray(global.__lyn_permissions) ? global.__lyn_permissions : null;
      if (!grants && typeof document !== 'undefined' && document && document.querySelector) {
        const meta = document.querySelector('meta[name="lyn-permissions"]');
        if (meta) {
          try {
            const parsed = JSON.parse(meta.getAttribute('content') || '[]');
            if (Array.isArray(parsed)) grants = parsed;
          } catch (_) {}
        }
      }
      if (!grants || grants.length === 0) return false;
      for (const needle of wanted) {
        for (const rawGrant of grants) {
          const g = toStr(rawGrant).trim().toLowerCase();
          if (!g) continue;
          if (g === '*' || g === needle) return true;
          if ((g.endsWith('.*') || g.endsWith(':*')) && needle.startsWith(g.slice(0, -1))) return true;
        }
      }
      return false;
    },
    isAllowed(key) {
      return pl.is_allowed(key);
    }
  };

  return pl;
});
