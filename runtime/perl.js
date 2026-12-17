/*
 * Perl-in-the-browser stdlib for lyn-perl (.lynp).
 * Parsed by runtime/build.mjs into runtime/dist/perl.json so pages ship ONLY the Perl functions they actually call.
 */
(({ php, global }) => {
  // A hash: a plain object (its prototype Object.prototype or null). A DOM element, an event, a Date, a Set... is
  // not data: it is compared by identity and passed through untouched.
  function isHash(v) {
    if (v === null || typeof v !== 'object' || Array.isArray(v)) return false;
    const p = Object.getPrototypeOf(v);
    return p === null || Object.getPrototypeOf(p) === null;
  }
  // The z-index store the page's bundles share. Only a plain object is one: an element with id="__lynZ" is
  // window.__lynZ too, until something is assigned there
  function zStore() {
    const z = global.__lynZ;
    return z && Object.getPrototypeOf(z) === Object.prototype ? z : (global.__lynZ = {});
  }
  // A reference (an array, a hash, any other object or a function), unwrapped from state's proxy
  function refOf(v) {
    return v !== null && (typeof v === 'object' || typeof v === 'function') ? php.raw(v) : null;
  }
  // A value as Perl reads it as a string: undef is "", a number as Perl writes it (php.strval: "0.3" for
  // 0.1 + 0.2, "1e+20"), a JSON true/false (JSON::PP::Boolean on the server) "1"/"0"
  function toStr(v) {
    if (typeof v === 'string') return v;
    if (v === null || v === undefined) return '';
    if (typeof v === 'boolean') return v ? '1' : '0';
    if (typeof v === 'number') return php.strval(v);
    return String(v);
  }
  // A value as Perl reads it as a number: a string's leading number ("10abc" is 10, " 12 " is 12, "abc" and "0x10"
  // are 0, "inf"/"nan" are Inf/NaN), undef 0, an array its length and a hash its key count (what @{...} and %{...}
  // give in scalar context; the compiler drops their sigils)
  function numPrefix(s) {
    return /^\s*([+-]?)\s*(inf(?:inity)?|nan|(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?)/i.exec(s);
  }
  function toNum(v) {
    if (typeof v === 'number') return v;
    if (v === null || v === undefined || v === false) return 0;
    if (v === true) return 1;
    if (typeof v === 'string') {
      const m = numPrefix(v);
      if (!m) return 0;
      const body = m[2].toLowerCase();
      const n = body[0] === 'i' ? Infinity : body[0] === 'n' ? NaN : Number(m[2]);
      return m[1] === '-' ? -n : n;
    }
    if (Array.isArray(v)) return v.length;
    if (isHash(v)) return Object.keys(v).length;
    return NaN; // (another object: not a number)
  }
  /** Perl's cmp: by code point, as Perl compares strings (JS's < compares UTF-16 units). */
  function strCmp(a, b) {
    if (a === b) return 0;
    const x = Array.from(a);
    const y = Array.from(b);
    const n = Math.min(x.length, y.length);
    for (let i = 0; i < n; i++) {
      if (x[i] !== y[i]) return x[i].codePointAt(0) < y[i].codePointAt(0) ? -1 : 1;
    }
    return x.length < y.length ? -1 : x.length > y.length ? 1 : 0;
  }
  function looksNum(v) {
    return (typeof v === 'number' && Number.isFinite(v)) || (typeof v === 'string' && /^\s*-?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?\s*$/.test(v));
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
    // `$a || $b` / `or`: tv(a) ?? b. a when it's true (never undef then), otherwise null, so b is evaluated only then
    tv(v) {
      return pl.truthy(v) ? v : null;
    },
    // `$a && $b` / `and`: (fv(a) ?? { v: b }).v. a when it's false (boxed: it may be undef), otherwise null
    fv(v) {
      return pl.truthy(v) ? null : { v };
    },
    // `==`: two references are equal when they are the same one (Perl compares their addresses: a DOM element, an
    // event, a hash...), anything else by number
    neq(a, b) {
      const x = refOf(a);
      const y = refOf(b);
      if (x !== null || y !== null) return x === y;
      return toNum(a) === toNum(b);
    },
    // `eq`: the same for strings (a reference's string is its address)
    seq(a, b) {
      const x = refOf(a);
      const y = refOf(b);
      if (x !== null || y !== null) return x === y;
      return toStr(a) === toStr(b);
    },
    // `<=>`: -1, 0 or 1, undef when either side is NaN
    ncmp(a, b) {
      const x = toNum(a);
      const y = toNum(b);
      if (Number.isNaN(x) || Number.isNaN(y)) return null;
      return x < y ? -1 : x > y ? 1 : 0;
    },
    // `cmp`, and `lt`/`gt`/`le`/`ge` through it
    scmp(a, b) {
      return strCmp(toStr(a), toStr(b));
    },
    div(a, b) {
      const y = toNum(b);
      if (y === 0) throw new Error('Illegal division by zero');
      return toNum(a) / y;
    },
    // `%`: on the operands' integer parts, with the sign of the right one (-7 % 3 is 2)
    mod(a, b) {
      const x = Math.trunc(toNum(a));
      const y = Math.trunc(toNum(b));
      if (y === 0) throw new Error('Illegal modulus zero');
      const r = x % y;
      return r !== 0 && (r < 0) !== (y < 0) ? r + y : r;
    },
    // `x`: the string repeated (none for a count below 1)
    rep(s, n) {
      const c = Math.trunc(toNum(n));
      return c > 0 ? toStr(s).repeat(c) : '';
    },
    // unary minus: a number negated; a string starting with a letter gets a "-" ("-foo"), one starting with "-" a "+"
    neg(v) {
      if (typeof v === 'string' && v !== '') {
        if (/^[A-Za-z_]/.test(v)) return '-' + v;
        if (v[0] === '-' && !numPrefix(v)) return '+' + v.slice(1);
      }
      return -toNum(v);
    },
    // `$a->[$i]`: Perl's index (its integer part; negative counts from the end)
    at(arr, i) {
      if (!Array.isArray(arr)) return arr !== null && arr !== undefined ? (arr[pl.pk(i)] ?? null) : null;
      let n = Math.trunc(toNum(i));
      if (n < 0) n += arr.length;
      return n >= 0 && n < arr.length ? (arr[n] ?? null) : null;
    },
    // `$a->[$i] = ...`: the index to write
    ix(arr, i) {
      let n = Math.trunc(toNum(i));
      if (n < 0 && Array.isArray(arr)) n += arr.length;
      if (n < 0) throw new Error('Modification of non-creatable array value attempted, subscript ' + n);
      return n;
    },
    defined(v) {
      return v !== null && v !== undefined ? 1 : '';
    },
    // A hash key: the string Perl makes of it (undef "", 0.1 + 0.2 "0.3"); '__proto__', 'constructor' and
    // 'prototype' are prefixed, so a key from data never reaches Object.prototype
    pk(k) {
      const s = toStr(k);
      return s === '__proto__' || s === 'constructor' || s === 'prototype' ? '\u0000' + s : s;
    },
    ref(v) {
      if (Array.isArray(v)) return 'ARRAY';
      if (v !== null && typeof v === 'object') return 'HASH';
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
      return flat.map(toStr).join(toStr(sep));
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
    // A hash's keys in its order (the server's JSON's, then as added: see ORDER in lyn.js); an array's indexes
    keys(h) {
      if (Array.isArray(h)) return h.map((_, i) => i);
      return isHash(h) ? php.ownKeys(h) : [];
    },
    // A hash's values in the order keys() gives (read through state's proxy, so changes to them re-render)
    values(h) {
      if (Array.isArray(h)) return h.slice();
      return isHash(h) ? php.ownKeys(h).map((k) => h[k]) : [];
    },
    // `delete $h->{k}`: the key out (keeping the others' order), its value returned; `delete $a->[i]` undefs it
    delete(h, k) {
      if (Array.isArray(h)) {
        const i = pl.ix(h, k);
        if (i >= h.length) return null;
        const v = h[i] ?? null;
        if (i === h.length - 1) h.length = i; else h[i] = null;
        return v;
      }
      if (!isHash(h)) return null;
      const key = pl.pk(k);
      if (!Object.prototype.hasOwnProperty.call(h, key)) return null;
      const v = h[key];
      php.delKey(h, key);
      return v;
    },
    // (1 or "", as Perl's tests give, so they read as the server's when shown)
    exists(h, k) {
      return isHash(h) && Object.prototype.hasOwnProperty.call(h, pl.pk(k)) ? 1 : '';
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
      return cmp ? copy.sort(cmp) : copy.sort((a, b) => strCmp(toStr(a), toStr(b))); // Perl's sort: by code point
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
    // The smallest / largest item itself, as the server's min() / max() give it ("10" stays a string)
    min(...args) {
      const flat = args.length === 1 && Array.isArray(args[0]) ? args[0] : args;
      let m = flat.length ? flat[0] : null;
      for (const v of flat) if (toNum(v) < toNum(m)) m = v;
      return m;
    },
    max(...args) {
      const flat = args.length === 1 && Array.isArray(args[0]) ? args[0] : args;
      let m = flat.length ? flat[0] : null;
      for (const v of flat) if (toNum(v) > toNum(m)) m = v;
      return m;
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
      const store = zStore();
      const key = toStr(layer || 'modal');
      const cur = store[key] !== undefined ? store[key] : pl.z_index(key, 0);
      const next = cur + 1;
      store[key] = next;
      return next;
    },
    z_index_release(layer, val) {
      const store = zStore();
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
